defmodule VoxelRegion.MovableAttributesTest do
  @moduledoc "只测试：真实工具与世界落格，官方石质精细砖在独占测试目录采用木材热参数。"
  use ExUnit.Case, async: false
  alias VoxelRegion.{Prefab, World, TestSupport}
  alias TestSupport.{Actor, WorldClock}

  setup ctx do
    root =
      Path.join(
        System.tmp_dir!(),
        "doorheat_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    path = Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
    data = File.read!(Path.join(path, "properties.json")) |> Jason.decode!()
    wood = Enum.find(data["materials"], &(&1["material_id"] == 19))
    props = Path.join(root, "properties.json")

    data =
      Map.update!(data, "materials", fn rows ->
        Enum.map(rows, fn row ->
          if row["material_id"] == 11, do: Map.put(wood, "material_id", 11), else: row
        end)
      end)

    data =
      Map.update!(data, "tools", fn tools ->
        Enum.map(tools, fn t -> if t["tool_id"] == 1, do: Map.put(t, "power", 2.06), else: t end)
      end)

    File.write!(props, Jason.encode!(data))
    clock = start_supervised!({WorldClock, 0})

    opts = [
      world_profile: TestSupport.isolated_profile(),
      source: TestSupport.Source,
      log: TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      clock: {WorldClock, clock},
      property_catalog_path: props,
      thermal_environment_path: "test/fixtures/combustion/environment-radiation.json",
      prefab_catalog_path: Path.join(path, "prefabs"),
      production_materials: [11, 15, 19]
    ]

    w = start_supervised!({World, opts})

    x = if ctx[:density], do: 120, else: 16

    a = %{
      cid: 1001,
      gate: self(),
      identity: :door,
      position: {x / 8, 1.5, 1.0},
      eye: {x / 8 + 0.0625, 1.0625, 0.0625},
      refresh: &Actor.tool_context/2,
      tick_us: 16667
    }

    actor = Map.put(a, :player, start_supervised!({Actor, a}))

    leaf =
      if ctx[:fine] do
        Prefab.Fine.solid_id()
      else
        {:ok, id} =
          World.publish_prefab(
            w,
            actor,
            Prefab.encode(%{
              cells:
                for(x <- 0..7, y <- if(ctx[:whole], do: [0], else: 0..7), do: {{x, y, 0}, 11}),
              children: []
            }),
            "leaf"
          )

        id
      end

    j = %{
      kind: :linear,
      child_slot: 1,
      trigger_mode: :manual,
      label: "",
      group_id: 1,
      duration_ms: 250,
      delta_micro: {8, 0, 0}
    }

    j =
      if ctx[:rotate] do
        Map.delete(j, :delta_micro)
        |> Map.merge(%{kind: :revolute, axis_step: 3, pivot_micro: {0, 0, 0}})
      else
        j
      end

    bytes =
      Prefab.encode(%{
        cells: [{{-1, 0, -1}, 11}],
        children: [%{definition_id: leaf, slot: 1, anchor: {0, 0, 0}, orientation: 0}],
        movable_joints: [j]
      })

    {:ok, id} = World.publish_prefab(w, actor, bytes, "door")
    {:ok, _} = World.material_supply(w, 1001, "door", %{11 => 2_097_152, 15 => 2_097_152})

    {:ok, b} =
      World.prefab_intent(w, actor, :voxel_prefab_place_v1, %{
        definition_id: id,
        anchor: {x, 8, 16},
        orientation: 0,
        client_intent_seq: 1
      })

    %{w: w, clock: clock, a: actor, b: b}
  end

  defp tool(c, x, tool, i, granularity \\ 1) do
    a = Map.merge(c.a, %{received_us: i * 2_000_000, clock_node: node()})
    GenServer.call(a.player, {:eye, {(x + 0.5) / 8, 1.0625, 0.0625}})

    World.tool_intent(c.w, a, %{
      request_id: i,
      client_intent_seq: i,
      action: 1,
      tool_id: tool,
      direction: {0.0, 0.0, 1.0},
      micro: {x, 8, 16},
      granularity: granularity,
      incarnation: c.b,
      owner: {c.b, 1},
      material: 11
    })
  end

  defp act(c, i, action, param),
    do:
      World.movable_part_intent(c.w, c.a, %{
        parent_id: {c.b, 0},
        child_slot: 1,
        action: action,
        param: param,
        request_id: i,
        client_intent_seq: i
      })

  defp row(c, x) do
    s = :sys.get_state(c.w)
    Map.get(s.damage, {1, {x, 8, 16}, c.b, {c.b, 1}, 11})
  end

  for fine <- [false, true], rotate <- [false, true] do
    @tag fine: fine, rotate: rotate
    test "残损与火焰随叶往返 fine=#{fine} rotate=#{rotate}", c do
      assert {:ok, _} = act(c, 2, 3, 3)

      Enum.reduce_while(3..22, nil, fn i, _ ->
        assert {:ok, _} = tool(c, 16, 1, i)
        if row(c, 16), do: {:cont, nil}, else: {:halt, nil}
      end)

      assert {:ok, _} = tool(c, 23, 1, 23)
      assert {:ok, _} = tool(c, 23, 9, 24)
      before = row(c, 23)
      assert before.burning and before.hp < before.max_hp

      World.update_movable_window(c.w, self(), :door, {{0, 0, 0}, {1, 1, 1}}, c.a)
      open = if unquote(rotate), do: {{15, 8, 23}, {15, 8, 16}}, else: {{31, 8, 16}, {24, 8, 16}}

      for {i, {point, hole}} <- [{25, open}, {26, {{23, 8, 16}, {16, 8, 16}}}] do
        assert {:ok, seq} = act(c, i, 0, 0)

        assert_receive {:mmo_reliable, :door, 2,
                        %{transitions: [%{phase: 1, start_seq: ^seq, mask: mask}]}}

        if unquote(fine) do
          assert Bitwise.band(:binary.first(mask), 1) == 0
          assert byte_size(mask) == 64
        else
          assert mask == [0]
        end

        refute Enum.any?(:sys.get_state(c.w).damage, fn {_, r} -> r.owner == {c.b, 1} end)
        WorldClock.advance(c.clock, 250)
        World.seq(c.w)
        r = Map.fetch!(:sys.get_state(c.w).damage, {1, point, c.b, {c.b, 1}, 11})

        for key <- [:hp, :temperature_kelvin, :burning, :remaining_fuel_j, :incarnation],
            do: assert(Map.fetch!(r, key) == Map.fetch!(before, key))

        s = :sys.get_state(c.w)
        assert {nil, _} = World.Canonical.target_at(hole, s)
        if unquote(fine), do: assert(MmoContracts.Voxel.Fine.damaged?(s.instances[{c.b, 1}]))
      end
    end
  end

  @tag whole: true
  test "整件损伤行迁移与彻底击毁后的关节清理", c do
    assert {:ok, _} = tool(c, 16, 1, 2, 2)
    key = {2, {c.b, 1}}
    row = :sys.get_state(c.w).damage[key]
    assert {:ok, _} = act(c, 3, 0, 0)
    refute :sys.get_state(c.w).damage[key]
    WorldClock.advance(c.clock, 250)
    World.seq(c.w)
    assert :sys.get_state(c.w).damage[key].hp == row.hp

    Enum.reduce_while(4..23, nil, fn i, _ ->
      assert {:ok, _} = tool(c, 24, 1, i, 2)
      if :sys.get_state(c.w).damage[key], do: {:cont, nil}, else: {:halt, nil}
    end)

    assert {:error, :leaf_destroyed} = act(c, 24, 0, 0)
    assert {:ok, [{1, 1, 1}]} = World.instance_cells(c.w, {c.b, 0})
  end

  defmodule FailedSource do
    def read(_, _, _), do: {:error, :test_read_failed}
  end

  @tag fine: true
  test "Fine 目标读取失败不得判作碰撞", c do
    s = :sys.get_state(c.w)
    id = {c.b, 1}
    pose = %{anchor: {8000, 8, 16}, orientation: 0}
    geo = World.MovableGeometry.project(World.MovableGeometry.shape(s, id), pose)

    assert {:error, :test_read_failed} =
             World.MovableGeometry.insert(%{s | source: FailedSource}, id, geo)
  end

  test "在途冻结不记移除，真正拆除只记一次储能", c do
    # 在状态副本上验证移除账，绝不回填在线 World。
    s = :sys.get_state(c.w)
    {target, s} = World.Canonical.target_at({16, 8, 16}, s)
    row = World.Canonical.property_state(s, target) |> Map.put(:stored_j, 123.0)
    key = VoxelRegion.Damage.key(row)
    s = put_in(s.damage[key], row)

    geo =
      World.MovableGeometry.project(
        World.MovableGeometry.shape(s, target.owner),
        Map.take(s.instances[target.owner], [:anchor, :orientation])
      )

    next = World.MovableGeometry.extract(s, target.owner, geo)
    {frozen, _} = World.Tools.damage_geometry(s, next, geo.cells, [], MapSet.new([key]))

    assert Map.get(frozen.thermal, :circuit_removed_j, 0) ==
             Map.get(s.thermal, :circuit_removed_j, 0)

    cost = World.Tools.removal_cost(s, [row], MapSet.new())
    actual = World.Tools.account_removal(frozen.thermal, cost)
    assert actual.circuit_removed_j == Map.get(s.thermal, :circuit_removed_j, 0) + 123.0
  end

  @tag fine: true, density: true, timeout: 120_000
  test "Fine 目标块在途中从 255 增至 256 件，弹回且不暂停 World", c do
    positions = for x <- 0..15, y <- 0..15, do: {128 + 4 * x, 4 * y, 0}
    {first, [last]} = Enum.split(positions, 255)
    for pos <- first, do: assert({:ok, _} = World.place_prefab(c.w, Prefab.Fine.id(), pos, 0))
    assert {255, _, _} = :sys.get_state(c.w).pages.fine.chunk_usage[{1, 0, 0}]
    assert {:ok, _} = act(c, 2, 0, 0)
    {:ok, n} = World.place_prefab(c.w, Prefab.Fine.id(), last, 0)
    assert {256, _, _} = :sys.get_state(c.w).pages.fine.chunk_usage[{1, 0, 0}]
    WorldClock.advance(c.clock, 250)
    assert World.seq(c.w) == n + 1
    assert World.stats(c.w).simulation_io.status == :idle
    assert :sys.get_state(c.w).movable_parts[{{c.b, 0}, 1}].transit.reverse
    WorldClock.advance(c.clock, 250)
    assert World.instance_cells(c.w, {c.b, 1}) == {:ok, [{15, 1, 2}]}
    assert World.stats(c.w).simulation_io.status == :idle
    assert {:error, :density_exceeded} = act(c, 3, 0, 0)
  end
end
