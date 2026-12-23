defmodule VoxelRegion.WorldMechanismsTest do
  use ExUnit.Case, async: false
  alias VoxelRegion.{World, Prefab, TestSupport}
  import VoxelRegion.PrefabFixture, only: [bytes: 1, bytes: 2, bytes: 3]
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Source, WorldClock}
  alias MmoContracts.Voxel.{MechanismSnapshot, Codec, Payload}
  @v7_catalog "7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8"

  @doc false
  def now(clock), do: WorldClock.now(clock) * 1000

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_mech_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({WorldClock, 0})

    props =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    opts = [
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: context[:source] || Source,
      log: TestSupport.Log,
      root: root,
      observer: self(),
      name: nil,
      clock: {WorldClock, clock},
      server_clock: {__MODULE__, clock},
      property_catalog_path: props,
      magic_catalog_path:
        if(context[:magic],
          do: Path.join(Path.dirname(Catalog.published_path()), @v7_catalog <> ".json"),
          else: Catalog.published_path()
        ),
      thermal_environment_path: "test/fixtures/combustion/environment-radiation.json",
      production_materials: [11, 19, 91]
    ]

    opts =
      if context[:no_magic],
        do: Keyword.drop(opts, [:magic_catalog_path, :thermal_environment_path]),
        else: opts

    opts = Keyword.merge(opts, context[:options] || [])
    w = start_supervised!({World, opts})

    identity = %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    actor = %{
      cid: 1001,
      gate: self(),
      identity: identity,
      refresh: &Actor.tool_context/2,
      eye: {1.0, 2.25, 2.0},
      tick_us: 16667
    }

    a = Map.put(actor, :player, start_supervised!({Actor, actor}))
    %{w: w, a: a, clock: clock, root: root, opts: opts}
  end

  defp act(c, id, seq, action) do
    r =
      Map.merge(
        %{
          instance_id: id,
          part_index: if(id == {0, 0}, do: 0, else: 1),
          request_id: seq,
          logical_scene_id: 2,
          client_intent_seq: seq
        },
        action
      )

    {:ok, bytes} = Codec.encode({:voxel_mechanism_intent, r})
    {:ok, {:voxel_mechanism_intent, msg}} = Codec.decode(bytes)
    World.mechanism_intent(c.w, c.a, msg)
  end

  defp steps(c, n) do
    Enum.reduce(1..n, nil, fn _, _ ->
      WorldClock.advance(c.clock, 50)
      World.mechanism_snapshot(c.w)
    end)
  end

  @lamp %{
    digest: Base.decode16!(@v7_catalog, case: :lower),
    bytes:
      Base.decode16!("020101000700010002000096000000000000010010006401001b21f40000", case: :lower)
  }
  @timer %{
    @lamp
    | bytes:
        Base.decode16!(
          "020101000700010002000096000000000000010010006401001b21f40001000100230064ff0100400000fa00",
          case: :lower
        )
  }

  @tag :no_magic
  test "未配置生产魔法目录时拒绝发布玩家术式，原生机构不受影响", c do
    assert {:error, :magic_unavailable} =
             World.publish_prefab(c.w, c.a, bytes("streetlamp", 4, @lamp))

    assert World.published_prefabs(c.w) == []
  end

  @tag :magic
  test "v7 原灯和定时灯按源程序发布、读回、放置与逐热拍出光", c do
    assert World.magic_digest(c.w) == @lamp.digest

    assert {:error, :invalid_definition} =
             World.publish_prefab(c.w, c.a, bytes("streetlamp", 4, %{@lamp | digest: <<0::256>>}))

    assert World.published_prefabs(c.w) == []

    original = bytes("streetlamp", 4, @lamp)
    assert byte_size(original) == 802
    assert {:ok, original_id} = World.publish_prefab(c.w, c.a, original)

    assert Base.encode16(original_id, case: :lower) ==
             "5a4d20431530ce27d80357e389d22af238ca70fc11d7d8d67f5c0605c21b5d17"

    timed = bytes("streetlamp", 4, @timer)
    assert byte_size(timed) == 816
    assert {:ok, id} = World.publish_prefab(c.w, c.a, timed)

    assert Base.encode16(id, case: :lower) ==
             "f2b1bf7e50190937dfa0a742f08d82af327cf2552789a6f59aab71d1aa14ff0d"

    assert {:ok, ^timed} = World.prefab_definition(c.w, id)

    assert Map.new(Prefab.load_published(Path.join(c.root, "prefabs")), &{&1.id, &1.bytes}) ==
             %{original_id => original, id => timed}

    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 0, 2}, 11)
    assert {:ok, _} = World.material_supply(c.w, 1001, "lamp", %{11 => 4096 * 25, 19 => 4096 * 5})
    request = %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 1}
    fund(c)
    assert {:ok, birth} = World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, request)
    key = {birth, 0}
    assert :ok = World.mechanism_supply_link(c.w, 1001, key, 1_000_000)

    assert [%{instance_id: ^key, definition_id: ^id, parts: [%{energy_j: energy}]}] =
             World.mechanism_snapshot(c.w)

    assert energy == 50_000

    assert [%{parts: [%{light_w: 100.0}]}] = steps(c, 10)
    c = restart(c)

    for power <- [100.0, 250.0, 250.0] do
      assert [%{instance_id: ^key, parts: [%{light_w: ^power, seated: false}]}] = steps(c, 10)
    end

    c = restart(c)
    assert [%{parts: [%{light_w: 250.0}]}] = World.mechanism_snapshot(c.w)
    assert {:ok, _} = act(c, key, 2, %{action: :set_power, mode: :isolate})
    assert [%{parts: [%{light_w: +0.0}]}] = steps(c, 10)
    assert {:ok, _} = act(c, key, 3, %{action: :set_power, mode: :restore})

    for power <- [100.0, 100.0, 250.0] do
      assert [%{instance_id: ^key, parts: [%{light_w: ^power}]}] = steps(c, 10)
    end
  end

  test "路灯灯头中心只接纳外露面，v6 发布目录与按 ID 读取保留原始字节", c do
    assert {:error, :invalid_definition} = World.publish_prefab(c.w, c.a, bytes("streetlamp", 2))
    assert World.published_prefabs(c.w) == []

    gold = bytes("streetlamp", 4)
    assert byte_size(gold) == 728
    assert {:ok, id} = World.publish_prefab(c.w, c.a, gold)

    assert Base.encode16(id, case: :lower) ==
             "cdf344fd89f809aae0c83d007324eb10cd3eafb2aeb84d4f6f1d5275232fdaa3"

    assert {:ok, ^gold} = World.prefab_definition(c.w, id)
    assert [%{id: ^id, bytes: ^gold}] = Prefab.load_published(Path.join(c.root, "prefabs"))
  end

  # 独立按小端字段生成的 Phase B 摘要。
  for {name, fixed, dynamic, digest} <- [
        {"chandelier", 1, 6, "4274dbcac92aeecb53970330c32112f9feafa3b3024ff3263627b10ceb30e269"},
        {"streetlamp", 25, 5, "bf54e7ca87880fc16a7eab9fbfe5f7f653583d4e2112566d18fa240695cb7117"}
      ] do
    test "发布、付费放置、连续复制与移除 #{name}", c do
      w = c.w
      assert {:ok, _} = World.apply_edit(w, :operator, {1, 0, 2}, 11)
      assert {:ok, id} = World.publish_prefab(w, c.a, bytes(unquote(name)))
      assert Base.encode16(id, case: :lower) == unquote(digest)

      assert {:ok, _} =
               World.material_supply(w, 1001, "mech", %{
                 11 => 4096 * unquote(fixed),
                 19 => 4096 * unquote(dynamic)
               })

      assert {:ok, _} = act(c, {0, 0}, 1, %{action: :subscribe})
      request = %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 2}
      fund(c)
      assert {:ok, birth} = World.prefab_intent(w, c.a, :voxel_prefab_place_v1, request)
      key = {birth, 0}
      assert :ok = World.mechanism_supply_link(w, 1001, key, 1_000_000)
      assert Enum.all?(World.material_balances(w, 1001), &(&1.balance == 0))
      payload = TestSupport.payload(w, 0, {0, 0, 0})

      assert Enum.sum_by(payload.refined, fn {_, slots} -> Enum.count(slots) end) ==
               unquote(fixed)

      assert Payload.value(payload, Payload.local({0, 0, 0}, {1, 0, 2})) |> elem(0) == 11
      assert [%{instance_id: ^key, definition_id: ^id, parts: [p]}] = steps(c, 10)
      assert p.light_w == 100 and not p.seated and p.clearance_m > 0

      assert_receive {:mmo_reliable, _, 2,
                      %MechanismSnapshot{instances: [%{instance_id: ^key}]} = snap}

      assert {:ok, b} = Codec.encode_m1(snap)
      assert {:ok, ^snap} = Codec.decode_m1(b)
      kick = %{action: :kick, dv: {0.12, 0, 0}, dw: {0, 0, 0.1}}
      assert {:ok, _} = act(c, key, 3, kick)
      assert {:ok, _} = act(c, key, 3, kick)
      assert [%{parts: [moved]}] = steps(c, 2)
      assert abs(hd(moved.pose) - hd(p.pose)) > 0.001
      assert {:ok, _} = act(c, key, 4, %{action: :set_load, kg: 0.4})
      assert {:ok, _} = act(c, key, 5, %{action: :set_power, mode: :cut})
      assert [%{power_enabled: false, parts: [%{extra_load_kg: 0.4}]}] = steps(c, 1)
      assert {:ok, _} = act(c, key, 6, %{action: :set_power, mode: :isolate})
      assert [%{parts: [off]}] = steps(c, 20)
      assert off.seated and off.light_w == 0 and off.energy_j == 0
      assert Enum.at(off.pose, 1) > 1.0

      assert abs(off.clearance_m) < 1.0e-8
      assert Enum.at(off.pose, 1) < unquote(if name == "chandelier", do: 1.25, else: 2.8)

      assert {:ok, _} = act(c, key, 7, %{action: :set_power, mode: :restore})
      assert [%{parts: [%{light_w: 100.0}]}] = steps(c, 10)

      assert {:ok, _} =
               World.prefab_intent(w, c.a, :voxel_prefab_remove_v1, %{
                 instance_id: key,
                 client_intent_seq: 8
               })

      assert World.mechanism_snapshot(w) == []
      assert TestSupport.payload(w, 0, {0, 0, 0}).refined == %{}

      assert Enum.sum_by(World.material_balances(w, 1001), & &1.balance) ==
               4096 * (unquote(fixed) + unquote(dynamic))

      assert {:error, :instance_not_found} = act(c, key, 9, kick)
    end
  end

  test "动态净空与动态材料均在提交前裁决，拒绝后无静态残留", c do
    fund(c)
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, _} = World.material_supply(c.w, 1001, "anchor", %{11 => 4096})
    # 锚点上移五微格，使顶锚与灯身分别落在两个宏格。
    request = %{definition_id: id, anchor: {8, 13, 16}, orientation: 0, client_intent_seq: 1}
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 2, 2}, 11)
    assert {:error, :occupied} = World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, request)
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 2, 2}, 0)

    assert {:error, :insufficient_material} =
             World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, %{
               request
               | client_intent_seq: 2
             })

    assert World.mechanism_snapshot(c.w) == []
    assert TestSupport.payload(c.w, 0, {0, 0, 0}).refined == %{}
  end

  test "旋转后以世界坐标施力，角色距离和冲量上限均生效", c do
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, birth} = World.place_prefab(c.w, id, {8, 8, 16}, 1)
    assert [%{orientation: 1, parts: [%{pose: [x, _, z | _]}]}] = World.mechanism_snapshot(c.w)
    assert {x, z} == {0.6875, 2.3125}
    key = {birth, 0}
    kick = %{action: :kick, dv: {0.1, 0, 0}, dw: {0, 0, 0}}
    assert {:error, :out_of_range} = act(c, key, 1, %{kick | dv: {100, 0, 0}})
    assert {:ok, _} = act(c, key, 2, kick)
    assert [%{parts: [%{pose: [after_x | _]}]}] = steps(c, 1)
    assert after_x > x
    :ok = GenServer.call(c.a.player, {:eye, {100, 100, 100}})
    assert {:error, :out_of_reach} = act(c, key, 3, kick)
    assert {:ok, _} = World.remove_prefab(c.w, key)
    assert World.mechanism_snapshot(c.w) == []
  end

  test "真实支撑拆除后释放接触，抛落到下一层", c do
    assert {:ok, _} = World.apply_edits(c.w, [{{1, 0, 2}, 11}, {{1, 1, 2}, 11}])
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, birth} = World.place_prefab(c.w, id, {8, 8, 16}, 0)
    assert {:ok, _} = act(c, {birth, 0}, 1, %{action: :set_power, mode: :isolate})
    assert [%{parts: [%{seated: true, pose: [_, high | _]}]}] = steps(c, 16)
    assert_in_delta high, 2 + 1 / 12, 1.0e-7
    steps(c, 4)
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 1, 2}, 0)
    c = restart(c)
    assert [%{parts: [%{seated: false}]}] = World.mechanism_snapshot(c.w)
    assert [%{parts: [%{seated: true, pose: [_, low | _]}]}] = steps(c, 16)
    assert_in_delta low, 1 + 1 / 12, 1.0e-7
  end

  defp fund(c) do
    assert {:ok, _} = World.send_caster_state(c.w, 1001, 0, {self(), c.a.identity})
    balance(c.w)
  end

  defp balance(w) do
    {:ok, status} = World.caster_state(w, 1001)
    round(status.energy_j * 1000)
  end

  defp fixture(c) do
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 0, 2}, 11)
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 1}
  end

  defp install(c, r) do
    assert {:ok, _} = World.material_supply(c.w, 1001, "mech", %{11 => 4096, 19 => 4096 * 6})
    assert {:ok, birth} = World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, r)
    {birth, 0}
  end

  defp restart(c) do
    stop_supervised!(World)
    %{c | w: start_supervised!({World, c.opts})}
  end

  for cut <- [false, true] do
    test "偏转负载冷启与拆除墓碑 cut=#{cut}", c do
      fund(c)
      id = install(c, fixture(c))
      assert {:ok, _} = act(c, id, 2, %{action: :kick, dv: {0.1, 0, 0}, dw: {0, 0, 0.1}})
      assert {:ok, _} = act(c, id, 3, %{action: :set_load, kg: 0.1})
      rows = steps(c, 10)

      rows =
        if unquote(cut) do
          assert :ok = World.compact(c.w)
          steps(c, 3)
        else
          rows
        end

      left = balance(c.w)
      if unquote(cut), do: assert(:ok == World.compact(c.w))
      c = restart(c)
      assert World.mechanism_snapshot(c.w) == rows
      assert balance(c.w) == left
      assert steps(c, 1) != rows
      audit = World.mechanism_accounting(c.w).audit[id]
      assert audit.max_impulse_error_ns < 1.0e-8
      assert audit.max_angular_error_nms < 1.0e-7
      assert audit.max_abs_residual_j < 0.001
      assert World.mechanism_accounting(c.w).gap_mj == 0
      assert {:ok, _} = World.remove_prefab(c.w, id)
      c = restart(c)
      assert World.mechanism_snapshot(c.w) == []
      assert World.mechanism_accounting(c.w).gap_mj == 0
    end
  end

  test "吊灯以合法上限向上扰动一拍后可冷启续算", c do
    id = authored(c)
    assert {:ok, _} = act(c, id, 1, %{action: :kick, dv: {0, 3.0, 0}, dw: {0, 0, 0}})
    rows = steps(c, 10)
    c = restart(c)
    assert World.mechanism_snapshot(c.w) == rows
    assert World.mechanism_accounting(c.w).gap_mj == 0
    assert steps(c, 1) != rows
  end

  for {field, reason} <- [
        v: "unsupported_version",
        kinetic_mj: "invalid_drive",
        e_th_mj: "invalid_drive",
        owner_cid: "invalid_owner",
        mismatch: "owner_mismatch",
        supply_links: "invalid_supply",
        audit: "energy_residual",
        seat: "invalid_seat",
        light_sum: "invalid_light",
        glow_limit: "invalid_light",
        mechanical_light: "invalid_light",
        spell: "invalid_drive"
      ] do
    test "冷启拒绝篡改的机构记录 #{field}", c do
      r = fixture(c)
      {:ok, birth} = World.place_prefab(c.w, r.definition_id, r.anchor, 0)
      stop_supervised!(World)
      # 仅向停服文件注入一条损坏的日志后缀。
      path = Path.join(c.root, "overlay.log")
      txn = List.last(VoxelRegion.OverlayLog.File.replay(path))
      id = {birth, 0}
      bad = tamper(txn.mechanisms_delta[id], unquote(field), txn.seq + 1)

      :ok =
        VoxelRegion.OverlayLog.File.append(path, %{
          seq: txn.seq + 1,
          entries: [],
          coarse: [],
          mechanisms_delta: %{id => bad}
        })

      assert {:error, reason} = start_supervised({World, c.opts})
      assert inspect(reason) =~ unquote(reason)
    end
  end

  defp tamper(r, :v, _), do: %{r | v: 2}
  defp tamper(r, :owner_cid, _), do: %{r | owner_cid: -1}
  defp tamper(r, :mismatch, _), do: %{r | owner_cid: 1002}
  defp tamper(r, :supply_links, _), do: %{r | supply_links: %{0 => %{power_w: 100}}}
  defp tamper(r, :audit, _), do: update_in(r.audit.baseline_j, &(&1 + 5000))

  defp tamper(r, :seat, seq),
    do: %{
      r
      | revision: seq,
        seats: %{"body" => %{id: {:macro, {1, -3, 2}}, normal: {0.0, 1.0, 0.0}}}
    }

  defp tamper(r, :light_sum, _), do: put_in(r, [:mounts, Access.all(), :light_w], 1.0e308)
  defp tamper(r, :glow_limit, _), do: put_in(r, [:mounts, Access.at(1), :light_w], 1.0e308)
  defp tamper(r, :mechanical_light, _), do: put_in(r, [:mounts, Access.at(0), :light_w], 1.0)
  defp tamper(r, :spell, _), do: put_in(r, [:mounts, Access.at(0), :drive, :glow_w], 100)
  defp tamper(r, key, _), do: put_in(r, [:mounts, Access.at(0), :drive, key], 1_000_000)

  defp authored(c) do
    r = fixture(c)
    {:ok, birth} = World.place_prefab(c.w, r.definition_id, r.anchor, 0)
    {birth, 0}
  end

  test "最后一格固定宏格被编辑时同笔退休，冷启不留孤儿", c do
    cell = {:micro, {0, 0, 0}}

    parts = [
      %{id: "F", role: :fixed, cells: [{:macro, {-1, 0, 0}}]},
      %{id: "D", role: :dynamic, cells: [cell]}
    ]

    mount = %{id: "A", part: "D", cell: cell, program: {:glow, 100, 3000}, auto_trimmed: false}

    bytes =
      Prefab.encode(%{
        children: [],
        cells: [{{0, 0, 0}, 19}],
        macro_cells: [{{-1, 0, 0}, 11}],
        mechanism: %{parts: parts, mounts: [mount]}
      })

    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes)
    assert {:ok, birth} = World.place_prefab(c.w, id, {8, 8, 16}, 0)
    key = {birth, 0}
    assert {:ok, _} = act(c, {0, 0}, 1, %{action: :subscribe})
    assert_receive {:mmo_reliable, _, 2, %MechanismSnapshot{instances: [%{instance_id: ^key}]}}
    assert {:ok, _} = World.apply_edit(c.w, :operator, {0, 1, 2}, 0)
    assert World.mechanism_snapshot(c.w) == []
    assert_receive {:mmo_reliable, _, 2, %MechanismSnapshot{instances: []}}
    assert World.mechanism_accounting(c.w).gap_mj == 0

    assert %{mechanisms_delta: %{^key => nil}} =
             List.last(VoxelRegion.OverlayLog.File.replay(Path.join(c.root, "overlay.log")))

    c = restart(c)
    assert World.mechanism_snapshot(c.w) == []
    assert World.mechanism_accounting(c.w).gap_mj == 0
  end

  test "供能拒绝畸形角色与损坏刷新结果", c do
    id = authored(c)

    for actor <- [
          %{refresh: :invalid},
          %{c.a | refresh: nil},
          %{c.a | refresh: fn _, _ -> {:ok, %{}} end},
          %{c.a | refresh: fn _, _ -> raise "刷新失败" end}
        ] do
      assert {:error, :invalid_actor} = World.mechanism_supply_link(c.w, actor, id, 1)
    end
  end

  test "领地保护同时约束绑定和解除", c do
    id = authored(c)
    assert :ok = World.mechanism_supply_link(c.w, 1001, id, 1000)
    assert {:ok, _} = World.author_regions(c.w, [%{holder: :reserved, min: {1, 2}, max: {1, 2}}])
    assert {:error, :protected_region} = World.mechanism_supply_link(c.w, c.a, id, 2000)
    assert {:error, :protected_region} = World.mechanism_supply_unlink(c.w, 1001, id)
  end

  test "地块只切中吊灯边缘格时禁止导出和覆盖", c do
    box = {{0, 2, 2}, {1, 3, 3}}
    {:ok, empty} = World.parcel_export(c.w, box)
    r = fixture(c)
    {:ok, _} = World.place_prefab(c.w, r.definition_id, {6, 8, 16}, 0)
    seq = World.seq(c.w)
    export = World.parcel_export(c.w, box)
    install = World.parcel_install(c.w, "edge", empty, {0, 0, 0})

    result = fn
      {:ok, _} -> :ok
      error -> error
    end

    rejected = {:error, :dynamic_mechanism_unsupported}
    assert {result.(export), result.(install)} == {rejected, rejected}
    assert World.seq(c.w) == seq
  end

  test "相切可导出，扰动后格心尚在盒外但格体已进入则拒绝", c do
    box = {{0, 2, 2}, {1, 3, 3}}
    r = fixture(c)
    {:ok, birth} = World.place_prefab(c.w, r.definition_id, {7, 8, 16}, 0)
    assert {:ok, _} = World.parcel_export(c.w, box)
    assert {:ok, _} = act(c, {birth, 0}, 1, %{action: :kick, dv: {-0.5, 0, 0}, dw: {0, 0, 0}})
    assert [%{parts: [%{pose: [x | _]}]}] = steps(c, 1)
    assert x - 1 / 8 > 1 and x - 3 / 16 < 1
    assert {:error, :dynamic_mechanism_unsupported} = World.parcel_export(c.w, box)
  end

  test "地块不能带走或覆盖活动机构", c do
    box = {{0, 0, 0}, {4, 4, 4}}
    {:ok, empty} = World.parcel_export(c.w, box)
    authored(c)
    assert {:error, :dynamic_mechanism_unsupported} = World.parcel_export(c.w, box)
    # 只覆盖锚点的子盒也不能割走活动机构。
    assert {:error, :dynamic_mechanism_unsupported} =
             World.parcel_export(c.w, {{1, 1, 2}, {2, 2, 3}})

    assert {:error, :dynamic_mechanism_unsupported} =
             World.parcel_install(c.w, "replace", empty, {0, 0, 0})
  end

  test "无魔法目录可扣历史余额，不向已登记接收者发目录状态", c do
    fund(c)
    id = authored(c)
    assert :ok = World.mechanism_supply_link(c.w, 1001, id, 100_000)

    c =
      restart(%{c | opts: Keyword.drop(c.opts, [:magic_catalog_path, :thermal_environment_path])})

    assert {:error, :magic_unavailable} =
             World.send_caster_state(c.w, 1001, 1, {self(), c.a.identity})

    steps(c, 20)
    assert %{gap_mj: 0, sources: %{caster_supplied_mj: n}} = World.mechanism_accounting(c.w)
    assert n > 0
  end

  defmodule MissingSource do
    @moduledoc "只测试，按场景开关模拟相邻基线页缺失。"
    defdelegate open(opts), to: Source
    defdelegate content_version(s), to: Source
    defdelegate world_dir(s), to: Source
    defdelegate generated(s), to: Source
    defdelegate ensure(s, l, r), to: Source

    def read(s, l, r) do
      if l == 0 and elem(r, 0) < 0 and File.exists?(Path.join(s.root, "missing")),
        do: {:error, :missing},
        else: Source.read(s, l, r)
    end
  end

  @tag source: MissingSource, options: [decoded_cache_bytes: 0]
  test "晶石邻页缺失时本拍链供和驱动全部回滚", c do
    fund(c)
    id = authored(c)
    :ok = World.mechanism_supply_link(c.w, 1001, id, 1)
    steps(c, 19)
    before = World.mechanism_accounting(c.w)
    seq = World.seq(c.w)
    left = balance(c.w)
    path = Path.join(c.root, "missing")
    File.touch!(path)
    assert ExUnit.CaptureLog.capture_log(fn -> steps(c, 1) end) =~ "mechanism_supply_failed"
    assert balance(c.w) == left and World.seq(c.w) == seq
    assert World.mechanism_accounting(c.w) == before
    File.rm!(path)
    steps(c, 1)
    assert balance(c.w) < left
  end

  @tag options: [persist_backlog: %{suffix_txns: {3, 5, 7}}]
  @tag :slice4_resume
  test "写回积压暂停时钟，硬上限只拒绝写，发布后自动恢复", c do
    id = authored(c)
    steps(c, 3)
    [{_, first, _, _} | _] = :sys.get_state(c.w).mechanisms[id].motion_frames
    :ok = World.compact(c.w)
    writer = :sys.get_state(c.w).page_store.writer
    :ok = :sys.suspend(writer)

    try do
      for n <- 1..5,
          do: assert({:ok, _} = World.material_supply(c.w, 1001, "load-#{n}", %{11 => 1}))

      assert World.stats(c.w).persist_level == :mid
      before = World.mechanism_snapshot(c.w)
      assert steps(c, 10) == before
      assert World.stats(c.w).persist_paused

      for n <- 6..7,
          do: assert({:ok, _} = World.material_supply(c.w, 1001, "load-#{n}", %{11 => 1}))

      assert World.stats(c.w).persist_level == :hard
      assert {:ok, _} = act(c, {0, 0}, 1, %{action: :subscribe})
      assert {:error, :persist_backlog} = act(c, id, 2, %{action: :set_power, mode: :cut})
      assert {:error, :persist_backlog} = World.mechanism_supply_link(c.w, 1001, id, 1)
      assert {:error, :persist_backlog} = World.mechanism_supply_unlink(c.w, 1001, id)
      assert steps(c, 10) == before
    after
      :ok = :sys.resume(writer)
    end

    :ok = World.compact(c.w)

    # 发布先回复 compact 再唤醒时钟，读回同一 World 已完成积压重估后再拨时钟。
    assert %{persist_paused: false, persist_level: :ok} = World.stats(c.w)
    steps(c, 2)
    resumed = :sys.get_state(c.w)
    limit = World.Mechanisms.projectile_limit(resumed, first, first + 1_100_000)
    assert [%{parts: [%{light_w: 100.0}]}] = steps(c, 5)
    later = :sys.get_state(c.w)
    assert limit == first + 1_100_000
    assert World.Mechanisms.projectile_limit(later, limit, first + 1_350_000) == first + 1_350_000

    # 只在脱离 World 的快照中采样同一枚远处物理弹，保留真实写回暂停期间的机构历史。
    shot = %{
      origin: {200, 5, 5},
      velocity: {40, 0, 0},
      t0_us: first - 50_000,
      flight: %{source: nil, age_s: 0.05},
      massless: true,
      mass_g: nil,
      coupling: [],
      half: {0.1, 0.1, 0.1}
    }

    for mechanisms <- [%{}, later.mechanisms] do
      sample = %{later | mechanisms: mechanisms, thermal: %{structures: %{{71, 0} => %{body: shot}}}}
      task = World.Projectiles.poll(sample).projectile_task
      assert {[{{71, 0}, 0.05, {:sample, 1.4, nil, nil, _}}], _} = Task.await(task)
    end
  end

  test "机构依赖共享装页失败进入模拟故障，显式重试再唤醒", c do
    authored(c)

    # 回调单测。在脱离 World 的快照里模拟已持有待读令牌的共享任务，绝不改写运行世界。
    s = :sys.get_state(c.w)
    {_, [key | keys], _} = World.Mechanisms.dependencies(s)
    ref = make_ref()

    task = %{
      entries: [],
      pid: self(),
      request: {[], [key], []},
      attempt: 0,
      started: System.monotonic_time(:microsecond)
    }

    s = %{
      s
      | resident: MapSet.new(keys),
        page_load: %{s.page_load | tasks: %{ref => task}, pending: %{key => ref}}
    }

    {:noreply, s} = World.handle_info({:mechanism_tick, s.mechanism_due}, s)
    {:noreply, s} = World.handle_info({:DOWN, ref, :process, self(), :unavailable}, s)
    assert %{status: :failed, reason: :unavailable} = World.PageLoad.failure(s)
    assert s.mechanism_due == nil
    ref = make_ref()
    s = %{s | page_load: %{s.page_load | tasks: %{ref => task}, pending: %{key => ref}}}
    {{:loading, _}, s} = World.PageLoad.retry(s)
    s = %{s | resident: :all}
    {:noreply, s} = World.handle_info({:DOWN, ref, :process, self(), :normal}, s)
    assert s.page_load.sim == nil and is_integer(s.mechanism_due)
  end

  test "替换后只恢复新实例，退役能量不退款", c do
    r = fixture(c)
    {:ok, birth} = World.place_prefab(c.w, r.definition_id, r.anchor, 0)
    {:ok, id} = World.publish_prefab(c.w, c.a, bytes("streetlamp"))
    {:ok, replaced} = World.replace_prefab(c.w, {birth, 0}, id)
    c = restart(c)
    assert [%{instance_id: {^replaced, 0}, definition_id: ^id}] = World.mechanism_snapshot(c.w)
    assert %{gap_mj: 0, sources: %{authored_mj: n}} = World.mechanism_accounting(c.w)
    assert n > 0
  end

  test "缺少定义拒绝冷启", c do
    r = fixture(c)
    {:ok, _} = World.place_prefab(c.w, r.definition_id, r.anchor, 0)
    stop_supervised!(World)
    File.rename!(Path.join(c.root, "prefabs"), Path.join(c.root, "missing"))
    assert {:error, reason} = start_supervised({World, c.opts})
    assert inspect(reason) =~ "missing_definition"
  end

  test "热拍日志失败不扣链供余额，重启保留上一次成功控制", c do
    fund(c)
    id = install(c, fixture(c))
    assert :ok = World.mechanism_supply_link(c.w, c.a, id, 1_000_000)
    steps(c, 10)
    assert {:ok, _} = act(c, id, 2, %{action: :set_power, mode: :restore})
    rows = World.mechanism_snapshot(c.w)
    left = balance(c.w)
    File.write!(Path.join(c.root, "overlay.log.reject"), "")
    assert {:error, :test_disk_failure} = World.mechanism_supply_unlink(c.w, 1001, id)
    steps(c, 10)
    assert balance(c.w) == left
    assert World.mechanism_accounting(c.w).gap_mj == 0
    c = restart(c)
    assert World.mechanism_snapshot(c.w) == rows
    assert balance(c.w) == left
  end

  test "安装回滚，角色供能与聚灵石净得，断供落座后复起", c do
    r = fixture(c)

    assert {:error, :insufficient_energy} =
             World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, r)

    assert balance(c.w) == 0
    initial = fund(c)

    assert {:error, :insufficient_material} =
             World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, %{r | client_intent_seq: 2})

    assert balance(c.w) == initial
    assert World.mechanism_snapshot(c.w) == []
    # 承座在吊灯吸引半径内，驱动重建后才能重新起吊。
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 1, 2}, 11)
    id = install(c, %{r | client_intent_seq: 3})
    left = balance(c.w)
    assert left < initial
    bill = World.mechanism_accounting(c.w)
    assert bill.sources.caster_spent_mj == initial - left
    assert bill.per_mechanism[id].initial_mj == initial - left
    assert [%{bank_j: +0.0}] = World.mechanism_snapshot(c.w)
    assert :ok = World.mechanism_supply_link(c.w, 1001, id, 1_000_000)
    assert [%{parts: [%{seated: false, light_w: 100.0}]}] = steps(c, 30)
    assert balance(c.w) < left
    c = restart(c)
    left = balance(c.w)
    steps(c, 10)
    assert balance(c.w) < left
    assert :ok = World.mechanism_supply_unlink(c.w, 1001, id)
    assert {:ok, _} = World.apply_edit(c.w, :operator, {2, 1, 2}, 91)
    assert [%{parts: [%{seated: false, light_w: 100.0}]}] = steps(c, 30)
    account = World.mechanism_accounting(c.w)
    assert account.sources.crystal_supplied_mj > 0
    field = World.simulation_snapshot(c.w, [1001], {{0, 0, 0}, {5, 5, 5}}).anima_accounting

    assert_in_delta field.deviation_j,
                    field.ledger.field_background_j + field.pending_j +
                      Map.get(field.ledger, :anima_rest_shift_j, 0.0) -
                      field.ledger.field_taken_mj / 1000,
                    1.0e-6

    assert field.ledger.field_taken_mj ==
             field.ledger.field_loss_radiated_mj + account.sources.crystal_supplied_mj

    assert {:ok, _} = World.apply_edit(c.w, :operator, {2, 1, 2}, 0)

    assert Enum.reduce_while(1..600, false, fn _, _ ->
             case steps(c, 10) do
               [%{parts: [%{seated: true, light_w: +0.0, active_units: 0}]}] -> {:halt, true}
               _ -> {:cont, false}
             end
           end)

    # 先接低功率链，单拍买不起新驱动，重启前后都须保留余额与等待状态。
    assert :ok = World.mechanism_supply_link(c.w, 1001, id, 20_000)
    assert [%{power_enabled: true, bank_j: bank, parts: [%{seated: true}]}] = steps(c, 10)
    assert bank > 0
    assert [%{bank_j: bank2}] = steps(c, 10)
    assert_in_delta bank2 - bank, 10_000.0, 1.0e-8
    c = restart(c)

    assert [%{power_enabled: true, bank_j: ^bank2, parts: [%{seated: true}]}] =
             World.mechanism_snapshot(c.w)

    assert [%{bank_j: bank3}] = steps(c, 10)
    assert_in_delta bank3 - bank2, 10_000.0, 1.0e-8
    # 恒功率链在第 4 拍补齐费用，无需更改绑定。
    assert [%{parts: [%{seated: false, light_w: 100.0}]}] = steps(c, 20)

    assert %{gap_mj: 0, per_mechanism: %{^id => %{bank_residual_mj: 0, drive_residual_mj: 0}}} =
             World.mechanism_accounting(c.w)
  end

  test "锚在下窗而活动质心在上窗，拒绝空窗口", c do
    r = fixture(c)
    {:ok, _} = World.place_prefab(c.w, r.definition_id, {8, 63 * 8, 16}, 0)

    with_box = fn box ->
      %{c | a: %{c.a | refresh: fn _, _ -> {:ok, Map.put(c.a, :window_box, box)} end}}
    end

    assert {:error, :invalid_window} =
             act(with_box.({{0, 1, 0}, {1, 1, 1}}), {0, 0}, 1, %{action: :subscribe})

    assert {:ok, _} = act(with_box.({{0, 1, 0}, {1, 2, 1}}), {0, 0}, 2, %{action: :subscribe})
    assert_receive {:mmo_reliable, _, 2, %MechanismSnapshot{instances: [_]}}
  end

  test "双 Gate 跨 Y 窗只清一次，重入立即全态", c do
    r = fixture(c)
    {:ok, birth} = World.place_prefab(c.w, r.definition_id, {8, 640, 16}, 0)
    low = {{0, 0, 0}, {1, 1, 1}}
    high = {{0, 1, 0}, {1, 2, 1}}
    parent = self()
    gate = spawn_link(fn -> relay(parent) end)
    a = Map.put(c.a, :refresh, fn _, _ -> {:ok, Map.put(c.a, :window_box, low)} end)

    b = %{
      a
      | gate: gate,
        refresh: fn _, _ -> {:ok, Map.put(%{a | gate: gate}, :window_box, high)} end
    }

    sub = %{action: :subscribe}
    assert {:ok, _} = act(%{c | a: a}, {0, 0}, 1, sub)
    assert_receive {:mmo_reliable, _, 2, %MechanismSnapshot{instances: []}}
    assert {:ok, _} = act(%{c | a: b}, {0, 0}, 1, sub)
    assert_receive {:b, {:mmo_reliable, _, 2, %MechanismSnapshot{instances: [_], frame: first}}}
    assert {:monitors, monitors} = Process.info(c.w, :monitors)
    assert Enum.count(monitors, &(&1 == {:process, gate})) == 1
    World.update_mechanism_window(c.w, gate, b.identity, low)
    assert_receive {:b, {:mmo_reliable, _, 2, %MechanismSnapshot{instances: [], frame: cleared}}}
    assert cleared > first
    GenServer.call(c.a.player, {:eye, {1.0, 81.0, 2.0}})
    assert {:ok, _} = act(c, {birth, 0}, 2, %{action: :set_load, kg: 0.1})
    rows = steps(c, 10)
    World.update_mechanism_window(c.w, self(), a.identity, high)
    assert_receive {:mmo_reliable, _, 2, %MechanismSnapshot{instances: ^rows, frame: entered}}
    assert entered > cleared
    refute_receive {:b, _}
    identity = %{b.identity | session_epoch: 2}

    b = %{
      b
      | refresh: fn _, _ -> {:ok, Map.merge(b, %{identity: identity, window_box: high})} end
    }

    assert {:ok, _} = act(%{c | a: b}, {0, 0}, 1, sub)

    assert_receive {:b,
                    {:mmo_reliable, _, 2,
                     %MechanismSnapshot{instances: ^rows, identity: ^identity, frame: reconnected}}}

    assert reconnected > entered
    assert {:monitors, monitors} = Process.info(c.w, :monitors)
    assert Enum.count(monitors, &(&1 == {:process, gate})) == 1

    monitor = Process.monitor(gate)
    send(gate, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^gate, :normal}
    assert {:monitors, monitors} = Process.info(c.w, :monitors)
    refute {:process, gate} in monitors
  end

  defp relay(parent) do
    receive do
      :stop ->
        :ok

      msg ->
        send(parent, {:b, msg})
        relay(parent)
    end
  end
end
