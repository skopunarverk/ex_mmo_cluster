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
    # 447 kJ 火球（R ≈ 3.825 m）爆心应力约 334.2 HP/m³，石头在 d=0.5 m 必破、d=1.2 m 不破
    e_j = 447_000.0
    r_m = VoxelRegion.World.Bursts.radius_m(447_000_000)
    assert DamageDistribution.blast_stress(0.0, r_m, e_j) > 330.0
    assert DamageDistribution.blast_cell_damage(stone, 0.5, r_m, e_j, 1.0) >= stone["max_hp_per_macro"]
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

    # 保护区测试：保护宏格 {2,2,2} 时，外部宏格 {3,2,2} 照常受爆破破坏，保护区内 0 损伤
    s_prot = put_refined_prefab(base_state(props), {3, 0}, [{{16, 16, 16}, 11}, {{24, 16, 16}, 11}], true)
    prot = Protection.apply(s_prot.protection, %{{1, 0} => %{holder: {:character, 9999}, min: {2, 2}, max: {2, 2}}})
    s_prot = %{s_prot | protection: prot}
    res_prot = DamageDistribution.blast_targets(s_prot, {:character, 1001}, {2.5, 2.0, 2.0}, r_m, e_j)
    dead_coords = Enum.map(res_prot.dead_micros, & &1.micro)
    refute {16, 16, 16} in dead_coords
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
end
