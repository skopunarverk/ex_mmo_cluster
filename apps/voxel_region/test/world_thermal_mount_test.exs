defmodule VoxelRegion.WorldThermalMountTest do
  @moduledoc """
  只测试。独占文件世界与手动时钟，正式目录和 World 放拆入口。
  角色和地形源用测试替身。普通石格与术式石格相同，施法者脚下另有独立石块。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{Prefab, TestSupport, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @box {{0, 0, 0}, {5, 4, 5}}
  @cid 1001
  @plate {12, 8, 20}
  @neighbor {13, 8, 20}
  @exposed {28, 8, 20}
  # 与明处对照错开视线轴，区分隔空辐射和相邻面传热。
  @control {28, 8, 22}

  setup context do
    root =
      Path.join(System.tmp_dir!(), "plate_#{System.pid()}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({WorldClock, 0})

    props =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    opts = [
      name: nil,
      root: root,
      observer: self(),
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: Source,
      log: Log,
      clock: {WorldClock, clock},
      property_catalog_path: props,
      thermal_environment_path: "test/fixtures/combustion/environment-radiation.json",
      magic_catalog_path: context[:catalog] || Catalog.published_path(),
      production_materials: [11, 24, 43]
    ]

    w = start_world(opts)

    actor = %{
      cid: @cid,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {1.5, 2.5, 0.5},
      feet: {1.5, 1.0, 0.5},
      tick_us: 16_667,
      controller: :player
    }

    actor = Map.put(actor, :player, start_supervised!({Actor, actor}))
    assert {:ok, _} = World.apply_edits(w, [{{1, 0, 0}, 11}, {{1, 0, 2}, 11}, {{3, 0, 2}, 11}])

    assert {:ok, _} =
             World.material_supply(w, @cid, "thermal-fixture", %{
               11 => (context[:stones] || 3) * 4096
             })

    %{w: w, actor: actor, opts: opts, clock: clock}
  end

  defp start_world(opts) do
    w = start_supervised!({World, opts})
    :ok = TestSupport.activate_simulation(w, @box)
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, TestSupport.tiles(@box), self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000
    w
  end

  defp publish(c, heated, scale \\ :micro) do
    cells = [{{0, 0, 0}, 11}]

    base =
      if scale == :micro,
        do: %{cells: cells, children: []},
        else: %{cells: [], macro_cells: cells, children: []}

    defn =
      if heated do
        catalog = Catalog.load(c.opts[:magic_catalog_path])
        %{program: ir} = Enum.find(catalog.presets, &(&1.id == "scorch"))
        key = {scale, {0, 0, 0}}
        part = %{id: "part1", role: :fixed, cells: [key]}

        mount = %{
          id: "mount1",
          part: part.id,
          cell: key,
          face: 4,
          auto_trimmed: false,
          program: {:thermal, 15_000},
          source: %{digest: catalog.digest, bytes: ir}
        }

        Map.put(base, :mechanism, %{parts: [part], mounts: [mount]})
      else
        base
      end

    bytes = Prefab.encode(defn)
    assert {:ok, id} = World.publish_prefab(c.w, c.actor, bytes)
    assert {:ok, ^bytes} = World.prefab_definition(c.w, id)
    id
  end

  defp charge(c) do
    assert {:ok, _} = World.send_caster_state(c.w, @cid, 0, {self(), c.actor.identity})
    balance(c.w)
  end

  defp balance(w) do
    assert {:ok, %{energy_j: energy}} = World.caster_state(w, @cid)
    round(energy * 1000)
  end

  defp place(c, id, at, seq) do
    World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
      definition_id: id,
      anchor: at,
      orientation: 0,
      client_intent_seq: seq
    })
  end

  defp observe(w), do: TestSupport.observe(w, [@cid], TestSupport.tiles(@box))

  defp tick(w, changed \\ nil) do
    previous = World.seq(w)
    send(w, :thermal_commit)

    assert_receive {:canonical_delta, %{transaction_seq: seq, transaction: txn}}
                   when seq > previous,
                   5_000

    if changed do
      {id, color} = changed
      assert txn.structure_states[id].glow_color == color
    end

    next = observe(w)
    assert next.seq > previous
    next
  end

  defp temperature(s, {birth, _} = owner, point) do
    key = {1, point, birth, owner, 11}

    case s.damage[key] do
      nil ->
        assert s.damage[{2, owner}].material == 11
        293.15

      %{temperature_kelvin: k} when is_number(k) ->
        k
    end
  end

  defp closed!(t) do
    assert t.structure_created_mj + t.structure_heat_in_mj ==
             t.structure_stored_mj + t.structure_light_mj + t.anima_radiated_mj +
               t.structure_released_mj +
               t.structure_leak_heat_mj
  end

  @tag catalog: "priv/magic/7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8.json"
  test "冻结目录上未开户和余料不足均不安装，重放不二次扣能", c do
    id = publish(c, true)
    initial = observe(c.w)
    assert {:error, :energy} = place(c, id, @plate, 1)
    assert observe(c.w).material_balances == initial.material_balances
    assert observe(c.w).structures == %{}
    granted = charge(c)
    assert {:ok, birth} = place(c, id, @plate, 2)
    paid = balance(c.w)
    assert paid < granted
    assert {:ok, ^birth} = place(c, id, @plate, 2)
    assert balance(c.w) == paid
    assert {:error, :occupied} = place(c, id, @plate, 3)
    assert balance(c.w) == paid
    plain = publish(c, false)
    assert {:ok, _} = place(c, plain, @control, 4)
    assert {:ok, _} = place(c, plain, @neighbor, 5)
    assert {:error, :insufficient_material} = place(c, id, {14, 8, 20}, 6)
    assert balance(c.w) == paid
    assert Map.keys(observe(c.w).structures) == [{birth, 0}]
  end

  test "无脚下热沉也可安装，废热记账不写入空气", c do
    id = publish(c, true)
    granted = charge(c)
    assert {:ok, _} = World.apply_edit(c.w, {1, 0, 0}, 0)
    assert {:ok, _} = place(c, id, @plate, 1)
    thermal = observe(c.w).thermal
    assert thermal.cast_waste_j > 0

    assert_in_delta granted - balance(c.w),
                    thermal.structure_created_mj + thermal.cast_waste_j * 1000,
                    1.0e-6

    refute Map.has_key?(thermal.sources, {1, 0, 0})
  end

  test "角色和热术覆盖范围都须准入，拒绝不留材料或能量变化", c do
    id = publish(c, true)
    granted = charge(c)
    assert {:ok, _} = World.author_regions(c.w, [%{holder: :reserved, min: {2, 2}, max: {2, 2}}])
    initial = observe(c.w)
    assert {:error, :caster_required} = World.place_prefab(c.w, id, @plate, 0)
    # 宿主仍在 x=1，半径 0.25 m 的热端口进入 x=2 的保留区。
    assert {:error, :protected_region} = place(c, id, {15, 8, 20}, 1)
    assert observe(c.w) == initial
    assert balance(c.w) == granted
  end

  @tag stones: 4
  test "灼点给承载格供热，炉材经相邻面升温，冷启动续算，拆下后结清", c do
    granted = charge(c)
    id = publish(c, true)
    plain = publish(c, false)
    assert {:ok, control} = place(c, plain, @control, 1)
    assert {:ok, neighbor} = place(c, plain, @neighbor, 2)
    assert {:ok, exposed} = place(c, plain, @exposed, 3)
    assert {:ok, birth} = place(c, id, @plate, 4)
    key = {birth, 0}

    assert_receive {:canonical_delta,
                    %{
                      transaction_seq: ^birth,
                      transaction: %{structures: %{^key => %{live: 1, caster: @cid}}}
                    }},
                   5_000

    placed = observe(c.w)

    assert %{^key => %{caster: @cid, rest: {1.5625, 1.375, 2.5625}, temperature_k: temp}} =
             placed.structures

    assert_in_delta temp, 1500, 0.01
    assert placed.thermal.structure_stored_mj == placed.thermal.structure_created_mj
    paid = balance(c.w)

    assert granted - paid ==
             placed.thermal.structure_created_mj + round(placed.thermal.cast_waste_j * 1000)

    assert World.mechanism_snapshot(c.w) == []
    first = tick(c.w)
    closed!(first.thermal)
    assert first.thermal.structure_heat_in_mj < 0
    assert temperature(first, key, @plate) > temperature(first, {control, 0}, @control)
    stop_supervised!(World)
    WorldClock.cancel_all(c.clock)
    w = start_world(c.opts)
    restored = observe(w)
    assert restored.structures == first.structures
    assert restored.thermal.structure_stored_mj == first.thermal.structure_stored_mj
    assert balance(w) == paid
    heated = Enum.reduce(1..5, nil, fn _, _ -> tick(w) end)
    closed!(heated.thermal)
    assert heated.thermal.structure_heat_in_mj < first.thermal.structure_heat_in_mj
    host_k = temperature(heated, key, @plate)
    oven_k = temperature(heated, {neighbor, 0}, @neighbor)
    control_k = temperature(heated, {control, 0}, @control)
    exposed_k = temperature(heated, {exposed, 0}, @exposed)
    assert heated.thermal.commit_tick == 6
    assert host_k > oven_k and oven_k > exposed_k and exposed_k > control_k
    assert oven_k > 293.15

    IO.puts(
      "thermal_mount seq=#{birth} spent_mj=#{granted - paid} created_mj=#{placed.thermal.structure_created_mj} " <>
        "tick=#{heated.thermal.commit_tick} stored_mj=#{heated.thermal.structure_stored_mj} " <>
        "heat_in_mj=#{heated.thermal.structure_heat_in_mj} host_k=#{host_k} oven_k=#{oven_k} " <>
        "exposed_k=#{exposed_k} control_k=#{control_k}"
    )

    assert {:ok, removal} =
             World.prefab_intent(w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: key,
               client_intent_seq: 5
             })

    assert_receive {:canonical_delta,
                    %{
                      transaction_seq: ^removal,
                      transaction: %{structures: %{^key => %{live: 3, caster: @cid}}}
                    }},
                   5_000

    removed = observe(w)
    closed!(removed.thermal)
    assert removed.structures == %{}
    assert removed.thermal.structure_stored_mj == 0
    assert balance(w) == paid
    assert removed.material_balances[{@cid, 11}] == 4096
    assert {:ok, _} = place(%{c | w: w}, plain, @plate, 6)
    later = tick(w)
    assert later.thermal.structure_heat_in_mj == removed.thermal.structure_heat_in_mj
    assert later.structures == %{}
  end

  @tag stones: 512
  test "宏格同材质原地替换也终止旧术式，新挂点另付费", c do
    granted = charge(c)
    id = publish(c, true, :macro)
    assert {:ok, birth} = place(c, id, {8, 8, 16}, 1)
    key = {birth, 0}
    assert %{^key => %{rest: {1.5, 2.25, 2.5}}} = observe(c.w).structures
    paid = balance(c.w)
    assert tick(c.w).damage[{0, {8, 8, 16}, birth, key, 11}].temperature_kelvin > 293.15

    assert {:ok, replacement} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               instance_id: key,
               definition_id: id,
               client_intent_seq: 2
             })

    next = {replacement, 0}

    assert_receive {:canonical_delta,
                    %{
                      transaction_seq: ^replacement,
                      transaction: %{structures: %{^key => %{live: 3}, ^next => %{live: 1}}}
                    }},
                   5_000

    observed = observe(c.w)
    assert Map.keys(observed.structures) == [next]
    assert granted - paid == paid - balance(c.w)
    closed!(observed.thermal)
  end

  test "转向后的面贴合，有限热术耗尽时不重建，保留原宿主", c do
    charge(c)

    request = %{
      definition_id: publish(c, true),
      anchor: {12, 9, 20},
      orientation: 8,
      client_intent_seq: 1
    }

    assert {:ok, birth} = World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, request)
    key = {birth, 0}
    assert %{^key => %{rest: {1.875, 1.0625, 2.5625}}} = observe(c.w).structures
    paid = balance(c.w)

    ended =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        s = tick(c.w)
        if s.structures == %{}, do: {:halt, s}, else: {:cont, s}
      end)

    closed!(ended.thermal)
    assert ended.thermal.structure_stored_mj == 0
    assert ended.structures == %{}
    assert ended.damage[{2, key}].material == 11
    assert tick(c.w).structures == %{}
    assert balance(c.w) == paid

    IO.puts(
      "thermal_mount_end tick=#{ended.thermal.commit_tick} stored_mj=#{ended.thermal.structure_stored_mj}"
    )
  end

  defp probe(c) do
    assert {:ok, _} =
             World.material_supply(c.w, @cid, "probe", %{24 => 2_097_152, 43 => 2_097_152})

    {:ok, d} = VoxelRegion.Magic.Thermocouple.definition(Catalog.load(Catalog.published_path()))
    d
  end

  test "铜探针经相邻热源受热跨温区，冷恢复后继续测温，拆卸闭账", c do
    d = probe(c)
    assert {:ok, id} = World.publish_prefab(c.w, c.actor, Prefab.encode(d))
    charge(c)
    assert {:ok, _} = World.apply_edit(c.w, {1, 1, 2}, 24)
    assert {:ok, birth} = place(c, id, {16, 8, 20}, 1)
    key = {birth, 0}
    cold = tick(c.w, {key, 0xF22})

    assert %{glow_color: 0xF22, mount_face: 6, rest: {2.0625, 1.0625, 2.625}} =
             cold.structures[key]

    closed!(cold.thermal)
    stop_supervised!(World)
    WorldClock.cancel_all(c.clock)
    w = start_world(c.opts)
    assert observe(w).structures == cold.structures
    path = Path.join(c.opts[:root], "source.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: [1, 1, 2],
        power_w: 100_000_000,
        energy_j: 39_000_000,
        emissivity: 0.0,
        environment_w_per_m2_k: 0.1
      })
    )

    assert :ok = World.thermal_experiment(w, path)

    for color <- [0x2E4, 0xFA1, 0xF22] do
      next =
        Enum.reduce_while(1..12, nil, fn _i, _ ->
          s = tick(w)
          closed!(s.thermal)
          lamp = Map.fetch!(s.structures, key)
          temp = s.damage[{1, {16, 8, 20}, birth, key, 24}].temperature_kelvin
          IO.puts("indicator tick=#{s.thermal.commit_tick} host=#{temp} color=#{lamp.glow_color}")
          if lamp.glow_color == color, do: {:halt, {temp, s}}, else: {:cont, nil}
        end)

      assert {temp, s} = next

      assert (case color do
                0x2E4 -> temp >= 1358 and temp <= 1500
                0xFA1 -> temp > 1500
                0xF22 -> temp < 1358
              end)

      if color == 0x2E4 do
        File.write!(
          path,
          Jason.encode!(%{
            classification: "Test-only",
            source_macro: [1, 1, 2],
            power_w: 20_000_000,
            energy_j: 7_000_000
          })
        )

        assert :ok = World.thermal_experiment(w, path)
      end

      if color == 0xFA1 do
        assert {:ok, _} = World.apply_edit(w, {1, 1, 2}, 0)
        assert {:ok, _} = World.apply_edit(w, {1, 1, 2}, 24)
      end

      assert s.thermal.structure_heat_in_mj == 0
    end

    assert {:ok, _} =
             World.prefab_intent(w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: key,
               client_intent_seq: 2
             })

    removed = observe(w)
    assert removed.structures == %{}
    closed!(removed.thermal)
  end

  test "24 种旋转的 +Z 指示面与铜探针外侧面心一致", c do
    d = probe(c)
    assert {:ok, id} = World.publish_prefab(c.w, c.actor, Prefab.encode(d))
    charge(c)
    anchor = {13, 12, 20}
    faces = [6, 1, 5, 2, 5, 1, 6, 2, 6, 4, 5, 3, 6, 3, 5, 4, 3, 1, 4, 2, 4, 1, 3, 2]

    for {face, o} <- Enum.with_index(faces) do
      assert {:ok, birth} =
               World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
                 definition_id: id,
                 anchor: anchor,
                 orientation: o,
                 client_intent_seq: 2 * o + 1
               })

      key = {birth, 0}
      [{p, 24}, _] = Prefab.footprint(d, anchor, o)
      {x, y, z} = p
      center = {(x + 0.5) / 8, (y + 0.5) / 8, (z + 0.5) / 8}
      axis = div(face - 1, 2)

      expected =
        put_elem(
          center,
          axis,
          elem(center, axis) + if(rem(face, 2) == 0, do: 0.0625, else: -0.0625)
        )

      assert %{anchor_type: 1, mount_face: ^face, rest: ^expected} = observe(c.w).structures[key]

      assert {:ok, _} =
               World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
                 instance_id: key,
                 client_intent_seq: 2 * o + 2
               })
    end

    assert observe(c.w).structures == %{}
    closed!(observe(c.w).thermal)
  end

  test "同一微格四面独立扣费，挖掉宿主一次终止全部挂点", c do
    d = probe(c)
    [m] = d.mechanism.mounts
    mounts = for face <- [1, 3, 4, 6], do: %{m | id: "face#{face}", face: face}
    bytes = Prefab.encode(put_in(d.mechanism.mounts, mounts))
    assert {:ok, id} = World.publish_prefab(c.w, c.actor, bytes)
    before = charge(c)
    assert {:ok, birth} = place(c, id, @plate, 1)
    placed = observe(c.w)

    assert Enum.map(Enum.sort(placed.structures), fn {{^birth, n}, r} -> {n, r.mount_face} end) ==
             [{0, 1}, {1, 3}, {2, 4}, {3, 6}]

    assert before - balance(c.w) ==
             placed.thermal.structure_created_mj + round(placed.thermal.cast_waste_j * 1000)

    :ok = GenServer.call(c.actor.player, {:eye, {1.5625, 1.0625, 0.5625}})
    actor = Map.merge(c.actor, %{received_us: 500_000, clock_node: node()})

    assert {:ok, seq} =
             World.tool_intent(c.w, actor, %{
               micro: @plate,
               owner: {birth, 0},
               material: 24,
               incarnation: birth,
               granularity: 2,
               request_id: 2,
               client_intent_seq: 2,
               logical_scene_id: 1,
               action: 1,
               direction: {0.0, 0.0, 1.0},
               tool_id: 1
             })

    assert_receive {:canonical_delta,
                    %{transaction_seq: ^seq, transaction: %{structures: ended}}},
                   5000

    assert map_size(ended) == 4 and Enum.all?(ended, fn {_, record} -> record.live == 3 end)
    after_mine = observe(c.w)
    assert after_mine.structures == %{}
    assert after_mine.thermal.structure_stored_mj == 0
    closed!(after_mine.thermal)
  end

  test "宏格宿主读本格，不读正面空气", c do
    d = probe(c)
    [m] = d.mechanism.mounts
    cell = {:macro, {0, 0, 0}}
    part = %{id: m.part, role: :fixed, cells: [cell]}

    board = %{
      children: [],
      cells: [],
      macro_cells: [{{0, 0, 0}, 24}],
      mechanism: %{parts: [part], mounts: [%{m | cell: cell}]}
    }

    assert {:ok, id} = World.publish_prefab(c.w, c.actor, Prefab.encode(board))
    charge(c)
    assert {:ok, birth} = place(c, id, {8, 8, 16}, 1)
    key = {birth, 0}
    assert %{mount_face: 6, rest: {1.5, 1.5, 3.0}} = tick(c.w, {key, 0xF22}).structures[key]
    path = Path.join(c.opts[:root], "macro.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: [1, 1, 2],
        power_w: 80_000_000,
        energy_j: 39_000_000,
        emissivity: 0.0,
        environment_w_per_m2_k: 0.1
      })
    )

    :ok = World.thermal_experiment(c.w, path)
    hot = tick(c.w, {key, 0x2E4})
    assert hot.damage[{0, {8, 8, 16}, birth, key, 24}].temperature_kelvin > 1358
    closed!(hot.thermal)
  end

  test "第三挂点超出单人六结构配额时整笔放置回滚", c do
    d = probe(c)
    [m] = d.mechanism.mounts

    board = fn faces ->
      mounts = for face <- faces, do: %{m | id: "face#{face}", face: face}

      {:ok, id} =
        World.publish_prefab(c.w, c.actor, Prefab.encode(put_in(d.mechanism.mounts, mounts)))

      id
    end

    charge(c)
    four = board.([1, 3, 4, 6])
    three = board.([1, 3, 6])
    two = board.([1, 6])
    assert {:ok, _} = place(c, four, @plate, 1)
    before = observe(c.w)
    assert map_size(before.structures) == 4
    balance = balance(c.w)
    assert {:error, :structure_quota} = place(c, three, @control, 2)
    assert observe(c.w) == before
    assert balance(c.w) == balance
    assert {:ok, _} = place(c, two, @control, 3)
    assert map_size(observe(c.w).structures) == 6
  end
end
