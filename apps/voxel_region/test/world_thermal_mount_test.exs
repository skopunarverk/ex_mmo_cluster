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
      source: Source,
      log: Log,
      clock: {WorldClock, clock},
      property_catalog_path: props,
      thermal_environment_path: "test/fixtures/combustion/environment-radiation.json",
      magic_catalog_path: context[:catalog] || Catalog.published_path(),
      production_materials: [11]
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

  defp tick(w) do
    previous = World.seq(w)
    send(w, :thermal_commit)
    assert_receive {:canonical_delta, %{transaction_seq: seq}} when seq > previous, 5_000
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
             t.structure_stored_mj + t.anima_radiated_mj + t.structure_released_mj +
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
end
