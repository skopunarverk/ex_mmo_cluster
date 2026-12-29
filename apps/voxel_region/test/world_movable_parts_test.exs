defmodule VoxelRegion.WorldMovablePartsTest do
  use ExUnit.Case, async: false
  alias VoxelRegion.{World, Prefab, TestSupport}
  alias TestSupport.{Actor, WorldClock}

  setup c do
    if c[:log] == VoxelRegion.OverlayLog.Db do
      MmoTest.Database.start!()
      :ok = DataService.Voxel.OverlayLogStore.reset_world(123)
      on_exit(fn -> DataService.Voxel.OverlayLogStore.reset_world(123) end)
    end

    root =
      Path.join(System.tmp_dir!(), "moving_#{System.pid()}_#{System.unique_integer([:positive])}")

    dir = Path.join(root, "prefabs")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(root) end)

    define = fn d ->
      bytes = Prefab.encode(d)
      id = :crypto.hash(:sha256, bytes)
      File.write!(Path.join(dir, Base.encode16(id) <> ".vxpd"), bytes)
      id
    end

    x = Map.get(c, :x, 0)

    leaf =
      define.(
        if c[:macro],
          do: %{macro_cells: Map.get(c, :blocks, [{{0, 0, 0}, 11}]), cells: [], children: []},
          else: %{cells: [{{0, 0, 0}, c[:mat] || 11}], children: []}
      )

    refs =
      for i <- 1..Map.get(c, :count, 1),
          do: %{slot: i, definition_id: leaf, anchor: {c[:leaf_x] || 8, 0, 8 * i}, orientation: 0}

    joints =
      for ref <- refs,
          do: %{
            child_slot: ref.slot,
            kind: :linear,
            trigger_mode: Map.get(c, :trigger, :manual),
            delta_micro: {8, 0, 0},
            group_id: 1,
            label: "",
            duration_ms: 500
          }

    joints =
      if c[:rotate],
        do:
          Enum.map(joints, fn j ->
            Map.drop(j, [:delta_micro])
            |> Map.merge(%{kind: :revolute, pivot_micro: {0, 0, 0}, axis_step: 3})
          end),
        else: joints

    id =
      define.(%{cells: [{{c[:fixed_x] || 0, 0, 0}, 11}], children: refs, movable_joints: joints})

    clock = start_supervised!({WorldClock, 0})

    opts = [
      world_profile: TestSupport.isolated_profile(),
      source: TestSupport.Source,
      log: c[:log] || TestSupport.Log,
      root: root,
      observer: self(),
      name: nil,
      clock: {WorldClock, clock},
      thermal_environment_path:
        if(c[:thermal], do: "test/fixtures/combustion/environment-radiation.json"),
      prefab_catalog_path: dir,
      property_catalog_path:
        Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__),
      production_materials: [11, 19, 13]
    ]

    w = start_supervised!({World, opts})

    a = %{
      cid: 1001,
      gate: self(),
      identity: :door,
      refresh: &Actor.tool_context/2,
      eye: {x + 1.0, 1.0, 1.0},
      position: {x + 1.0, 1.0, 1.0},
      tick_us: 16667
    }

    actor = Map.put(a, :player, start_supervised!({Actor, a}))
    :ok = World.publish_prefabs(w, dir)

    {:ok, b} =
      if c[:player] do
        {:ok, _} =
          World.material_supply(
            w,
            1001,
            "door",
            if(c[:mat] == 13, do: %{11 => 2_097_152, 13 => 2_097_152}, else: %{11 => 2_097_152})
          )

        World.prefab_intent(w, actor, :voxel_prefab_place_v1, %{
          definition_id: id,
          anchor: {8 * x, 8, 0},
          orientation: 0,
          client_intent_seq: 1
        })
      else
        World.place_prefab(w, id, {8 * x, 8, 0}, 0)
      end

    %{w: w, actor: actor, b: b, clock: clock, opts: opts, id: id, leaf: leaf}
  end

  defp act(c, i),
    do:
      World.movable_part_intent(c.w, c.actor, %{
        parent_id: {c.b, 0},
        child_slot: 1,
        action: 0,
        param: 0,
        request_id: i,
        client_intent_seq: i,
        logical_scene_id: 1
      })

  @tag count: 2
  test "联动组同笔摘出、恢复并移除碰撞", c do
    :ok =
      World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), :door, false)

    assert_receive {:canonical_snapshot, :door, _}
    assert {:ok, start} = act(c, 1)

    assert_receive {:canonical_delta,
                    %{transaction_seq: ^start, solid_ops: [%{op: :set}, %{op: :set}]}}

    assert {:error, :busy} = act(c, 2)
    WorldClock.advance(c.clock, 500)
    assert_receive {:canonical_delta, %{solid_ops: [%{op: :remove}, %{op: :remove}]}}, 2000
    for i <- 1..2, do: assert(World.instance_cells(c.w, {c.b, i}) == {:ok, [{2, 1, i}]})
  end

  test "起步阻挡与中途弹回", c do
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    assert {:error, :blocked_by_terrain} = act(c, 1)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 0)
    {:ok, _} = act(c, 2)
    {:ok, n} = World.apply_edit(c.w, {2, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    assert World.seq(c.w) == n + 1
    WorldClock.advance(c.clock, 500)
    assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{1, 1, 1}]}
    assert {:error, :blocked_by_terrain} = act(c, 3)
  end

  @tag trigger: :signal_only
  test "手动不可操作信号门", c do
    assert {:error, :signal_only} = act(c, 1)
  end

  test "在途日志恢复", c do
    {:ok, n} = act(c, 1)
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert World.seq(w) == n + 1
    assert World.instance_cells(w, {c.b, 1}) == {:ok, [{2, 1, 1}]}
    assert :sys.get_state(w).published_contact_solids == %{}
  end

  @tag count: 2, player: true
  test "整组锁定、切点恢复、在途拆框原额返料", c do
    :ok = subscribe(c)
    assert_receive {:mmo_reliable, :door, 2, %{locks: [%{flags: 3}, %{flags: 3}]}}

    assert {:ok, _} =
             World.movable_part_intent(c.w, c.actor, %{
               parent_id: {c.b, 0},
               child_slot: 2,
               action: 3,
               param: 3,
               request_id: 2,
               client_intent_seq: 2
             })

    assert_receive {:mmo_reliable, :door, 2, %{locks: [%{lock_mode: 3}, %{lock_mode: 3}]}}
    assert {:ok, _} = act(c, 3)
    assert :ok = World.compact(c.w)
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    c = %{c | w: w}
    :ok = subscribe(c)

    assert_receive {:mmo_reliable, :door, 2,
                    %{
                      full_replace: 1,
                      locks: [%{lock_mode: 3, flags: 7}, %{lock_mode: 3, flags: 7}]
                    }}

    assert {:ok, _} = act(c, 4)

    assert {:ok, n} =
             World.prefab_intent(w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: {c.b, 0},
               client_intent_seq: 5
             })

    WorldClock.advance(c.clock, 500)
    assert World.seq(w) == n
    assert balance(w) == 2_097_152
    assert :sys.get_state(w).movable_parts == %{}
  end

  defp subscribe(c) do
    World.update_movable_window(c.w, self(), :door, {{0, 0, 0}, {1, 1, 1}}, c.actor)
    :ok
  end

  defp balance(w), do: Enum.find(World.material_balances(w, 1001), &(&1.material == 11)).balance

  @tag player: true
  test "两端受阻拆解只返叶材料", c do
    {:ok, _} = act(c, 2)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    {:ok, _} = World.apply_edit(c.w, {1, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    assert balance(c.w) == 2_097_152 - 4096
    assert {:ok, [{0, 1, 0}]} = World.instance_cells(c.w, {c.b, 0})
    assert :sys.get_state(c.w).movable_parts == %{}
  end

  @tag macro: true
  test "整宏格门往返", c do
    for {i, x} <- [{1, 2}, {2, 1}] do
      assert {:ok, _} = act(c, i)
      WorldClock.advance(c.clock, 500)
      assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{x, 1, 1}]}
    end
  end

  test "原请求重放返回相同序号，越距和过期序号拒绝", c do
    GenServer.call(c.actor.player, {:position, {6.0, 1.0, 1.0}, c.actor.eye})
    assert {:error, :out_of_reach} = act(c, 1)
    GenServer.call(c.actor.player, {:position, c.actor.position, c.actor.eye})
    assert {:ok, seq} = act(c, 2)
    assert {:ok, ^seq} = act(c, 2)
    assert {:error, :replayed_build} = act(c, 1)
    assert World.seq(c.w) == seq
  end

  @tag count: 2
  test "运动中入窗和切窗的碰撞快照按身份严格排序", c do
    {:ok, seq} = act(c, 1)

    for properties <- [true, false] do
      ref = make_ref()

      :ok =
        World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), ref, true,
          include_properties: properties
        )

      assert_receive {:canonical_snapshot, ^ref, %{solids: solids}}, 3000
      assert Enum.map(solids, &{&1.seq, &1.n}) == [{seq, 0}, {seq, 1}]
    end
  end

  test "两组跨远页过渡钉住两端，切点冷启不依赖组序", c do
    {:ok, b} = World.place_prefab(c.w, c.id, {8 * 254, 8, 0}, 0)
    {:ok, _} = act(c, 1)
    GenServer.call(c.actor.player, {:position, {255.0, 1.0, 1.0}, c.actor.eye})
    {:ok, n} = act(%{c | b: b}, 2)
    assert :ok = World.compact(c.w)
    World.maintain_residency(c.w)
    s = :sys.get_state(c.w)
    assert {:ok, _, %{movable_parts: count}} = World.Residency.required(s)
    assert count >= 3
    stop_supervised!(World)
    w = start_supervised!({World, c.opts})
    assert World.seq(w) == n + 2
    assert World.instance_cells(w, {b, 1}) == {:ok, [{256, 1, 1}]}
    assert World.instance_cells(w, {c.b, 1}) == {:ok, [{2, 1, 1}]}
  end

  @tag x: 30
  test "异主目标拒绝开合，途中认领后拆框不越权并反弹", c do
    other = %{cid: 777}
    {:ok, _} = World.claim_units(c.w, other, :character, [{1, 0}])
    assert {:error, :protected_region} = act(c, 1)
    {:ok, _} = World.release_units(c.w, other, :character, [{1, 0}])
    {:ok, _} = act(c, 2)
    {:ok, _} = World.claim_units(c.w, other, :character, [{1, 0}])

    assert {:error, :protected_region} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: {c.b, 0},
               client_intent_seq: 3
             })

    WorldClock.advance(c.clock, 500)
    World.seq(c.w)
    WorldClock.advance(c.clock, 500)
    assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{31, 1, 1}]}
  end

  test "活动叶不能经运维替换绕过已发布关节", c do
    assert {:error, :invalid_definition} = World.replace_prefab(c.w, {c.b, 1}, c.leaf)
  end

  test "依赖门扇支撑的面附件阻止摘出", c do
    {:ok, _} = World.material_supply(c.w, 1001, "wire", %{11 => 4096})
    GenServer.call(c.actor.player, {:eye, {1.0625, 1.0625, 0.0}})

    assert {:ok, _} =
             World.attachment_intent(c.w, c.actor, %{
               kind: 0,
               axis: 2,
               anchor: {8, 8, 8},
               size: 1,
               action: 0,
               id: 0,
               material: 11,
               tool_id: 1,
               request_id: 1,
               client_intent_seq: 1
             })

    assert {:error, :blocked_by_attachment} = act(c, 2)
    assert map_size(:sys.get_state(c.w).attachments) == 1
  end

  @tag macro: true, blocks: [{{0, 0, 0}, 11}, {{0, 1, 0}, 11}]
  test "宏格叶缺口沿定义索引下发且不补回", c do
    {:ok, _} = World.apply_edit(c.w, {1, 2, 1}, 0)
    subscribe(c)
    assert {:ok, seq} = act(c, 1)

    assert_receive {:mmo_reliable, :door, 2,
                    %{transitions: [%{start_seq: ^seq, mask: {:overrides, [{1, 0}]}}]}}

    WorldClock.advance(c.clock, 500)
    assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{2, 1, 1}]}
  end

  test "原位目标均被堵后无落格 Patch 立即释放", c do
    subscribe(c)
    {:ok, _} = act(c, 1)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    seq = World.seq(c.w)
    assert_receive {:mmo_reliable, :door, 2, %{transitions: [%{phase: 1, start_seq: ^seq}]}}
    {:ok, _} = World.apply_edit(c.w, {1, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    assert_receive {:mmo_reliable, :door, 2, %{transitions: [%{phase: 2, end_seq: 0}]}}
  end

  @tag macro: true, thermal: true, blocks: [{{0, 0, 0}, 21}]
  test "携有限量的宏格禁止摘出，数量留在原位", c do
    assert :sys.get_state(c.w).liquid_units[{1, 1, 1}] > 0
    assert {:error, :blocked_by_terrain} = act(c, 1)
    assert World.seq(c.w) == c.b
  end

  test "整件微格返料只按逐格燃料折算", c do
    # 纯值核算反例，在独立值上构造半燃料行，不修改运行中的 World。
    s = :sys.get_state(c.w)
    id = {c.b, 1}
    mat = s.properties.materials[19]
    p = {8, 8, 8}

    r = %{
      owner: id,
      granularity: 1,
      material: 19,
      micro: p,
      incarnation: c.b,
      remaining_fuel_j: mat["fuel_energy_per_macro_j"] / 1024
    }

    {cell, slot} = Prefab.macro_slot(p)
    s = World.Canonical.put_refined(s, cell, %{slot => {19, id}})
    s = %{s | damage: %{VoxelRegion.Damage.key(r) => r}}

    assert World.MovableGeometry.refund(s, id, %{
             row: s.instances[id],
             micro: [{p, 19}],
             macros: []
           }) == %{19 => 2048}
  end

  @tag player: true
  test "返料提交版本冲突后重取快照，只结算一次", c do
    {:ok, _} = act(c, 2)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    {:ok, n} = World.apply_edit(c.w, {1, 1, 1}, 19)
    {_, path} = :sys.get_state(c.w).log
    File.write!(path <> ".stale_once", "")
    WorldClock.advance(c.clock, 500)
    assert World.seq(c.w) == n + 1
    assert balance(c.w) == 2_097_152 - 4096
    assert :sys.get_state(c.w).movable_timer == nil
  end

  test "到期装页失败进入模拟恢复路径，唤醒后重新投递", c do
    # 回调故障注入，用状态副本模拟已有失败，唯一性由调度时钟观察。
    {:ok, seq} = act(c, 1)
    s = :sys.get_state(c.w)
    failed = put_in(s.page_load.sim, %{status: :failed, reason: :unavailable})
    entry = World.Admission.input({:info, {:movable_due, seq}}, 0)
    assert {:deferred, waiting} = World.PageLoad.gate(failed, entry, 0)
    assert waiting.movable_timer == nil
    recovered = put_in(waiting.page_load.sim, nil)
    WorldClock.advance(c.clock, 500)
    awake = World.MovableParts.wake(recovered)
    assert_receive {:movable_due, ^seq}
    assert World.MovableParts.wake(awake).movable_timer == awake.movable_timer
  end

  test "持久化暂时失败保留冻结包，公共模拟恢复后落格一次", c do
    {:ok, n} = act(c, 1)
    {_, path} = :sys.get_state(c.w).log
    File.write!(path <> ".reject", "")
    WorldClock.advance(c.clock, 500)
    assert World.seq(c.w) == n
    assert World.stats(c.w).simulation_io.status == :failed
    File.rm!(path <> ".reject")
    subscribe(c)
    assert {:loading, _} = World.retry_simulation_io(c.w)

    assert_receive {:mmo_reliable, :door, 2, %{transitions: [%{phase: 2, end_seq: end_seq}]}},
                   2000

    assert end_seq == n + 1
    assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{2, 1, 1}]}
  end

  test "地权更替更新管理位，拆除发送锁行墓碑", c do
    subscribe(c)
    assert_receive {:mmo_reliable, :door, 2, %{full_replace: 1, locks: []}}
    assert {:ok, _} = World.claim_units(c.w, c.actor, :character, [{0, 0}])
    assert_receive {:mmo_reliable, :door, 2, %{locks: [%{flags: 3, present: 1}]}}
    assert {:ok, _} = World.release_units(c.w, c.actor, :character, [{0, 0}])
    assert_receive {:mmo_reliable, :door, 2, %{locks: [%{flags: 1, present: 1}]}}
    assert {:ok, _} = World.remove_prefab(c.w, {c.b, 0})
    assert_receive {:mmo_reliable, :door, 2, %{locks: [%{present: 0}]}}
  end

  test "正在写回热步时到期必须入物理队列，不能抢先落格", c do
    # 仅检验回调排队，不运行合成热步，也不把副本回填给权威进程。
    {:ok, n} = act(c, 1)
    s = :sys.get_state(c.w)
    s = %{s | thermal_run: %{ref: make_ref()}}
    assert {:noreply, next} = World.handle_info({:movable_due, n}, s)
    assert next.seq == n
    assert [{:input, _, {:info, {:movable_due, ^n}}}] = :queue.to_list(next.input_ready)
  end

  test "独立候选冻结与落回保留同格变材", c do
    alias VoxelRegion.World.{Canonical, MovableGeometry}

    # 纯回调的输入是热转材后的槽，按 HeatCommit 的同一写入口替换，不改动在线 World。
    s = :sys.get_state(c.w)
    id = {c.b, 1}
    {cell, slot} = Prefab.macro_slot({8, 8, 8})
    after_heat = Canonical.put_refined(s, cell, %{slot => {19, id}})
    {:ok, bytes} = World.prefab_definition(c.w, c.leaf)
    {:ok, d} = Prefab.decode(bytes)
    snap = MovableGeometry.freeze(after_heat, id, %{c.leaf => d})
    assert snap.mask == {:overrides, [{0, 19}]}

    assert MovableGeometry.project(snap, %{anchor: {16, 8, 8}, orientation: 0}).micro == [
             {{16, 8, 8}, 19}
           ]
  end

  @tag x: 32, fixed_x: -8, leaf_x: -8, player: true
  test "空锚点不能借用邻地权属", c do
    {:ok, _} = World.claim_units(c.w, %{cid: 777}, :character, [{1, 0}])
    assert {:error, :protected_region} = act(c, 2)
  end

  @tag rotate: true, leaf_x: 520
  test "第三窗只与旋转扫掠相交时碰撞和动画都存在", c do
    box = {{0, 0, 0}, {1, 1, 1}}
    {:ok, _} = act(c, 1)
    :ok = World.canonical_snapshot_and_subscribe(c.w, box, self(), :sweep, false)
    assert_receive {:canonical_snapshot, :sweep, %{solids: [solid]} = snapshot}
    assert VoxelRegion.PropertyObservation.solid_in_window?(solid, box)
    assert map_size(snapshot.movable_view) == 1

    assert %{transitions: [%{phase: 1, start_seq: seq}]} =
             World.movable_sync(
               nil,
               snapshot.movable_view,
               c.actor,
               :door,
               1,
               snapshot.transaction_seq
             )

    assert seq == solid.seq
  end

  test "冷启写失败后重试撤掉已发布的在途碰撞", c do
    {:ok, n} = act(c, 1)
    {_, path} = :sys.get_state(c.w).log
    stop_supervised!(World)
    File.write!(path <> ".reject", "")
    w = start_supervised!({World, c.opts})
    assert World.stats(w).simulation_io.status == :failed
    :ok = subscribe(%{c | w: w})
    pending = :sys.get_state(w).published_contact_solids
    File.rm!(path <> ".reject")
    assert {:loading, _} = World.retry_simulation_io(w)
    assert_receive {:mmo_reliable, :door, 2, %{transitions: [%{phase: 2}]}}, 2000

    assert [%{op: :remove, seq: ^n}] =
             World.Observation.diff_contact_solids(
               pending,
               :sys.get_state(w).published_contact_solids
             )
  end

  @tag player: true, thermal: true, mat: 13
  test "相态微格在途拆框归还焓和完整度", c do
    before = :sys.get_state(c.w).phase_inventory[{1001, 13}]
    {:ok, _} = act(c, 2)

    {:ok, _} =
      World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
        instance_id: {c.b, 0},
        client_intent_seq: 3
      })

    after_value = :sys.get_state(c.w).phase_inventory[{1001, 13}]
    assert elem(after_value, 1) == elem(before, 1) + 4096
    assert elem(after_value, 0) != elem(before, 0)
  end

  @tag player: true
  test "Parcel 拒绝在途导出和覆盖，静止开态与锁随新身份迁移", c do
    box = {{0, 1, 0}, {4, 2, 2}}

    {:ok, _} =
      World.movable_part_intent(c.w, c.actor, %{
        parent_id: {c.b, 0},
        child_slot: 1,
        action: 3,
        param: 3,
        request_id: 2,
        client_intent_seq: 2
      })

    {:ok, closed} = World.parcel_export(c.w, box)
    {:ok, _} = act(c, 3)
    assert {:error, :movable_in_transit} = World.parcel_export(c.w, box)
    assert {:error, :movable_in_transit} = World.parcel_install(c.w, "busy", closed, {0, 0, 0})
    WorldClock.advance(c.clock, 500)
    {:ok, p} = World.parcel_export(c.w, box)
    assert {:ok, bytes} = VoxelRegion.ParcelCodec.encode(p)
    assert {:ok, ^p} = VoxelRegion.ParcelCodec.decode(bytes)
    missing = Map.delete(p, :movable_parts)
    assert World.Parcel.fingerprint(p) != World.Parcel.fingerprint(missing)

    assert {:error, :invalid_movable_parts} =
             World.parcel_install(c.w, "invalid", missing, {6, 0, 0})

    assert {:ok, %{seq: seq}} = World.parcel_install(c.w, "copy", p, {6, 0, 0})

    assert %{state: :open, leaf_id: {^seq, 1}, lock_policy: %{mode: :locked}} =
             :sys.get_state(c.w).movable_parts[{{seq, 0}, 1}]

    assert World.instance_cells(c.w, {seq, 1}) == {:ok, [{8, 1, 1}]}
    assert :ok = World.compact(c.w)
    stop_supervised!(World)
    restored = start_supervised!({World, c.opts})

    assert %{state: :open, leaf_id: {^seq, 1}, lock_policy: %{mode: :locked}} =
             :sys.get_state(restored).movable_parts[{{seq, 0}, 1}]
  end

  test "反弹空事务不能复用原轨迹合窗键", c do
    {:ok, _} = act(c, 1)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    box = {{0, 0, 0}, {1, 1, 1}}

    freeze = fn ->
      World.WindowSnapshot.freeze_view(:sys.get_state(c.w), box, include_properties: false)
    end

    a = freeze.()
    WorldClock.advance(c.clock, 500)
    World.seq(c.w)
    b = freeze.()
    assert a.payload_epoch == b.payload_epoch

    refute VoxelRegion.CanonicalFeed.collision_key(a, box) ==
             VoxelRegion.CanonicalFeed.collision_key(b, box)
  end

  @tag player: true, thermal: true, mat: 13
  test "两端受阻解体也结转相态微格焓和完整度", c do
    before = :sys.get_state(c.w).phase_inventory[{1001, 13}]
    {:ok, _} = act(c, 2)
    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    {:ok, _} = World.apply_edit(c.w, {1, 1, 1}, 19)
    WorldClock.advance(c.clock, 500)
    World.seq(c.w)
    after_value = :sys.get_state(c.w).phase_inventory[{1001, 13}]
    assert elem(after_value, 1) == elem(before, 1) + 4096
    assert elem(after_value, 0) != elem(before, 0)
  end

  @tag log: VoxelRegion.OverlayLog.Db
  test "PG 行级元数据和冷 VM 保留关节全表、冻结包及删除墓碑", c do
    alias VoxelRegion.OverlayLog
    alias DataService.Voxel.OverlayLogStore
    {:ok, _} = act(c, 1)
    parts = :sys.get_state(c.w).movable_parts
    # 独立内容版本，只测试正式 PG checkpoint 和增量元数据行的往返。
    cv = 94_239_505
    :ok = OverlayLogStore.reset_world(cv)
    on_exit(fn -> OverlayLogStore.reset_world(cv) end)
    key = {{c.b, 0}, 1}
    base = %{seq: 1, entries: [], coarse: [], movable_parts: parts}
    drop = %{seq: 2, entries: [], coarse: [], movable_parts_delta: %{key => nil}}
    assert :ok = OverlayLog.Db.checkpoint(cv, base)
    assert :ok = OverlayLog.Db.append(cv, drop)
    assert OverlayLog.Db.replay(cv) == [base, drop]
    rows = OverlayLogStore.read_all(cv)
    assert [%{kind: 3}, %{kind: 3}] = rows
    verify_cold(rows, c.opts[:root])
  end

  @tag log: VoxelRegion.OverlayLog.Db, player: true
  test "PG 已发布切点后的改锁与运动 WAL 在冷启动时一次收口", c do
    alias VoxelRegion.OverlayLog
    :ok = World.compact(c.w)
    key = {{c.b, 0}, 1}

    assert {:ok, lock} =
             World.movable_part_intent(c.w, c.actor, %{
               parent_id: {c.b, 0},
               child_slot: 1,
               action: 3,
               param: 3,
               request_id: 2,
               client_intent_seq: 2
             })

    {:ok, start} = act(c, 3)
    stop_supervised!(World)

    assert %{
             prefix: cut,
             txns: [
               %{seq: ^lock, movable_parts_delta: %{^key => %{lock_policy: %{mode: :locked}}}},
               %{
                 seq: ^start,
                 movable_parts_delta: %{
                   ^key => %{transit: %{snapshot: %{micro: [_]}, solid: %{seq: ^start}}}
                 }
               }
             ]
           } = OverlayLog.Db.load_head(123, World.Pages.activity_code())

    assert cut == c.b
    verify_cold(DataService.Voxel.OverlayLogStore.read_all(123), c.opts[:root])
    w = start_supervised!({World, c.opts})
    assert World.seq(w) == start + 1
    assert World.instance_cells(w, {c.b, 1}) == {:ok, [{2, 1, 1}]}

    assert %{state: :open, transit: nil, lock_policy: %{mode: :locked}} =
             :sys.get_state(w).movable_parts[key]

    assert :sys.get_state(w).published_contact_solids == %{}
  end

  defp verify_cold(rows, root) do
    files =
      for %{kind: 3, seq: seq, payload: bytes} <- rows do
        path = Path.join(root, "meta-#{seq}")
        File.write!(path, bytes)

        File.write!(
          path <> ".expected",
          :erlang.term_to_binary(VoxelRegion.OverlayLog.term(bytes), [:deterministic])
        )

        path
      end

    assert length(files) == 2
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    # 新 VM 只给 ebin，期望字节在安全解码之后比较，不能预先引入日志字段原子。
    code = """
    for path <- System.argv() do
      bytes=File.read!(path)
      value=VoxelRegion.OverlayLog.term(bytes)
      true = :erlang.term_to_binary(value,[:deterministic]) == File.read!(path<>".expected")
    end
    IO.write("ok")
    """

    assert {"ok", 0} =
             System.cmd("elixir", paths ++ ["-e", code, "--"] ++ files,
               stderr_to_stdout: true,
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )
  end
end
