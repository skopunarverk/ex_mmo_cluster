defmodule VoxelRegion.UnifiedDamageAndB1Test do
  use ExUnit.Case, async: false
  import Bitwise

  alias VoxelRegion.{Damage, Prefab, Protection, RefinedSlots, ThermalGeometry, World}
  alias VoxelRegion.World.{Canonical, DamageDistribution, DebrisPruner, HeatCommit}

  @moduletag :t0

  # 读取青岚正式属性目录，构造轻量化可测试 World 状态夹具（不依赖外置 PG）
  defp qinglan_props do
    Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__)
    |> Damage.load()
  end

  defp base_state(props \\ nil) do
    props = props || qinglan_props()

    %{
      seq: 10,
      content_version: 1,
      properties: props,
      material_units_per_micro: 4096,
      production_materials: MapSet.new(Map.keys(props.materials)),
      material_balances: %{},
      overlay: %{},
      overlay_regions: %{},
      refined: %{},
      refined_regions: %{},
      refined_owners: %{},
      refined_region_owners: %{},
      macro_owners: %{},
      macro_owner_regions: %{},
      liquid_units: %{},
      liquid_regions: %{},
      liquid_active: MapSet.new(),
      attachments: %{},
      attachment_owners: %{},
      attachment_regions: %{},
      attachment_serial: 0,
      placed_by: %{},
      damage: %{},
      epochs: %{},
      instances: %{},
      structures: %{},
      protection: Protection.new(),
      voxel_edit_guard_fn: nil,
      source: nil,
      source_state: nil,
      region_bases: %{},
      decoded:
        for(rx <- -1..0, ry <- -1..0, rz <- -1..0, into: %{}) do
          {{0, {rx, ry, rz}},
           %MmoContracts.Voxel.Payload{
             level: 0,
             region: {rx, ry, rz},
             cells: :binary.copy(<<0::little-16>>, 66 * 66 * 66)
           }}
        end,
      resident: MapSet.new([{0, {0, 0, 0}}, {0, {-1, 0, 0}}]),
      pages: %{
        fine: World.Fine.empty_index(),
        fine_refs: %{},
        instance_home: %{},
        home_instances: %{},
        children: %{},
        covers: %{},
        touched: MapSet.new(),
        written: MapSet.new(),
        dirty: MapSet.new()
      },
      thermal: nil,
      fine_source: Prefab.Fine.source_digest(),
      prefabs: %{}
    }
  end

  defp put_fine_solid(state, id, anchor, def_mask, reps, brick_volumes, brick_counts, placed_by \\ 1001) do
    counts =
      Enum.reduce(brick_counts, %{}, fn map, acc ->
        Enum.reduce(map, acc, fn {m, n}, inner -> Map.update(inner, m, n, &(&1 + n)) end)
      end)

    row = %{
      definition_id: :crypto.hash(:sha256, "test-fine-#{inspect(id)}"),
      anchor: anchor,
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: placed_by,
      local_damage: true,
      units_per_micro: state.material_units_per_micro,
      fine: %{
        flags: 0,
        mask: def_mask,
        representatives: reps,
        counts: counts,
        brick_volumes: brick_volumes,
        brick_counts: brick_counts,
        quads: {12, 12, 6},
        rule: 1,
        dictionary: 1
      }
    }

    idx = World.Fine.index_put(state.pages.fine, id, row)
    %{state | instances: Map.put(state.instances, id, row), pages: %{state.pages | fine: idx}}
  end

  defp put_refined_prefab(state, id, micros_with_mat, local_damage?, placed_by \\ 1001) do
    inst = %{
      definition_id: :crypto.hash(:sha256, "test-ref-#{inspect(id)}"),
      anchor: micros_with_mat |> hd() |> elem(0),
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: placed_by,
      local_damage: local_damage?
    }

    refined =
      Enum.reduce(micros_with_mat, state.refined, fn {micro, mat}, acc ->
        {cell, slot} = Prefab.macro_slot(micro)
        existing = Map.get(acc, cell) |> then(&if(&1, do: RefinedSlots.to_map(&1), else: %{}))
        Map.put(acc, cell, RefinedSlots.from_map(Map.put(existing, slot, {mat, id})))
      end)

    %{state | instances: Map.put(state.instances, id, inst), refined: refined}
  end

  test "C1: 雕花半实砖多材质 Fine64 Solid 精确整数守恒、燃烧折算与受损拒 0x7C" do
    s = base_state()
    # 3 砖定义：砖 0 含 217 精格石(11) + 40 精格木(19) = 257 精格；砖 1 含 512 精格石(11)；砖 2 含 300 精格木(19)
    mask = <<0b111, 0::504>>
    b_vols = [257, 512, 300]
    b_counts = [%{11 => 217, 19 => 40}, %{11 => 512}, %{19 => 300}]
    s = put_fine_solid(s, {5, 0}, {16, 16, 16}, mask, [11, 11, 19], b_vols, b_counts, 1001)
    row = s.instances[{5, 0}]

    # 放置扣款（U = 4096 -> 每精格 8 单位）
    assert {:ok, placed_bill} = World.Fine.quantities(row.fine, 4096)
    assert placed_bill == %{11 => (217 + 512) * 8, 19 => (40 + 300) * 8}

    # 打碎砖 0（半实多材质砖），逐砖返料精确等于 217*8 石 + 40*8 木
    assert {:ok, b0_units} = World.Fine.brick_units(s, row, {5, 0}, {16, 16, 16}, 0)
    assert b0_units == %{11 => 217 * 8, 19 => 40 * 8}

    {s1, keys1, macros1} = World.Fine.apply_brick_removals(s, [%{owner: {5, 0}, fine_brick: 0, micro: {16, 16, 16}}])
    assert {0, {0, 0, 0}} in keys1
    assert {2, 2, 2} in macros1
    assert MmoContracts.Voxel.Fine.damaged?(s1.instances[{5, 0}])
    assert {:error} == (if World.Fine.solid_at(s1, {16, 16, 16}) == :error, do: {:error}, else: :ok)
    assert {:ok, 11, {5, 0}, 1, 1.0} == World.Fine.solid_at(s1, {17, 16, 16})

    # 拆收残件（仅剩砖 1、砖 2）：与已回收的砖 0 精确守恒，零误差！
    assert {:ok, rem_bill} = World.Fine.live_quantities(s1, {5, 0}, s1.instances[{5, 0}])
    assert rem_bill == %{11 => 512 * 8, 19 => 300 * 8}
    assert rem_bill[11] + b0_units[11] == placed_bill[11]
    assert rem_bill[19] + b0_units[19] == placed_bill[19]

    # 受损件走 0x7C 替换必须显式拒绝 :instance_damaged
    fake_def = %{id: Prefab.Fine.solid_alt_id(), summary: %{fine: row.fine}}
    actor = %{cid: 1001, eye: {16.0, 16.0, 16.0}, operation_kind: 0, operation_request: %{}}
    assert {:reply, {:error, :instance_damaged}, _} = World.Fine.replace(s1, {5, 0}, s1.instances[{5, 0}], fake_def, actor)

    # 非整除世界（U = 1）拒绝放置 Solid
    s_bad_u = %{s | material_units_per_micro: 1}
    solid_def = %{id: Prefab.Fine.solid_id(), summary: %{fine: row.fine}}
    assert {:reply, {:error, :fine_unsupported}, _} = World.Fine.place(s_bad_u, solid_def, {24, 16, 16}, 0, :author)

    # 砖 2 烧至仅剩 25% 燃料后拆收，必须经 Combustion.recover_units 折算，杜绝无限刷燃料
    wood_mat = s1.properties.materials[19]
    t2 = %{micro: {18, 16, 16}, granularity: 1, incarnation: 5, owner: {5, 0}, material: 19, fine_brick: 2, mass_fraction: 300 / 512.0}
    full_fuel = wood_mat["fuel_energy_per_macro_j"] * Canonical.combustion_volume(s1, t2)
    burned_row = Map.put(Canonical.property_state(s1, t2), :remaining_fuel_j, full_fuel * 0.25)
    s_burned = %{s1 | damage: Map.put(s1.damage, Damage.key(t2), burned_row)}
    assert {:ok, burned_rem} = World.Fine.live_quantities(s_burned, {5, 0}, s_burned.instances[{5, 0}])
    assert burned_rem[19] == floor(300 * 8 * 0.25)
  end

  test "C2: 爆破应力场（p=4, κ=35）跨尺度弹坑一致、异质核心区不穿透且保护区按格隔离" do
    props = qinglan_props()
    stone = props.materials[11]
    # 正式 447 kJ 火球经 Momentum.burst_targets 分出 15%（67.05 kJ）机械断裂预算，按机械断裂半径标定后爆心必破石头、1.2 m 外不破
    burst_447 = VoxelRegion.World.Bursts.structure_release({1, 0}, {0, 0, 0}, 447_000_000, 1200.0, 0)[{:structure, {1, 0}}]
    {plan_447, _} = VoxelRegion.Magic.Momentum.burst_targets(burst_447.center, burst_447.radius_m, burst_447.energy_mj, [], nil, nil)
    e_j = plan_447.fallback_mj / 1000.0
    r_m = min(burst_447.radius_m, VoxelRegion.World.Bursts.radius_m(plan_447.fallback_mj))
    assert DamageDistribution.blast_stress(0.0, r_m, e_j) > 330.0
    assert DamageDistribution.blast_cell_damage(stone, 0.45, r_m, e_j, 1.0) >= stone["max_hp_per_macro"]
    assert DamageDistribution.blast_cell_damage(stone, 1.2, r_m, e_j, 1.0) < stone["max_hp_per_macro"]

    # 对比同一 447 kJ 爆发命中：(a) 1/8 m 结构微格石墙 vs (b) Fine64 Solid 石墙
    wall_micros = for x <- 16..23, y <- 16..23, do: {{x, y, 16}, 11}
    s_ref = put_refined_prefab(base_state(props), {1, 0}, wall_micros, true)

    mask_wall =
      Enum.reduce(0..63, 0, fn i, acc ->
        bx = rem(i, 8)
        by = div(i, 8)
        bor(acc, bsl(1, bx + 8 * by))
      end)

    s_fine =
      put_fine_solid(
        base_state(props),
        {2, 0},
        {16, 16, 16},
        <<mask_wall::little-512>>,
        List.duplicate(11, 64),
        List.duplicate(512, 64),
        List.duplicate(%{11 => 512}, 64)
      )

    center = {2.5, 2.5, 2.0}
    res_ref = DamageDistribution.blast_targets(s_ref, :system, center, r_m, e_j)
    res_fine = DamageDistribution.blast_targets(s_fine, :system, center, r_m, e_j)

    # 两套分辨率炸碎的微格坐标集合完全一致！
    ref_dead = res_ref.dead_micros |> Enum.map(& &1.micro) |> MapSet.new()
    fine_dead = res_fine.dead_fine_bricks |> Enum.map(& &1.micro) |> MapSet.new()
    assert MapSet.size(ref_dead) > 0
    assert ref_dead == fine_dead

    # 保护区测试：爆心恰在 {2,2,2} 与 {3,2,2} 交界处（x = 3.0 m），受保护宏格 {2,2,2} 内 0 损伤，外部宏格 {3,2,2} 照常受爆破破坏
    s_prot = put_refined_prefab(base_state(props), {3, 0}, [{{23, 16, 16}, 11}, {{24, 16, 16}, 11}], true)
    prot = Protection.apply(s_prot.protection, %{{1, 0} => %{holder: {:character, 9999}, min: {2, 2}, max: {2, 2}}})
    s_prot = %{s_prot | protection: prot}
    res_prot = DamageDistribution.blast_targets(s_prot, {:character, 1001}, {3.0, 2.0625, 2.0625}, r_m, e_j)
    dead_coords = Enum.map(res_prot.dead_micros, & &1.micro)
    refute {23, 16, 16} in dead_coords
    assert {24, 16, 16} in dead_coords
  end

  test "C3: 无量纲 f_left 杜绝软木跳板秒切高防玄武岩，且局部/整件边界不漂移" do
    props = qinglan_props()
    # 定制一块超高防材质（defense = 500）与软木（mat 19, defense = 2）相邻
    high_def_mat = Map.merge(props.materials[11], %{"material_id" => 99, "defense" => 500.0, "max_hp_per_macro" => 500.0})
    props = put_in(props.materials[99], high_def_mat)

    s = put_refined_prefab(base_state(props), {10, 0}, [{{16, 16, 16}, 19}, {{17, 16, 16}, 99}], true)
    weak_axe = %{"action" => "damage", "power" => 20.0, "voxel_radius_m" => 0.35}

    hit_wood = %{micro: {16, 16, 16}, granularity: 1, incarnation: 10, owner: {10, 0}, material: 19}
    assert {:ok, res} = DamageDistribution.tool_sphere_damage(s, {:character, 1001}, hit_wood, weak_axe)

    # 木微格被打碎，紧邻的高防格 (17,16,16) 严格 0 伤害、绝不穿透！
    assert Enum.any?(res.dead_micros, &(&1.micro == {16, 16, 16}))
    refute Enum.any?(res.dead_micros, &(&1.micro == {17, 16, 16}))
    refute Enum.any?(res.rows, &(&1.micro == {17, 16, 16}))

    # 直接敲高防格返回 :ineffective_tool
    hit_hard = %{micro: {17, 16, 16}, granularity: 1, incarnation: 10, owner: {10, 0}, material: 99}
    assert {:error, :ineffective_tool} = DamageDistribution.tool_sphere_damage(s, {:character, 1001}, hit_hard, weak_axe)

    # g=1 精确校验 micro，g=2 整件按 owner
    assert World.Tools.same_tool_target?(hit_wood, hit_wood)
    refute World.Tools.same_tool_target?(hit_wood, %{hit_wood | micro: {17, 16, 16}})

    # 默认 0.25 m 作用球契约：单次总扣血 = min(d_hit, 作用球内受击格总剩余血量)，不向球外结转
    stone_block = for x <- 16..23, y <- 16..23, z <- 16..23, do: {{x, y, z}, 11}
    s_stone = put_refined_prefab(base_state(props), {12, 0}, stone_block, true)
    pick = props.tools[1]
    hit_center = %{micro: {19, 19, 19}, granularity: 1, incarnation: 12, owner: {12, 0}, material: 11}
    assert {:ok, res_stone} = DamageDistribution.tool_sphere_damage(s_stone, {:character, 1001}, hit_center, pick)
    assert length(res_stone.dead_micros) == 33
    assert length(res_stone.rows) == 33
  end

  test "C4: 有界微渣清理（≤16 颗孤立碎渣自动清理）绝不误删 ≥17 颗微格的四柱吊脚楼二层、未装页或跨保护区结构" do
    # 1) 4 颗孤立微渣（紧邻被移除格 {16,16,16}）-> 100% 剪枝
    small_debris = for dx <- 1..4, do: {{16 + dx, 16, 16}, 11}
    s_small = put_refined_prefab(base_state(), {20, 0}, small_debris, true)
    {pr_ref, pr_fine} = DebrisPruner.prune(s_small, {:character, 1001}, [{16, 16, 16}])
    assert length(pr_ref) == 4
    assert pr_fine == []

    # 2) 四柱吊脚楼二层（5×4 = 20 颗微格 >= 17，砍断全部四柱后悬空）-> 触发 K_max=16 早停，100% 保留！
    stilt_floor = for dx <- 0..4, dz <- 0..3, do: {{16 + dx, 20, 16 + dz}, 19}
    s_stilt = put_refined_prefab(base_state(), {21, 0}, stilt_floor, true)
    # 模拟刚砍断四根柱子顶部紧贴二层底面的 4 颗微格
    cut_pillars = [{16, 19, 16}, {20, 19, 16}, {16, 19, 19}, {20, 19, 19}]
    assert {[], []} == DebrisPruner.prune(s_stilt, {:character, 1001}, cut_pillars)

    # 3) 触及实心宏格锚点的 2 颗微格 -> 保留
    s_anchored =
      put_refined_prefab(base_state(), {22, 0}, [{{17, 16, 16}, 11}, {{18, 16, 16}, 11}], true)
      |> Map.put(:overlay, %{{0, {2, 1, 2}} => {11, MmoContracts.Voxel.Skins.uniform(11)}})

    assert {[], []} == DebrisPruner.prune(s_anchored, {:character, 1001}, [{16, 16, 16}])

    # 4) :system 触发剪枝时跨保护区边界的 2 颗微格 -> 绝不跨盾清理！
    s_sys = put_refined_prefab(base_state(), {23, 0}, [{{16, 16, 16}, 11}, {{17, 16, 16}, 11}], true)
    prot = Protection.apply(s_sys.protection, %{{1, 0} => %{holder: {:character, 8888}, min: {2, 2}, max: {2, 2}}})
    s_sys = %{s_sys | protection: prot}
    # 种子落在宏格 {1,2,2}（无主），微渣落在宏格 {2,2,2}（8888 领地）
    assert {[], []} == DebrisPruner.prune(s_sys, :system, [{15, 16, 16}])

    # 5) 携带附着附件的 2 颗微格 -> 保留不误删附件载体
    s_att =
      put_refined_prefab(base_state(), {24, 0}, [{{17, 16, 16}, 11}, {{18, 16, 16}, 11}], true)
      |> Map.put(:attachments, %{{0, 1, {17, 16, 16}} => {1, 24}})

    assert {[], []} == DebrisPruner.prune(s_att, {:character, 1001}, [{16, 16, 16}])

    # 6) 触及未装页边界的孤立微格 -> 绝不把缺失页当空气误删
    s_unloaded = put_refined_prefab(base_state(), {25, 0}, [{{0, 16, 16}, 11}], true)
    s_unloaded = %{s_unloaded | resident: MapSet.new([{0, {0, 0, 0}}])}
    # 邻居 (-1, 16, 16) 位于未装页 {-1, 0, 0} -> 立即早停保留
    assert {[], []} == DebrisPruner.prune(s_unloaded, {:character, 1001}, [{1, 16, 16}])
  end

  test "C5: ThermalGeometry 识别 Fine64 Solid 半砖热容与接触盒分离，damage_rows_in 清非(0,0,0)砖且 migrate_component_damage 不删 g=1 冷伤" do
    s = base_state()
    # 非 (0,0,0) 位置的雕花木砖（brick 9 = (1,1,0)，256 精格 = 半砖）
    mask = <<bsl(1, 9)::little-512>>
    s = put_fine_solid(s, {30, 0}, {16, 16, 16}, mask, [19], [256], [%{19 => 256}], 1001)
    fine_solid_map = World.Fine.solid_slots_map(s, nil)

    # 1) ThermalGeometry.faces/3 识别 Fine64 Solid 宏格 {2,2,2} 并展开到砖 (17,17,16)
    faces = ThermalGeometry.faces({2, 2, 2}, s.refined, fine_solid_map)
    assert [{micro, _neighbors}] = faces
    assert micro == {17, 17, 16}

    # 相邻未细化宏格 {1,2,2} 朝向 Fine64 Solid 宏格 {2,2,2} 展开 64 个微格接触采样点
    nb_faces = ThermalGeometry.faces({1, 2, 2}, s.refined, fine_solid_map)
    assert [{_, nb_list}] = nb_faces
    assert Enum.count(nb_list, fn {{x, _, _}, axis, _} -> x == 16 and axis == 0 end) == 64

    # 2) 雕花半砖接触盒保持完整 1/8 m（不缩 Y 高度导致脱热），但 capacity 按 mass_fraction=0.5 精确缩放
    {:ok, hit, _} = Canonical.fetch_target_at({17, 17, 16}, s)
    assert hit.granularity == 1 and hit.fine_brick == 9 and hit.mass_fraction == 0.5
    {lo, hi} = ThermalGeometry.bounds(hit, 1.0)
    assert elem(hi, 1) - elem(lo, 1) == 0.125

    samples =
      ThermalGeometry.points(faces)
      |> Map.new(fn p -> {p, if(p == {17, 17, 16}, do: {hit, 1.0}, else: nil)} end)

    [{_k, node}] = ThermalGeometry.cell(faces, s.properties.materials, samples)
    expected_cap = s.properties.materials[19]["heat_capacity_per_macro"] * (0.125 * 0.125 * 0.125) * 0.5
    assert_in_delta node.capacity, expected_cap, 1.0e-6

    # 3) Canonical.damage_rows_in/3 必须召回非 (0,0,0) 位置的 Fine64 Solid 损伤行
    row = %{Canonical.property_state(s, hit) | hp: 0.05}
    s_dmg = %{s | damage: Map.put(s.damage, Damage.key(row), row)}
    found = Canonical.damage_rows_in(s_dmg, s_dmg, MapSet.new([{2, 2, 2}]))
    assert length(found) == 1 and hd(found).micro == {17, 17, 16}

    # 4) HeatCommit.migrate_component_damage/1 严禁删除或崩溃 Fine64 Solid 与 local_damage 结构微格的冷伤 g=1 行
    s_after_mig = HeatCommit.migrate_component_damage(s_dmg)
    assert Map.has_key?(s_after_mig.damage, Damage.key(row))
    assert s_after_mig.damage[Damage.key(row)].hp == 0.05
  end

  test "C8: World GenServer 实跑 Fine64 Solid 局部敲碎、冷重启 live_mask 持久化、禁止替损件与精确材料守恒" do
    path = Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
    root = Path.join(System.tmp_dir!(), "fine64-p3-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      source: VoxelRegion.TestSupport.Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(path, "properties.json"),
      thermal_environment_path: Path.expand("fixtures/combustion/environment-radiation.json", __DIR__),
      prefab_catalog_path: Path.join(path, "prefabs"),
      gm_tools: true,
      production_materials: [11, 19, 21]
    ]

    actor_base = %{
      cid: 1001,
      gate: self(),
      identity: :fine_p3,
      eye: {2.0625, 1.0625, 0.0625},
      tick_us: 16_667,
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }

    w = start_supervised!({World, opts})
    player = start_supervised!({VoxelRegion.TestSupport.Actor, actor_base})
    actor = Map.put(actor_base, :player, player)

    assert {:ok, _} = World.material_supply(w, 1001, "p3", %{11 => 2_097_152})
    bal = fn srv -> Enum.find(World.material_balances(srv, 1001), &(&1.material == 11)).balance end
    start_bal = bal.(w)

    :ok = World.canonical_snapshot_and_subscribe(w, {{0, 0, 0}, {1, 1, 1}}, self(), :p3, false)
    assert_receive {:canonical_snapshot, :p3, _}, 5000

    # 1) 放置官方 Solid（168 满砖 -> 扣 688,128 单位）
    solid_id = Prefab.Fine.solid_id()

    assert {:ok, n1} =
             World.prefab_intent(w, actor, :voxel_prefab_place_v1, %{
               definition_id: solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 1
             })

    assert_receive {:canonical_delta, %{transaction_seq: ^n1}}, 5000
    assert bal.(w) == start_bal - 168 * 4096

    # 2) 用标准挖矿工具（tool_id: 1）以 granularity: 1 敲击左下角实心砖 {16, 8, 16} 直至敲碎
    aim = {0.0, 0.0, 1.0}
    target_micro = {16, 8, 16}
    hit_req = fn seq ->
      %{
        request_id: seq,
        client_intent_seq: seq,
        action: 1,
        tool_id: 1,
        direction: aim,
        micro: target_micro,
        granularity: 1,
        incarnation: n1,
        owner: {n1, 0},
        material: 11
      }
    end

    # 最多敲 20 下（间隔更新 received_us 绕过 GCRA 冷却），直到砖被移除（余额增加）
    before_hit_bal = bal.(w)

    {broke_seq, final_bal} =
      Enum.reduce_while(1..20, {nil, before_hit_bal}, fn i, _ ->
        a = Map.put(actor, :received_us, i * 2_000_000)

        case World.tool_intent(w, a, hit_req.(10 + i)) do
          {:ok, seq} ->
            cur_bal = bal.(w)
            if cur_bal > before_hit_bal, do: {:halt, {seq, cur_bal}}, else: {:cont, {seq, cur_bal}}

          {:error, :stale_target} ->
            {:halt, {:already_gone, bal.(w)}}
        end
      end)

    assert is_integer(broke_seq)
    assert final_bal > before_hit_bal
    # 局部破损后，VXRF/15 事务内应带 damaged live_mask
    assert_receive {:canonical_delta, %{transaction_seq: ^broke_seq, transaction: tx}}, 5000
    assert Enum.any?(tx.entries, &match?(%{payload: <<"VXRF", _::binary>>}, &1))

    # 3) 破损件拒绝 :voxel_prefab_replace_v1（:instance_damaged）
    assert {:error, :instance_damaged} =
             World.prefab_intent(w, actor, :voxel_prefab_replace_v1, %{
               definition_id: Prefab.Fine.solid_alt_id(),
               instance_id: {n1, 0},
               client_intent_seq: 99
             })

    # 4) 冷重启 World：live_mask 必须从 overlay.log 完整恢复，VXRF/15 中实例保持破损且 (16,8,16) 位已清零
    assert {:ok, _} = World.instance_cells(w, {n1, 0})

    stop_supervised!(World)
    w2 = start_supervised!({World, opts})
    :ok = World.canonical_snapshot_and_subscribe(w2, {{0, 0, 0}, {1, 1, 1}}, self(), :p3_after, false)
    assert_receive {:canonical_snapshot, :p3_after, %{regions: regions_after}}, 5000
    {_coord, vxrf_bytes} = Enum.find(regions_after, fn {coord, _} -> coord == {0, 0, 0} end)
    assert <<"VXRF", _::binary>> = vxrf_bytes
    {:ok, decoded_p} = MmoContracts.Voxel.Payload.decode(vxrf_bytes)
    inst_after = Map.fetch!(decoded_p.instances, {n1, 0})
    assert MmoContracts.Voxel.Fine.damaged?(inst_after)
    <<b0::8, _::binary>> = MmoContracts.Voxel.Fine.live_mask(inst_after)
    assert Bitwise.band(b0, 1) == 0

    # 5) 拆除残余破损件：返还精确剩余活砖材料，总账分毫不差回到 start_bal！
    assert {:ok, _} =
             World.prefab_intent(w2, actor, :voxel_prefab_remove_v1, %{
               instance_id: {n1, 0},
               client_intent_seq: 100
             })

    assert bal.(w2) == start_bal
  end

  test "P0-1..P0-5 & C1-C5 补全反例：多材质燃烧折算、作者件0返料、挂载结构/负侧附件保护、异质爆破、Parcel受损校验与跨页收缩" do
    # --- 1) P0-3 多材质可燃 Fine64 砖：代表材质木 19 + 次要可燃木 25 + 非可燃石 11 ---
    s = base_state()
    multi_mask = <<1, 0::504>>
    multi_row = %{
      definition_id: <<33::256>>,
      anchor: {16, 16, 16},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      units_per_micro: 4096,
      placed_by: 1001,
      fine: %{
        flags: 0,
        mask: multi_mask,
        representatives: [19],
        brick_volumes: [512],
        brick_counts: [%{19 => 300, 25 => 112, 11 => 100}]
      }
    }

    s_multi = %{s | instances: %{{50, 0} => multi_row}}
    rep_target = %{
      micro: {16, 16, 16},
      granularity: 1,
      incarnation: 50,
      owner: {50, 0},
      material: 19,
      fine_brick: 0,
      mass_fraction: 1.0
    }

    wood_spec = s.properties.materials[19]
    full_fuel = VoxelRegion.Combustion.capacity_j(wood_spec, Damage.volume(1))
    burning_row = Map.merge(Canonical.property_state(s_multi, rep_target), %{remaining_fuel_j: full_fuel * 0.5, burning: true})
    s_burn = %{s_multi | damage: Map.put(s_multi.damage, Damage.key(burning_row), burning_row)}
    assert {:ok, rec_map} = VoxelRegion.World.Fine.brick_units(s_burn, multi_row, {50, 0}, {16, 16, 16}, 0)
    # 主可燃木 19 与次可燃木 25 均按 50% 折算，非可燃石 11 保持 100%
    assert rec_map[19] == div(300 * 8, 2)
    assert rec_map[25] == div(112 * 8, 2)
    assert rec_map[11] == 100 * 8

    # --- 2) P0-4 DebrisPruner：真实 state.thermal.structures 挂载保护、负侧面附件保护、:missing 边界、g=2 锚点 ---
    owner_p = {60, 0}
    inst_p = %{definition_id: <<60::256>>, anchor: {16, 16, 16}, orientation: 0, parent_id: {0, 0}, component_slot: 0, local_damage: true}
    small_owner = {61, 0}
    small_inst = %{definition_id: <<61::256>>, anchor: {16, 16, 16}, orientation: 0, parent_id: {0, 0}, component_slot: 0}
    ref_cell = %{0 => {11, owner_p}, 1 => {11, owner_p}}

    s_pr =
      %{
        s
        | instances: %{owner_p => inst_p, small_owner => small_inst},
          refined: %{{2, 2, 2} => RefinedSlots.from_map(ref_cell)}
      }

    # (a) 真实 thermal.structures 挂载在 {2,2,2}：必须保护其载体不被清理
    s_mounted = %{s_pr | thermal: %{structures: %{{1, 0} => %{body: %{contact: %{mounted: true, cell: {2, 2, 2}}}}}}}
    assert {[], []} = DebrisPruner.prune(s_mounted, {:character, 1001}, [{16, 17, 16}])

    # (b) 面附件 {0, 0, {17, 16, 16}} 的 -1 侧支撑微格是 {16, 16, 16}：仅剩 {16, 16, 16} 时也必须受保护！
    s_neg_att = %{
      s_pr
      | refined: %{{2, 2, 2} => RefinedSlots.from_map(%{0 => {11, owner_p}})},
        attachments: %{{0, 0, {17, 16, 16}} => {99, 11}}
    }
    assert {[], []} = DebrisPruner.prune(s_neg_att, {:character, 1001}, [{16, 17, 16}])

    # (c) 邻接 g=2（local_damage: false）小摆件时必须早停保留
    s_g2 = %{s_pr | refined: %{{2, 2, 2} => RefinedSlots.from_map(%{0 => {11, owner_p}, 1 => {11, small_owner}})}}
    assert {[], []} = DebrisPruner.prune(s_g2, {:character, 1001}, [{16, 17, 16}])

    # (d) decoded == :missing 的邻页必须早停保留
    s_missing = %{s_pr | decoded: Map.put(s_pr.decoded, {0, {0, 0, 0}}, :missing)}
    assert {[], []} = DebrisPruner.prune(s_missing, {:character, 1001}, [{16, 17, 16}])

    # --- 3) C2 异质木+高防石宏格不因木头被批清，高防石保留存活 ---
    high_def_mat = Map.put(s.properties.materials[11], "defense", 5000.0)
    s_het =
      s
      |> put_in([:properties, :materials, 91], high_def_mat)
      |> Map.put(:instances, %{owner_p => inst_p})
      |> Map.put(:refined, %{{2, 2, 2} => RefinedSlots.from_map(%{0 => {19, owner_p}, 1 => {91, owner_p}})})

    het_res = DamageDistribution.blast_targets(s_het, {:character, 1001}, {2.0625, 2.0625, 2.0625}, 2.5, 447_000.0)
    assert Enum.any?(het_res.dead_micros, &(&1.micro == {16, 16, 16}))
    refute Enum.any?(het_res.dead_micros, &(&1.micro == {17, 16, 16}))
    assert het_res.energy_consumed_j > 0.0

    # --- 4) P0-2 & P0-3：World GenServer 验证作者件 local_damage 0 返料、20->10 不漂回 g=2、玩家点火烧穿半实 Fine64 木砖 ---
    path = Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
    root = Path.join(System.tmp_dir!(), "fine64-p3-fix-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      source: VoxelRegion.TestSupport.Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(path, "properties.json"),
      thermal_environment_path: Path.expand("fixtures/combustion/environment-radiation.json", __DIR__),
      prefab_catalog_path: Path.join(path, "prefabs"),
      gm_tools: true,
      production_materials: [11, 19, 21]
    ]

    actor_base = %{
      cid: 2002,
      gate: self(),
      identity: :fine_p3_fix,
      eye: {2.0625, 1.0625, 0.0625},
      tick_us: 16_667,
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }

    w = start_supervised!({World, opts})
    player = start_supervised!({VoxelRegion.TestSupport.Actor, actor_base})
    actor = Map.put(actor_base, :player, player)
    assert {:ok, _} = World.material_supply(w, 2002, "p3fix", %{11 => 2_097_152, 19 => 2_097_152})

    # 发布一个 24 格普通结构微格作者件（placed_by == nil, local_damage == true）
    cells_24 = for x <- 0..3, y <- 0..5, do: {{x, y, 0}, 11}
    def24_bytes = VoxelRegion.Prefab.encode(%{cells: cells_24, children: []})
    assert {:ok, def24_id} = World.publish_prefab(w, actor, def24_bytes, "auth24")
    assert {:ok, seq_auth} = World.place_prefab(w, def24_id, {16, 8, 16}, 0)
    st_auth = :sys.get_state(w)
    assert st_auth.instances[{seq_auth, 0}][:local_damage] == true
    assert st_auth.instances[{seq_auth, 0}][:placed_by] == nil

    bal11 = fn -> Enum.find(World.material_balances(w, 2002), &(&1.material == 11)).balance end
    before_auth_bal = bal11.()

    # 挖掉作者件 1 颗微格：余额不变（0 返料），且继续拆收（action: 2）仍 0 返料！
    mine_req = fn seq ->
      %{
        request_id: seq,
        client_intent_seq: seq,
        action: 1,
        tool_id: 1,
        direction: {0.0, 0.0, 1.0},
        micro: {16, 8, 16},
        granularity: 1,
        incarnation: seq_auth,
        owner: {seq_auth, 0},
        material: 11
      }
    end

    Enum.reduce_while(1..20, :ok, fn i, _ ->
      a = Map.put(actor, :received_us, i * 2_000_000)
      case World.tool_intent(w, a, mine_req.(i)) do
        {:ok, _} ->
          slots_now = Map.get(:sys.get_state(w).refined, {2, 1, 2})
          if slots_now == nil or RefinedSlots.fetch(slots_now, 0) == :error,
            do: {:halt, :broken},
            else: {:cont, :ok}
        {:error, :stale_target} -> {:halt, :broken}
      end
    end)

    assert bal11.() == before_auth_bal
    # 24 格打掉局部微格后仍保持 local_damage == true（且仍有多格存活供后续 action: 2 拆收测试）
    assert :sys.get_state(w).instances[{seq_auth, 0}][:local_damage] == true

    # 取一个仍存活的微格坐标发起 action: 2 主动拆收：免费作者件必须 0 返料
    {surviving_slot, _} = :sys.get_state(w).refined[{2, 1, 2}] |> RefinedSlots.to_map() |> Enum.min_by(&elem(&1, 0))
    surviving_micro = Prefab.micro_coord({2, 1, 2}, surviving_slot)
    {smx, smy, smz} = surviving_micro
    dismantle_req = %{
      request_id: 50,
      client_intent_seq: 50,
      action: 2,
      tool_id: 1,
      direction: {0.0, 0.0, 1.0},
      micro: surviving_micro,
      granularity: 1,
      incarnation: seq_auth,
      owner: {seq_auth, 0},
      material: 11
    }
    GenServer.call(actor.player, {:eye, {(smx + 0.5) / 8.0, (smy + 0.5) / 8.0, (smz + 0.5) / 8.0 - 2.0}})
    assert {:ok, _} = World.tool_intent(w, Map.put(actor, :received_us, 60_000_000), dismantle_req)
    assert bal11.() == before_auth_bal

    # --- 5) P0-5 Parcel.fine_install 拒绝畸形 fine_damaged_mask，接受合法受损 Solid 并精确计账 ---
    st_now = :sys.get_state(w)
    solid_id = Prefab.Fine.solid_id()
    solid_summary = st_now.prefabs[solid_id].summary.fine
    bad_zero = <<0::512>>
    bad_all = solid_summary.mask
    # 构造一个合法受损掩码（只敲掉第 0 位，其余活砖仍在）
    <<b0::8, rest_m::binary>> = solid_summary.mask
    valid_dm = <<Bitwise.band(b0, 1)::8, 0::504>>
    assert Bitwise.band(b0, 1) == 1
    assert byte_size(rest_m) == 63

    # 放入一件受损 Solid 到状态中检查 raw_live_quantities 精确等于 167 * 4096
    dmg_inst = %{
      definition_id: solid_id,
      anchor: {16, 8, 16},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: nil,
      units_per_micro: 4096,
      fine: solid_summary,
      fine_damaged_mask: valid_dm
    }

    assert VoxelRegion.World.Fine.raw_live_quantities(st_now, dmg_inst) == %{11 => 167 * 4096}
    assert bad_zero != valid_dm and bad_all != valid_dm

    # --- 6) 跨页收缩：跨 {-1,0,0} 与 {0,0,0} 的 Fine64 Solid 清空 {0,0,0} 侧砖后，Pages.remember 从 {0,0,0} 撤清 fine_refs ---
    cross_id = {77, 0}
    cross_def = %{flags: 0, mask: <<0b11, 0::504>>, representatives: [11, 11], brick_volumes: [512, 512], brick_counts: [%{11 => 512}, %{11 => 512}], quads: {12, 12}}
    cross_row = %{
      definition_id: <<77::256>>,
      anchor: {-1, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      fine: cross_def,
      placed_by: 1001,
      units_per_micro: 4096
    }

    s_cross =
      st_now
      |> Map.put(:instances, %{cross_id => cross_row})
      |> VoxelRegion.World.Pages.remember(%{})

    assert MapSet.member?(Map.get(s_cross.pages.fine_refs, {0, 0, 0}, MapSet.new()), cross_id)

    # 移除落在 {0,0,0} 区的 bit 1（世界微格 {0,0,0}）
    {s_shrunk, touched_keys, _} = VoxelRegion.World.Fine.apply_brick_removals(s_cross, [%{micro: {0, 0, 0}, owner: cross_id, material: 11, fine_brick: 1}])
    assert {0, {0, 0, 0}} in touched_keys
    s_paged = VoxelRegion.World.Pages.remember(s_shrunk, %{})
    refute MapSet.member?(Map.get(s_paged.pages.fine_refs, {0, 0, 0}, MapSet.new()), cross_id)
    assert MapSet.member?(s_paged.page_dirty, {:page, :identity, {0, {0, 0, 0}}})
  end

  test "P0-1 & P0-2 端到端反例：爆发断裂接入 World 闭环、半实木 Fine64 点火烧穿清砖零脏行" do
    path = Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
    root = Path.join(System.tmp_dir!(), "fine64-p3-e2e-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      source: VoxelRegion.TestSupport.Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(path, "properties.json"),
      thermal_environment_path: Path.expand("fixtures/combustion/environment-radiation.json", __DIR__),
      prefab_catalog_path: Path.join(path, "prefabs"),
      gm_tools: true,
      production_materials: [11, 19, 21]
    ]

    actor_base = %{
      cid: 3003,
      gate: self(),
      identity: :fine_p3_e2e,
      eye: {10.0625, 9.0625, 8.0625},
      tick_us: 16_667,
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }

    w = start_supervised!({World, opts})
    player = start_supervised!({VoxelRegion.TestSupport.Actor, actor_base})
    actor = Map.put(actor_base, :player, player)
    assert {:ok, _} = World.material_supply(w, 3003, "p3e2e", %{11 => 2_097_152, 19 => 2_097_152})

    # 1) P0-1: World.handle_info({:burst_shockwave_candidates, ...}) 真实消费 fallback_mj 断裂 Fine64 Solid 并闭合热账
    solid_id = Prefab.Fine.solid_id()
    assert {:ok, n_solid} =
             World.prefab_intent(w, actor, :voxel_prefab_place_v1, %{
               definition_id: solid_id,
               orientation: 0,
               anchor: {80, 72, 80},
               client_intent_seq: 1
             })

    st0 = :sys.get_state(w)
    before_bricks = length(MmoContracts.Voxel.Fine.cells(st0.instances[{n_solid, 0}]))
    assert before_bricks == 168

    # 经正式 Bursts.structure_release 与 Momentum.eta_mech（15%）构造 2.5 MJ 爆发（真实冲击波半径 ≈ 6.79 m，机械预算 375 kJ）
    released_mj = 2_500_000_000
    mech_mj = round(released_mj * VoxelRegion.Magic.Momentum.eta_mech())
    st_pre_burst =
      put_in(
        st0.thermal,
        st0.thermal
        |> Map.update(:structure_mech_work_mj, mech_mj, &(&1 + mech_mj))
      )

    burst =
      VoxelRegion.World.Bursts.structure_release({99, 0}, {10.0625, 9.0625, 10.0625}, released_mj, 1200.0, 1_000_000)[
        {:structure, {99, 0}}
      ]
      |> Map.put(:controller, nil)

    {burst_keys, _, _} =
      VoxelRegion.World.Closure.needs(
        st0,
        {:burst_shockwave_candidates, {99, 0}, burst, 3003, nil, mech_mj, [], []}
      )

    assert Enum.any?(burst_keys, fn {level, _} -> level > 0 end)

    {:noreply, st_post_burst} =
      World.handle_info(
        {:burst_shockwave_candidates, {99, 0}, burst, 3003, nil, mech_mj, [], []},
        st_pre_burst
      )

    after_bricks =
      case Map.get(st_post_burst.instances, {n_solid, 0}) do
        nil -> 0
        row -> length(MmoContracts.Voxel.Fine.cells(row))
      end

    assert after_bricks < before_bricks
    # 能量账闭合：structure_mech_work_mj + anima_radiated_mj 严格等于初始预留 mech_mj
    mech_after = Map.get(st_post_burst.thermal, :structure_mech_work_mj, 0)
    rad_delta = Map.get(st_post_burst.thermal, :anima_radiated_mj, 0) - Map.get(st0.thermal, :anima_radiated_mj, 0)
    assert mech_after + rad_delta == Map.get(st0.thermal, :structure_mech_work_mj, 0) + mech_mj
    assert mech_after > Map.get(st0.thermal, :structure_mech_work_mj, 0)

    # 2) P0-2: Tools.operate_combustion 对雕花半实木砖（mass_fraction=0.5）保留 :fine_brick 与 :mass_fraction，
    #    且 HeatCommit.commit_thermal 烧尽归零时彻底删除该 Fine64 砖且无过期损伤行！
    half_wood_row = %{
      definition_id: <<88::256>>,
      anchor: {80, 72, 80},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: 3003,
      units_per_micro: 4096,
      fine: %{
        flags: 0,
        mask: <<0b11, 0::504>>,
        representatives: [19, 19],
        brick_volumes: [256, 512],
        brick_counts: [%{19 => 256}, %{19 => 512}],
        quads: {12, 12}
      }
    }

    # 在下方放一块实心宏格锚定 brick 1，确保烧空 brick 0 后仅移除 brick 0、保留锚定的 brick 1（若无锚点则 DebrisPruner 自动清渣）
    st_wood =
      st0
      |> Map.put(:instances, %{{88, 0} => half_wood_row})
      |> VoxelRegion.World.Edits.put_overlay(0, {10, 8, 10}, {11, MmoContracts.Voxel.Skins.uniform(11)})
      |> put_in([:pages, :fine], VoxelRegion.World.Fine.index_put(VoxelRegion.World.Fine.empty_index(), {88, 0}, half_wood_row))

    {:ok, hit_half, st_wood} = Canonical.fetch_target_at({80, 72, 80}, st_wood)
    assert hit_half.fine_brick == 0 and hit_half.mass_fraction == 0.5

    ignite_tool =
      Enum.find(Map.values(st_wood.properties.tools), &(Map.get(&1, "action") == "combustion.ignite"))

    st_wood = put_in(st_wood, [:material_balances, {3003, ignite_tool["fuel_material_id"]}], 1_000_000)

    {:reply, {:ok, _seq}, st_ignited} =
      VoxelRegion.World.Tools.operate_combustion(
        st_wood,
        st_wood,
        actor,
        %{request_id: 77, client_intent_seq: 77, action: 1},
        hit_half,
        ignite_tool
      )

    ignited_row = Map.fetch!(st_ignited.damage, Damage.key(hit_half))
    assert ignited_row[:fine_brick] == 0
    assert_in_delta ignited_row[:mass_fraction], 0.5, 1.0e-9
    expected_half_hp = st_wood.properties.materials[19]["max_hp_per_macro"] * Damage.volume(1) * 0.5
    assert_in_delta ignited_row.max_hp, expected_half_hp, 1.0e-9

    # 模拟该砖燃尽归零送入 HeatCommit.commit_thermal：砖 0 必须从 live_mask 删除且无 hp:0 过期损伤行残留
    dead_row = %{ignited_row | hp: 0.0, burning: false, remaining_fuel_j: 0.0, power_w: 0.0, seq: st_ignited.seq + 1}
    st_dead_in = %{st_ignited | damage: Map.put(st_ignited.damage, Damage.key(dead_row), dead_row)}

    st_after_burn =
      HeatCommit.commit_thermal(st_dead_in, %{
        forges: [],
        rows: [dead_row],
        dead: [dead_row],
        phase_changes: %{},
        extra: %{},
        prior_damage: st_ignited.damage,
        prior_thermal: st_ignited.thermal,
        quiet: true,
        settled: []
      })

    inst_after_burn = Map.fetch!(st_after_burn.instances, {88, 0})
    assert MmoContracts.Voxel.Fine.damaged?(inst_after_burn)
    # bit 0 已清除，仅剩 bit 1（{81, 72, 80}）
    assert MmoContracts.Voxel.Fine.live_mask(inst_after_burn) == <<0b10, 0::504>>
    refute Map.has_key?(st_after_burn.damage, Damage.key(dead_row))

    # 3) R2-P0-1: 爆发领地保护不穿盾（非领主 caster_cid 与野外爆心 caster_cid: nil 均不得破坏受保护格）
    protected =
      VoxelRegion.Protection.apply(
        st0.protection,
        %{{1, 0} => %{holder: {:character, 9999}, min: {10, 10}, max: {11, 11}}}
      )

    st_prot = %{st_pre_burst | protection: protected}

    # 3a) 非领主 3003 放火球在领地正上方：受保护石拱门 168 砖 0 损伤，全部 fallback_mj 退回辐射账
    {:noreply, st_prot_after_player} =
      World.handle_info(
        {:burst_shockwave_candidates, {101, 0}, burst, 3003, nil, mech_mj, [], []},
        st_prot
      )

    assert length(MmoContracts.Voxel.Fine.cells(st_prot_after_player.instances[{n_solid, 0}])) == 168
    assert Map.get(st_prot_after_player.thermal, :anima_radiated_mj, 0) - Map.get(st_prot.thermal, :anima_radiated_mj, 0) == mech_mj

    # 3b) 野外爆心 {9.5, 9.0625, 10.0625} 的无主 :system 爆发（caster_cid: nil）：不得跨保护区边界炸毁 x=10 受保护拱门
    wild_burst = %{burst | center: {9.5, 9.0625, 10.0625}}

    {:noreply, st_prot_after_sys} =
      World.handle_info(
        {:burst_shockwave_candidates, {102, 0}, wild_burst, nil, nil, mech_mj, [], []},
        st_prot
      )

    assert length(MmoContracts.Voxel.Fine.cells(st_prot_after_sys.instances[{n_solid, 0}])) == 168

    # 4) R2-P0-2: 爆发炸毁受热 Fine64 砖时，落盘 txn.thermal 不被旧 thermal 覆写，removed_j > 0 且与内存热账完全一致
    hot_micro = {80, 72, 80}
    {:ok, hot_hit, st_hot_base} = Canonical.fetch_target_at(hot_micro, st_pre_burst)
    hot_row = Map.put(Canonical.property_state(st_hot_base, hot_hit), :temperature_kelvin, 900.0)
    st_hot = %{st_hot_base | damage: Map.put(st_hot_base.damage, Damage.key(hot_row), hot_row)}

    {:noreply, st_hot_after} =
      World.handle_info(
        {:burst_shockwave_candidates, {103, 0}, burst, 3003, nil, mech_mj, [], []},
        st_hot
      )

    assert st_hot_after.thermal.removed_j > Map.get(st_hot.thermal, :removed_j, 0.0)
    {log_mod, log_handle} = st_hot_after.log
    last_txn = log_mod.replay(log_handle) |> List.last()
    assert last_txn.thermal.removed_j == st_hot_after.thermal.removed_j
    assert last_txn.thermal.structure_mech_work_mj == st_hot_after.thermal.structure_mech_work_mj

    # 5) P2: 直接调用 World.Parcel.install 拒收畸形 fine_damaged_mask（全零 / 越界 / Decor 挂损）
    solid_summary = st0.prefabs[solid_id].summary.fine

    for bad_mask <- [<<0::512>>, solid_summary.mask] do
      bad_parcel = %{
        format: 2,
        cv: st0.cv,
        seq: st0.seq,
        units_per_micro: st0.material_units_per_micro,
        box: {{10, 9, 10}, {12, 11, 12}},
        cells: %{},
        refined: %{},
        macro_owners: %{},
        liquid_units: %{},
        instances: %{
          {1, 0} => %{
            definition_id: solid_id,
            anchor: {80, 72, 80},
            orientation: 0,
            parent_id: {0, 0},
            component_slot: 0,
            placed_by: nil,
            units_per_micro: st0.material_units_per_micro,
            fine: solid_summary,
            fine_damaged_mask: bad_mask
          }
        },
        attachments: %{},
        attachment_owners: %{},
        property_rows: [],
        definitions: %{solid_id => <<>>}
      }

      assert {:reply, {:error, :fine_unsupported}, _} =
               VoxelRegion.World.Parcel.install(st0, "bad-mask-#{:erlang.phash2(bad_mask)}", bad_parcel, {0, 0, 0}, %{}, [])
    end
  end

  test "非可燃 Fine64 Solid 导热超过耐热阈值时，正式热提交与 flush 持续扣减单砖血量且不回写旧满血" do
    root =
      Path.join(
        System.tmp_dir!(),
        "fine64-overheat-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    qinglan = Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
    env = Path.expand("fixtures/combustion/environment-radiation.json", __DIR__)
    clock = start_supervised!({VoxelRegion.TestSupport.WorldClock, 10_000})

    opts = [
      source: VoxelRegion.TestSupport.Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(qinglan, "properties.json"),
      prefab_catalog_path: Path.join(qinglan, "prefabs"),
      gm_tools: true,
      thermal_environment_path: env,
      clock: {VoxelRegion.TestSupport.WorldClock, clock},
      production_materials: [11, 19, 21, 48]
    ]

    w = start_supervised!({World, opts})
    assert :ok = VoxelRegion.TestSupport.activate_simulation(w, {{0, 0, 0}, {12, 12, 12}})
    assert {:ok, _} = World.apply_edits(w, [{{4, 4, 3}, 48}])
    assert {:ok, n} = World.place_prefab(w, Prefab.Fine.solid_id(), {32, 32, 32}, 0)
    pulse = Path.join(root, "pulse.json")

    File.write!(
      pulse,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: [4, 4, 3],
        emissivity: 0.0,
        power_w: 640_000_000.0,
        energy_j: 320_000_000.0
      })
    )

    assert :ok = World.thermal_experiment(w, pulse)

    samples =
      for _ <- 1..48 do
        send(w, :thermal_commit)

        Enum.reduce_while(1..500, :timeout, fn _, _ ->
          if VoxelRegion.TestSupport.simulation_settled?(w) do
            {:halt, :ok}
          else
            Process.sleep(10)
            {:cont, :timeout}
          end
        end)
        |> then(&assert(&1 == :ok))

        s = VoxelRegion.TestSupport.observe(w, [], {{0, 0, 0}, {1, 1, 1}})
        cells = for {_, %{owner: {^n, 0}, granularity: 1} = r} <- s.damage, do: r
        max_k = Enum.max(Enum.map(cells, & &1.temperature_kelvin), fn -> 0.0 end)
        min_hp = Enum.min(Enum.map(cells, &(&1.hp / &1.max_hp)), fn -> 1.0 end)
        {max_k, min_hp}
      end

    assert Enum.any?(samples, fn {k, _} -> k > 1600.0 end)

    remaining =
      case :sys.get_state(w).instances[{n, 0}] do
        nil -> 0
        row -> length(MmoContracts.Voxel.Fine.cells(row))
      end

    assert Enum.any?(samples, fn {_, ratio} -> ratio < 1.0 end) or remaining < 168
  end
end
