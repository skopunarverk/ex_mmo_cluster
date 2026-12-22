defmodule VoxelRegion.TransportWorldTest do
  @moduledoc """
  只测试。空地形替身、独占文件世界、手动时钟。作者编辑布置有限样本，实验热源经真实热提交加热和点燃。
  对照目录取自 fbd4f301，另给铜矿和沙各声明一组转化参数。正式目录场景用发布原件和工具点火。
  观察材料、温度和燃料账，不涉及客户端或联机。
  """
  use ExUnit.Case, async: false
  @moduletag :transform

  alias VoxelRegion.{Damage, Prefab, TestSupport, World}
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @box {{0, 0, 0}, {9, 6, 8}}
  @fixtures "test/fixtures/combustion/"
  @catalog "fbd4f30106f1cecbd5ea73cb361b7e19058a531420fbaf86998ad89f43f6ba70.json"
  @sand 5
  @sandstone 9
  @stone 11
  @marble 14
  @coal 15
  @ore 16
  @wood 19
  @copper 24
  @ceramic 45
  @target {2, 2, 2}
  @gap {3, 2, 2}
  @source {4, 2, 2}
  @fuel %{@coal => 800.0e6, @wood => 12.0e6}

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "transport_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({WorldClock, 0})

    {catalog, environment} =
      if context[:published] do
        [path] =
          Path.wildcard(
            "../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json"
          )

        {path, "environment-radiation.json"}
      else
        {test_catalog(root, context[:ratio] || 0.25), "environment.json"}
      end

    data = Jason.decode!(File.read!(catalog))

    opts = [
      source: Source,
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      log: Log,
      root: root,
      observer: self(),
      name: nil,
      clock: {WorldClock, clock},
      liquid_bounds: context[:liquid_bounds],
      property_catalog_path: catalog,
      thermal_environment_path: @fixtures <> environment,
      production_materials:
        if(context[:published],
          do: [@marble, @ceramic, @stone, @coal],
          else: [@stone, @coal, @ore, @copper, @wood, @sand, @sandstone]
        )
    ]

    w = start_supervised!({World, opts})
    :ok = TestSupport.activate_simulation(w, @box)
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, TestSupport.tiles(@box), self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000

    %{
      root: root,
      w: w,
      zones: context[:zones] || [],
      units: data["attachments"]["material_units_per_micro"] * 512
    }
  end

  defp test_catalog(root, ratio) do
    data = Jason.decode!(File.read!(@fixtures <> @catalog))
    catalog = Path.join(root, "properties.json")

    materials =
      Enum.map(data["materials"], fn
        %{"material_id" => @ore} = m -> reaction(m, @copper, @coal, ratio)
        %{"material_id" => @sand} = m -> reaction(m, @sandstone, @wood, 0.75)
        m -> m
      end)

    File.write!(catalog, Jason.encode!(%{data | "materials" => materials}))
    catalog
  end

  defp reaction(m, product, source, ratio) do
    Map.merge(m, %{
      "transform_material_id" => product,
      "transform_kelvin" => 400.0,
      "transform_heat_per_macro_j" => 1.0e5,
      "transform_reductant_material_id" => source,
      "transform_reductant_units_per_unit" => ratio
    })
  end

  # 一格孔道上下各一块石，前后两个敞口，代价 1。朝 +Z 采挖只会遇到孔内的堵块。
  defp channel(c, target, source, extra \\ []) do
    assert {:ok, _} =
             World.apply_edits(c.w, [
               {@target, target},
               {@source, source},
               {{3, 1, 2}, @stone},
               {{3, 3, 2}, @stone} | extra
             ])
  end

  # 一个 0.5 秒热步内放完有限能量。4 MJ 可把两种受料从室温升到 400 K 以上。
  defp heat(c, cell, joules) do
    path = Path.join(c.root, "heat.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: Tuple.to_list(cell),
        power_w: 2.0 * joules,
        energy_j: joules,
        climate_zones: c.zones
      })
    )

    :ok = World.thermal_experiment(c.w, path)
  end

  defp tick(w) do
    before = World.seq(w)
    send(w, :thermal_commit)
    assert_receive {:canonical_delta, %{transaction_seq: seq}} when seq > before, 5_000
    TestSupport.observe(w, [], TestSupport.tiles(@box))
  end

  defp row(s, cell), do: Enum.find(Map.values(s.damage), &(Damage.macro(&1) == cell))

  defp ignite(c, source) do
    heat(c, @source, if(source == @coal, do: 7.0e6, else: 2.0e6))
    s = tick(c.w)
    assert %{material: ^source, burning: true} = row(s, @source)
    s
  end

  defp assert_target(c, s, material) do
    assert row(s, @target).material == material
    assert [%{material: ^material}] = World.material_snapshot(c.w, [], [@target]).probe_occupancy
  end

  # 独占世界没有弃置燃料。反应消耗（含损失）不能再计入燃烧热，也不能只记账而未实际扣料。
  defp assert_fuel(c, s, initial, draw) do
    t = s.thermal
    left = for {_, %{remaining_fuel_j: fuel}} <- s.damage, reduce: 0.0, do: (sum -> sum + fuel)
    assert_in_delta t.fuel_initialized_j, initial, 1.0e-3
    assert_in_delta Map.get(t, :transform_reductant_fuel_j, 0.0), draw, 1.0e-3
    assert_in_delta left + Map.get(t, :combustion_j, 0.0) + draw, initial, 1.0e-3
    assert Map.get(t, :transform_units, 0) == if(draw > 0, do: c.units, else: 0)
  end

  defp tool_actor(eye) do
    actor = %{
      cid: 1001,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: eye,
      tick_us: 16_667
    }

    Map.put(actor, :player, start_supervised!({Actor, actor}, id: make_ref()))
  end

  # 通过正式准星射线观测。请求中的占位身份不能替代服务端眼点的实际命中。
  defp inspect_target(c, eye \\ {2.5, 2.5, 0.5}, preview \\ true) do
    actor = tool_actor(eye)

    query = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    query = if preview, do: Map.put(query, :reaction_preview, true), else: query
    seq = World.seq(c.w)
    assert {:ok, target} = World.tool_intent(c.w, actor, query)
    assert World.seq(c.w) == seq
    target
  end

  test "准星试算冷料，点燃前后沿同一路线，重复查询不扣料且原查询保持原样", c do
    channel(c, @ore, @coal)
    refute Map.has_key?(inspect_target(c, {2.5, 2.5, 0.5}, false), :reaction_preview)
    refute Map.has_key?(inspect_target(c, {4.5, 2.5, 0.5}), :reaction_preview)

    assert %{status: 3, temperature_kelvin: 293.15, extra_bp: 0, steps: [1, 1]} =
             inspect_target(c).reaction_preview

    before = ignite(c, @coal)

    for _ <- 1..2 do
      assert %{status: 2, temperature_kelvin: 293.15, extra_bp: 500, steps: [1, 1]} =
               inspect_target(c).reaction_preview
    end

    after_queries = TestSupport.observe(c.w, [], TestSupport.tiles(@box))
    assert after_queries.damage == before.damage
    assert after_queries.thermal == before.thermal
  end

  test "隔一空格，煤点燃后才为达温铜矿供料并承担 5% 损耗", c do
    channel(c, @ore, @coal)
    heat(c, @target, 4.0e6)
    hot = tick(c.w)
    assert row(hot, @target).temperature_kelvin >= 400
    assert_target(c, hot, @ore)
    assert Map.get(hot.thermal, :fuel_initialized_j, 0.0) == 0.0

    converted = ignite(c, @coal)
    assert_target(c, converted, @copper)
    assert_fuel(c, converted, @fuel[@coal], 210.0e6)

    # 同一笔转化事务交付产物和扣量。燃烧仅发生在前一笔热提交中。
    [burn, reaction] = World.entries_after(c.w, converted.seq - 2)
    before = Enum.find(burn.property_states, &(&1.material == @coal))
    after_draw = Enum.find(reaction.property_states, &(&1.material == @coal))
    assert before.burning
    assert_in_delta before.remaining_fuel_j - after_draw.remaining_fuel_j, 210.0e6, 1.0e-3

    assert Enum.any?(
             reaction.property_states,
             &(&1.material == @copper and Damage.macro(&1) == @target)
           )
  end

  test "同孔道换沙和木，按另一配比消耗 12 MJ × 0.75 × 1.05", c do
    channel(c, @sand, @wood)
    heat(c, @target, 4.0e6)
    converted = ignite(c, @wood)
    assert_target(c, converted, @sandstone)
    assert_fuel(c, converted, @fuel[@wood], 9.45e6)
  end

  for {target, source} <- [{@ore, @wood}, {@sand, @coal}] do
    test "同孔道受料 #{target} 错配燃料 #{source}，达温也不扣料", c do
      channel(c, unquote(target), unquote(source))
      heat(c, @target, 4.0e6)
      s = ignite(c, unquote(source))
      assert row(s, @target).temperature_kelvin >= 400
      assert_target(c, s, unquote(target))
      assert_fuel(c, s, @fuel[unquote(source)], 0.0)
    end
  end

  test "达温后堵孔不扣料，正常挖开后下一热步重试成功", c do
    channel(c, @ore, @coal, [{@gap, @stone}])
    heat(c, @target, 4.0e6)
    blocked = ignite(c, @coal)
    assert row(blocked, @target).temperature_kelvin >= 400
    assert_target(c, blocked, @ore)
    assert_fuel(c, blocked, @fuel[@coal], 0.0)
    assert %{status: 6, steps: [], extra_bp: 0} = inspect_target(c).reaction_preview

    :ok = TestSupport.mine_authored(c.w, 1001, @gap)
    assert [%{material: 0}] = World.material_snapshot(c.w, [], [@gap]).probe_occupancy
    assert %{status: 2, steps: [1, 1], extra_bp: 500} = inspect_target(c).reaction_preview
    opened = tick(c.w)
    assert_target(c, opened, @copper)
    assert_fuel(c, opened, @fuel[@coal], 210.0e6)
  end

  test "撤去孔道两壁，同样一格距离有四个敞口，损耗升至 15%", c do
    assert {:ok, _} = World.apply_edits(c.w, [{@target, @ore}, {@source, @coal}])
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert_target(c, s, @copper)
    assert_fuel(c, s, @fuel[@coal], 230.0e6)
  end

  test "两端直线被堵，三格弯道仍可供料，按实际走过的三格扣量", c do
    cover = for x <- 2..4, y <- [1, 3], do: {{x, y, 3}, @stone}
    walls = for point <- [@gap, {1, 2, 3}, {5, 2, 3}, {3, 2, 4}], do: {point, @stone}
    channel(c, @ore, @coal, cover ++ walls)
    assert %{status: 3, steps: [5, 1, 1, 6], extra_bp: 0} = inspect_target(c).reaction_preview
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert_target(c, s, @copper)
    assert_fuel(c, s, @fuel[@coal], 230.0e6)
  end

  @tag ratio: 1.0
  test "合供预览只画第一路，额外消耗按两路实际分摊", c do
    other = {2, 2, 4}
    channel(c, @ore, @coal, [{other, @coal}])
    ignite(c, @coal)
    heat(c, other, 7.0e6)
    before = tick(c.w)
    cheap = row(before, @source).remaining_fuel_j
    expected = cheap + (@fuel[@coal] - cheap / 1.05) * 1.15
    assert %{status: 2, steps: [1, 1], extra_bp: bp} = inspect_target(c).reaction_preview
    assert bp == round(10_000 * (expected / @fuel[@coal] - 1))
    assert bp > 500 and bp < 1500
  end

  @tag ratio: 1.0
  test "一路不足整笔等待，两路齐备先取低损耗来源，另一处只补差额", c do
    other = {2, 2, 4}
    channel(c, @ore, @coal, [{other, @coal}])
    heat(c, @target, 4.0e6)
    first = ignite(c, @coal)
    assert_target(c, first, @ore)
    assert_fuel(c, first, @fuel[@coal], 0.0)
    assert %{status: 5, steps: [1, 1], extra_bp: 0} = inspect_target(c).reaction_preview

    heat(c, other, 7.0e6)
    s = tick(c.w)
    assert_target(c, s, @copper)
    [burn, reaction] = World.entries_after(c.w, s.seq - 2)

    fuel = fn txn, cell ->
      Enum.find(txn.property_states, &(Damage.macro(&1) == cell)).remaining_fuel_j
    end

    cheap = fuel.(burn, @source)
    extra = fuel.(burn, other) - fuel.(reaction, other)
    assert fuel.(reaction, @source) == 0
    refute row(s, @source).burning
    assert_in_delta cheap / 1.05 + extra / 1.15, @fuel[@coal], 1.0e-3
    assert_fuel(c, s, 2 * @fuel[@coal], cheap + extra)
  end

  defp place_micro(c, point, material) do
    dir = Path.join(c.root, "prefabs")
    File.mkdir_p!(dir)
    bytes = Prefab.encode(%{cells: [{{0, 0, 0}, material}], children: []})
    id = :crypto.hash(:sha256, bytes)
    File.write!(Path.join(dir, Base.encode16(id) <> ".vxpd"), bytes)
    :ok = World.publish_prefabs(c.w, dir)
    assert {:ok, birth} = World.place_prefab(c.w, id, point, 0)
    birth
  end

  test "孔内角落有一枚微格石，余下空间不能作为宏格通路", c do
    channel(c, @ore, @coal)
    place_micro(c, {31, 23, 23}, @stone)

    assert [%{micro_cells: [%{material: @stone}]}] =
             World.material_snapshot(c.w, [], [@gap], :micro).probe_occupancy

    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert row(s, @target).temperature_kelvin >= 400
    assert_target(c, s, @ore)
    assert_fuel(c, s, @fuel[@coal], 0.0)
  end

  test "贴面一枚微格余量不足，原料和远端都不被扣量", c do
    channel(c, @ore, @coal)
    place_micro(c, {15, 16, 16}, @coal)
    assert %{status: 9, steps: [], extra_bp: 0} = inspect_target(c).reaction_preview
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert row(s, @target).temperature_kelvin >= 400
    assert_target(c, s, @ore)
    assert_fuel(c, s, @fuel[@coal], 0.0)
  end

  test "预制件微格隔一微格取料，保留原归属，只按微格体积收取", c do
    base = {3, 1, 2}
    assert {:ok, _} = World.apply_edits(c.w, [{base, @stone}, {@source, @coal}])
    point = {30, 16, 20}
    birth = place_micro(c, point, @ore)
    heat(c, base, 12.0e6)

    # 底座经接触面传热。孔道下方是底座，三个敞口，代价 2。
    hot =
      Enum.reduce_while(1..80, nil, fn _, _ ->
        s = tick(c.w)
        node = s.damage[{1, point, birth, {birth, 0}, @ore}]
        if node && node.temperature_kelvin >= 405, do: {:halt, node}, else: {:cont, nil}
      end)

    assert hot

    # 命中微格温度取独立热行，末步只进相邻供料面，不能跳到宏格原点。
    assert %{micro: ^point, granularity: 2, reaction_preview: preview} =
             inspect_target(c, {30.5 / 8, 16.5 / 8, 0.5})

    assert %{status: 3, steps: [1, 1]} = preview
    assert preview.temperature_kelvin == hot.temperature_kelvin
    s = ignite(c, @coal)
    assert s.damage[{1, point, birth, {birth, 0}, @copper}]
    assert_fuel(%{c | units: div(c.units, 512)}, s, @fuel[@coal], 220.0e6 / 512)
  end

  @tag :published
  test "无供料需求的已发布材料只显示受热状态", c do
    assert {:ok, _} = World.apply_edits(c.w, [{@target, @sand}])

    assert %{status: 0, temperature_kelvin: 293.15, extra_bp: 0, steps: []} =
             inspect_target(c).reaction_preview
  end

  @tag :published
  @tag liquid_bounds: @box
  test "只倾倒四分之一格受料，返回截面不足且不给出路线", c do
    cell = {2, 0, 2}
    assert {:ok, _} = World.material_supply(c.w, 1001, "pour", %{@marble => c.units})
    actor = Map.merge(tool_actor({2.5, 4.5, 2.5}), %{received_us: 1_000_000, clock_node: node()})

    assert {:ok, _} =
             TestSupport.confirmed_production_intent(c.w, actor, %{
               request_id: 1,
               client_intent_seq: 1,
               logical_scene_id: 1,
               action: 3,
               tool_id: 12,
               material: @marble,
               coord: cell
             })

    s = TestSupport.observe(c.w, [], TestSupport.tiles(@box))
    assert s.liquid_units[cell] == div(c.units, 4)

    assert %{status: 8, steps: [], extra_bp: 0} =
             inspect_target(c, {2.5, 0.125, 0.5}).reaction_preview
  end

  @tag :published
  test "正式目录大理石隔一格制温敏陶瓷，点火走玩家工具，热源只给大理石", c do
    channel(c, @marble, @coal)
    assert {:ok, _} = World.material_supply(c.w, 1001, "ignition", %{@coal => c.units})

    actor = tool_actor({4.5, 4.5, 2.5})

    for seq <- 1..2 do
      query = %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: 0,
        tool_id: 9,
        direction: {0.0, -1.0, 0.0},
        micro: {0, 0, 0},
        granularity: 0,
        incarnation: 0,
        owner: {0, 0},
        material: 0
      }

      assert {:ok, %{material: @coal} = target} = World.tool_intent(c.w, actor, query)

      command =
        Map.merge(
          %{query | action: 1},
          Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
        )

      session = Map.merge(actor, %{received_us: seq * 1_000_000, clock_node: node()})
      assert {:ok, _} = World.tool_intent(c.w, session, command)
    end

    before = tick(c.w)
    assert row(before, @source).burning
    assert Map.get(before.thermal, :transform_units, 0) == 0
    assert %{status: 2, steps: [1, 1], extra_bp: 500} = inspect_target(c).reaction_preview
    heat(c, @target, 27.0e6)
    done = tick(c.w)
    assert_target(c, done, @ceramic)
    assert_fuel(c, done, @fuel[@coal], 210.0e6)

    IO.puts(
      "transport_world catalog=d895178a input=#{@marble} product=#{row(done, @target).material} supply=#{@coal} tool=9 paid_j=#{done.thermal.transform_reductant_fuel_j} seq=#{done.seq}"
    )
  end

  test "供料已燃但受料未达温，不转化也不预扣", c do
    channel(c, @ore, @coal)
    heat(c, @target, 1.0e6)
    s = ignite(c, @coal)
    assert row(s, @target).temperature_kelvin < 400
    assert_target(c, s, @ore)
    assert_fuel(c, s, @fuel[@coal], 0.0)
  end

  @tag zones: [%{min: [3, -8], max: [3, 8], ambient_kelvin: 293.15}]
  test "两端在同区，孔道单独分区且环境温度相同，仍隔断输运", c do
    channel(c, @ore, @coal)
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert row(s, @target).temperature_kelvin >= 400
    assert_target(c, s, @ore)
    assert_fuel(c, s, @fuel[@coal], 0.0)
    assert %{status: 7, steps: [], extra_bp: 0} = inspect_target(c).reaction_preview
  end

  test "贴面的冷煤优先于远端燃煤，不收通路损耗", c do
    contact = {1, 2, 2}
    channel(c, @ore, @coal, [{contact, @coal}])
    assert %{status: 1, steps: [], extra_bp: 0} = inspect_target(c).reaction_preview
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert_target(c, s, @copper)
    assert_in_delta row(s, contact).remaining_fuel_j, 600.0e6, 1.0e-3
    assert_fuel(c, s, 2 * @fuel[@coal], 200.0e6)
  end

  test "燃煤面接触尚冷的匹配矿石时，另一端的热矿不能借用", c do
    channel(c, @ore, @coal, [{{5, 2, 2}, @ore}])
    heat(c, @target, 4.0e6)
    s = ignite(c, @coal)
    assert row(s, @target).temperature_kelvin >= 400
    assert_target(c, s, @ore)
    assert_fuel(c, s, @fuel[@coal], 0.0)
    assert %{status: 4, steps: [1, 1], extra_bp: 0} = inspect_target(c).reaction_preview
  end

  test "两格热沙共享一格木，余量只够按键序转化第一格，后续提交也不部分扣料", c do
    other = {6, 2, 2}
    channel(c, @sand, @wood, [{other, @sand}, {{5, 1, 2}, @stone}, {{5, 3, 2}, @stone}])
    heat(c, @target, 4.0e6)
    heat(c, other, 4.0e6)

    assert_one = fn s ->
      assert_target(c, s, @sandstone)
      assert row(s, other).material == @sand
      assert row(s, other).temperature_kelvin >= 400
      assert_fuel(c, s, @fuel[@wood], 9.45e6)
    end

    assert_one.(ignite(c, @wood))
    assert_one.(tick(c.w))
  end
end
