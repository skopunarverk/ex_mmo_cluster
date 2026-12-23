defmodule VoxelRegion.MomentumMagicWiringBatch1bTest do
  @moduledoc """
  只测试：动量 × 魔法接线切片 1B（C2 / D3-A / D1-A① / C8）的最小证伪测试。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Cost, Program, Semblance, Structure}
  alias VoxelRegion.Magic.Program.{Glyph, Rule}
  alias VoxelRegion.World.Structures

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  defmodule FakeClock do
    def new(initial_us),
      do: :atomics.new(1, signed: true) |> tap(&:atomics.put(&1, 1, initial_us))

    def now(ref), do: :atomics.get(ref, 1)
  end

  setup_all do
    catalog = Catalog.load(Catalog.published_path())

    props = %{
      digest: "test-props",
      materials: %{
        1 => %{
          "max_hp_per_macro" => 100.0,
          "defense" => 10.0,
          "heat_capacity_per_macro" => 2_000_000.0,
          "thermal_conductivity" => 2.0
        }
      }
    }

    %{catalog: catalog, props: props}
  end

  defp preset!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id)) || raise("missing preset #{id}")
    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)
    quote = Cost.quote_structure(prog, catalog, @site)
    {prog, hd(prog.groups), quote}
  end

  defp minimal_world(catalog, structures, opts \\ []) do
    created_mj = Structures.stored_mj(structures)
    air_payload = %MmoContracts.Voxel.Payload{cells: :binary.copy(<<0::16>>, 66 * 66 * 66)}

    default_air =
      for x <- 0..30,
          y <- 0..10,
          z <- 0..10,
          into: %{},
          do: {{x, y, z}, VoxelRegion.RefinedSlots.empty()}

    refined = Map.merge(default_air, Keyword.get(opts, :refined_overrides, %{}))
    overlay = Keyword.get(opts, :overlay, %{})

    %{
      mechanisms: %{},
      halo: VoxelRegion.World.Halo.new([]),
      seq: Keyword.get(opts, :seq, 500),
      cv: Keyword.get(opts, :cv, 1),
      magic: catalog,
      server_clock: Keyword.get(opts, :server_clock, {MmoContracts.ServerTime, nil}),
      protection: VoxelRegion.Protection.new(),
      properties: Keyword.get(opts, :properties),
      damage: Keyword.get(opts, :damage, %{}),
      refined: refined,
      refined_owners: %{},
      macro_owners: %{},
      attachments: %{},
      attachment_regions: %{},
      aid_regions: %{},
      instances: %{},
      prefabs: %{},
      liquid_units: %{},
      overlay: overlay,
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{{0, {0, 0, 0}} => air_payload, {0, {1, 0, 0}} => air_payload},
      snapshots: MapSet.new(),
      payloads: %{},
      cache: VoxelRegion.World.Cache.new(1024 * 1024),
      pages: %{unit_damage: %{}},
      epochs: %{},
      food_receipts: %{},
      anima: %{},
      pending_casts: %{},
      climate_zones: [],
      canonical_subs: %{},
      canonical_feeds: %{},
      replica_subs: %{},
      published_contact_solids: %{},
      source: VoxelRegion.FileStore,
      source_state: %{},
      material_units_per_micro: 4096,
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: Keyword.get(opts, :commit_tick, 0),
        structures: structures,
        structure_created_mj: created_mj,
        active: false,
        elapsed_s: 0.0,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }
    |> VoxelRegion.World.Canonical.index_refined()
    |> VoxelRegion.World.Canonical.index_macro_owners()
    |> VoxelRegion.World.Canonical.index_liquid()
    |> VoxelRegion.World.Canonical.index_attachments()
  end

  defp make_entry(catalog, group, quote, id, launch, t0_us \\ 1_000_000, caster \\ 10) do
    body =
      Structures.body(
        group,
        catalog,
        %{cid: caster, controller: :player},
        launch,
        t0_us,
        {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}
      )

    s =
      Structure.new(id, group, quote, 0)
      |> Structures.bind_hinge(body, launch)

    Structures.entry(s, body, quote)
  end

  defp assert_ledger_closed(thermal) do
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    gravity_in = Map.get(thermal, :structure_gravity_work_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    rad = Map.get(thermal, :anima_radiated_mj, 0)
    leak = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    mech = Map.get(thermal, :structure_mech_work_mj, 0)
    stored = Structures.stored_mj(Map.get(thermal, :structures, %{}))

    assert created + heat_in + gravity_in == light + rad + leak + released + body + mech + stored
  end

  test "C2: 穿甲零余时不越过采样时刻前探 5ms，且有余时可命中墙后护盾与人物", %{
    catalog: catalog,
    props: props
  } do
    # 1. 构造两层相邻石墙 x=5 与 x=6（y=5, z=5）
    walls_overlay = %{{5, 5, 5} => 1, {6, 5, 5} => 1}

    {_p, rg_group, rg_quote} = preset!(catalog, "railgun_coin")
    # 赋予高初速 200 m/s 与高动能 100 kJ（足够连续穿多格石墙）
    rg_quote = %{rg_quote | kinetic_mj: 100_000_000}

    launch = %{
      origin: {2.0, 5.5, 5.5},
      velocity: {200.0, 0.0, 0.0},
      flight_s: 0.5,
      rest: {102.0, 5.5, 5.5},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    rg_entry = make_entry(catalog, rg_group, rg_quote, {10, 0}, launch, 1_000_000)

    state =
      minimal_world(
        catalog,
        %{{10, 0} => rg_entry},
        properties: props,
        overlay: walls_overlay
      )
      |> then(fn s -> %{s | refined: Map.drop(s.refined, [{5, 5, 5}, {6, 5, 5}])} |> VoxelRegion.World.Canonical.index_refined() end)

    # 1a: 当 t_hit == age（rem_dt == 0.0）时，只能击穿第 1 堵墙 x=5，绝不能用 5ms 超探提前击穿 x=6！
    t_hit = 0.015
    target5 = %{micro: {40, 44, 44}, granularity: 0, material: 1, owner: {0, 0}, incarnation: 0}

    {_after_zero, extra_zero} =
      Structures.pierce_terrain(state, {10, 0}, t_hit, {4.95, 5.5, 5.5}, target5, t_hit, 1_015_000)

    dead_cells_zero = Enum.map(extra_zero._voxel_damage.dead, &VoxelRegion.Damage.macro/1)
    assert dead_cells_zero == [{5, 5, 5}]

    # 1b: 墙 x=5 后紧跟一个存活护盾在 x=8.0，本拍有 0.05s（余时 0.035s，可飞 7 m）：穿墙后必须命中墙后护盾而不是穿隧！
    {_ps, shield_group, shield_quote} = preset!(catalog, "contact_shield")

    shield_launch = %{
      origin: {8.0, 5.5, 5.5},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {8.0, 5.5, 5.5},
      contact: nil,
      direction: {-1.0, 0.0, 0.0}
    }

    shield_entry = make_entry(catalog, shield_group, shield_quote, {11, 0}, shield_launch, 1_000_000, 20)
    # 去掉 x=6 石墙，让护盾立在 x=8.0 挡路
    state_shield =
      minimal_world(
        catalog,
        %{{10, 0} => rg_entry, {11, 0} => shield_entry},
        properties: props,
        overlay: %{{5, 5, 5} => 1}
      )
      |> then(fn s -> %{s | refined: Map.drop(s.refined, [{5, 5, 5}])} |> VoxelRegion.World.Canonical.index_refined() end)

    # 护盾承受上限设为极大，确保阻停轨道炮
    state_shield =
      put_in(state_shield.thermal.structures[{11, 0}].structure.contact_layer.load_cap_mj, 500_000_000)

    {after_shield, extra_shield} =
      Structures.pierce_terrain(state_shield, {10, 0}, t_hit, {4.95, 5.5, 5.5}, target5, 0.05, 1_050_000)

    # 轨道炮必须被墙后护盾拦截并消耗护盾载荷，而不是穿隧越过 x=8.0
    assert after_shield.thermal.structures[{11, 0}].structure.contact_layer.absorbed_mj > 0
    assert Map.has_key?(extra_shield.structures, {10, 0})
    assert extra_shield.structures[{10, 0}].live != 1
  end

  test "D3-A: 高速 :conduct 电磁炮击溃薄护盾后扣除破盾功并按剩余动能继续贯通", %{
    catalog: catalog,
    props: props
  } do
    {_p, rg_group, rg_quote} = preset!(catalog, "railgun_coin")
    # 赋予 100 kJ 动能、200 m/s
    rg_quote = %{rg_quote | kinetic_mj: 100_000_000}

    rg_launch = %{
      origin: {2.0, 5.5, 5.5},
      velocity: {200.0, 0.0, 0.0},
      flight_s: 0.5,
      rest: {102.0, 5.5, 5.5},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    rg_entry = make_entry(catalog, rg_group, rg_quote, {20, 0}, rg_launch, 1_000_000)

    {_ps, shield_group, shield_quote} = preset!(catalog, "contact_shield")

    shield_launch = %{
      origin: {5.0, 5.5, 5.5},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {5.0, 5.5, 5.5},
      contact: nil,
      direction: {-1.0, 0.0, 0.0}
    }

    # 薄护盾承载上限 10 kJ，远小于 100 kJ 轨道炮
    shield_entry = make_entry(catalog, shield_group, shield_quote, {21, 0}, shield_launch, 1_000_000, 20)
    shield_entry = put_in(shield_entry.structure.contact_layer.load_cap_mj, 10_000_000)

    state =
      minimal_world(
        catalog,
        %{{20, 0} => rg_entry, {21, 0} => shield_entry},
        properties: props
      )

    # 通过统一贯通入口击中薄护盾（t_hit = 0.015, age = 0.05）
    {after_state, extra} =
      Structures.pierce_structure(
        state,
        {20, 0},
        {21, 0},
        0.015,
        {4.9, 5.5, 5.5},
        {-1.0, 0.0, 0.0},
        0.05,
        %{actor: nil, hit: nil, sampled_us: 1_050_000}
      )

    # 护盾必须崩解移出，而轨道炮扣除破盾功后仍处于飞行态（live=1）继续前进！
    refute Map.has_key?(after_state.thermal.structures, {21, 0})
    assert Map.has_key?(after_state.thermal.structures, {20, 0})
    survivor = after_state.thermal.structures[{20, 0}]
    assert survivor.body.flight != nil
    assert survivor.structure.kinetic_mj > 0
    assert survivor.structure.kinetic_mj < 100_000_000
    assert extra.structures[{20, 0}].live == 1
    assert extra.structures[{21, 0}].live == 4
    assert_ledger_closed(after_state.thermal)

    # D3-A (#03): 已有扰乱欠账 500_000 微单位、承载 10_000_000 mJ 的护盾，Structure.break_load_mj
    # 必须与 apply_contact_load 共用同一微单位取整与严格小于判定，绝不把未击溃护盾当成已击溃！
    debt_shield = %{shield_entry.structure | debt_micro: 500_000}
    {:ok, exact_break_mj} = Structure.break_load_mj(debt_shield, catalog)
    {s_exact, out_exact} = Structure.apply_contact_load(debt_shield, exact_break_mj, catalog)
    assert s_exact.status != :running
    assert out_exact.metrics.collapsed == true

    if exact_break_mj > 1 do
      {s_minus1, out_minus1} = Structure.apply_contact_load(debt_shield, exact_break_mj - 1, catalog)
      assert s_minus1.status == :running
      assert out_minus1.metrics.collapsed == false
    end
  end

  test "C2 (#04) & C3 (#05): 穿盾降速后余程扫掠全体候选命中下落目标，且零时击穿后线上记录保持 :flying 与 contact=nil", %{
    catalog: catalog,
    props: props
  } do
    # 1. C2 (#04): 200 m/s 水平发射，击穿薄盾降速至 ~25 m/s 后新抛物线下落更多，命中原直线弹道漏掉的低处角色！
    {_p, rg_group, rg_quote} = preset!(catalog, "railgun_coin")
    # 100 g 弹丸在 200 m/s 时动能 = 0.5 * 0.1 * 40000 = 2_000 J = 2_000_000 mJ
    rg_shape = hd(rg_group.shape)
    rg_group = %{rg_group | shape: [%{rg_shape | params: Map.put(rg_shape.params, "mass_g", 100)}]}
    rg_quote = %{rg_quote | kinetic_mj: 2_000_000}

    rg_launch = %{
      origin: {0.0, 5.0, 5.0},
      velocity: {200.0, 0.0, 0.0},
      flight_s: 0.5,
      rest: {100.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    rg_entry = make_entry(catalog, rg_group, rg_quote, {22, 0}, rg_launch, 1_000_000)
    rg_entry = put_in(rg_entry.body.mass_g, 100)

    {_ps, sh_group, sh_quote} = preset!(catalog, "contact_shield")
    sh_launch = %{origin: {2.0, 5.0, 5.0}, velocity: {0.0, 0.0, 0.0}, flight_s: 0.0, rest: {2.0, 5.0, 5.0}, contact: nil, direction: {-1.0, 0.0, 0.0}}
    sh_entry = make_entry(catalog, sh_group, sh_quote, {23, 0}, sh_launch, 1_000_000, 20)
    # 破盾功 1_968_750 mJ → 剩 31_250 mJ → v_rem = sqrt(2 * 31.25 / 0.1) = 25.0 m/s
    sh_entry = put_in(sh_entry.structure.contact_layer.load_cap_mj, 1_968_750)

    # 角色在 x=3.0，膨胀后胶囊顶（y + half_height + proj_r）略低于原弹道高度，但被降速后下坠的新抛物线击中！
    proj_r = rg_entry.body.half |> Tuple.to_list() |> Enum.max()

    low_target = %{
      id: 201,
      identity: %{scene_id: 1, session_epoch: 1},
      life_generation: 1,
      position: {3.0, 5.0 - 0.007 - 0.9 - proj_r, 5.0},
      velocity: {0.0, 0.0, 0.0},
      tissue_k: 310.0,
      tissue_c_j_per_k: 2000.0,
      profile: %{mass_kg: 74.4, radius: 0.35, half_height: 0.9}
    }

    low_target = Map.merge(low_target,%{valid_from_us: 1_000_000,trajectory: [{1_000_000,1_060_000,low_target.position,low_target.position}]})
    state = minimal_world(catalog, %{{22, 0} => rg_entry, {23, 0} => sh_entry}, properties: props)

    {after_pierce, _extra} =
      Structures.pierce_structure(
        state,
        {22, 0},
        {23, 0},
        0.01,
        {2.0, 4.9995, 5.0},
        {-1.0, 0.0, 0.0},
        0.06,
        %{actor: %{cid: 10, identity: nil, life_generation: 1, position: {0.0, 5.0, 5.0}}, hit: nil, candidates: [low_target], sampled_us: 1_060_000, pose_now_us: 1_060_000}
      )

    # 降速后必须命中低处候选角色并冻结交付（即便原弹道 hit 为 nil）！
    assert Map.has_key?(after_pierce.thermal.structures[{22, 0}], :delivery)
    assert after_pierce.thermal.structures[{22, 0}].delivery.target.id == 201

    # 2. C3 (#05): 贴墙零时击穿（t_hit == 0, rem_dt == 0, 初始 contact != nil 且 wire 无 :flying）后，
    #    续飞条目必须清掉 contact 并点亮线上 :flying！
    zero_entry =
      make_entry(catalog, rg_group, %{rg_quote | kinetic_mj: 100_000_000}, {24, 0}, rg_launch, 1_000_000)
      |> then(fn e ->
        %{
          e
          | body: %{e.body | contact: %{micro: {40, 44, 44}, granularity: 0}, flight: %{age_s: 0.0, source: nil}},
            wire: %{e.wire | status: e.wire.status -- [:flying]}
        }
      end)

    state_zero =
      minimal_world(catalog, %{{24, 0} => zero_entry}, properties: props, overlay: %{{5, 5, 5} => 1})
      |> then(fn s -> %{s | refined: Map.drop(s.refined, [{5, 5, 5}])} |> VoxelRegion.World.Canonical.index_refined() end)

    target5 = %{micro: {40, 44, 44}, granularity: 0, material: 1, owner: {0, 0}, incarnation: 0}

    {after_zero, extra_zero} =
      Structures.pierce_terrain(state_zero, {24, 0}, 0.0, {4.95, 5.5, 5.5}, target5, 0.0, 1_000_000)

    assert after_zero.thermal.structures[{24, 0}].body.contact == nil
    assert :flying in after_zero.thermal.structures[{24, 0}].wire.status
    assert :flying in extra_zero.structures[{24, 0}].status
  end

  test "D1-A①: 工坊轨道炮 spawn_railgun_launches 携带 :world 人物采样源", %{catalog: catalog} do
    state = minimal_world(catalog, %{})

    launch = %{
      armature: %{material: 4, micro: {16, 16, 16}},
      origin: {2.0, 2.0, 2.0},
      direction: {1.0, 0.0, 0.0},
      speed_mps: 150.0,
      mass_g: 500,
      kinetic_mj: 5_625_000,
      current_a: 1500.0,
      rail_length_m: 3.0,
      total_cost_mj: 6_000_000,
      arc_loss_mj: 375_000
    }

    {after_state, _extra} = Structures.spawn_railgun_launches(state, [launch], 1)
    [{_id, entry}] = Map.to_list(after_state.thermal.structures)
    assert %{kind: :world, cid: 0, identity: nil} = entry.body.flight.source
  end

  test "C8b: 取消冲量重投 {:ok, {:cancelled, :target_revived}} 必须判定为未接纳 (accepted=false)", %{
    catalog: catalog
  } do
    {_p, group, quote} = preset!(catalog, "fireball")

    launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {15.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {17.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, quote, {30, 0}, launch, 1_000_000)
    state = minimal_world(catalog, %{{30, 0} => entry})

    hit = %{
      actor: %{cid: 10, identity: nil, life_generation: 1, position: {2.0, 5.0, 5.0}},
      target: %{
        id: 20,
        identity: %{scene_id: 1, session_epoch: 1},
        life_generation: 2,
        position: {5.0, 5.0, 5.0},
        velocity: {0.0, 0.0, 0.0},
        tissue_k: 310.0,
        tissue_c_j_per_k: 2000.0,
        profile: %{mass_kg: 74.4, radius: 0.35, half_height: 0.9}
      },
      impact_time_us: 1_200_000,
      sampled_us: 1_200_000
    }

    {frozen_state, _} = Structures.hit_body(state, {30, 0}, 0.2, {5.0, 5.0, 5.0}, hit)

    {delivered_state, _extra, accepted} =
      Structures.deliver(frozen_state, {30, 0}, {:ok, {:cancelled, :target_revived}})

    assert accepted == false
    assert Map.get(delivered_state.thermal, :structure_body_mj, 0) == 0
  end

  test "C8e: hit_body 先执行早于 resp.release 的 resp.adjust，且支持冻结备份分支的 resp.release 在 deliver 正确回放", %{
    catalog: catalog
  } do
    {_p, fb_group, fb_quote} = preset!(catalog, "fireball")
    glow_resp = %Glyph{index: 64, id: "resp.adjust", params: %{"knob_id" => "glow.power", "value_raw" => 100}}
    release_resp = %Glyph{index: 70, id: "resp.release", params: %{"mode" => "scatter"}}

    # 规则 1：contact.hit 触发 resp.adjust（早于释放）
    rule1 = %Rule{
      priority: 1,
      readings: [
        %Glyph{index: 42, id: "cond.read", params: %{"signal_id" => "contact.hit", "op" => "trigger", "threshold_raw" => 0}}
      ],
      responses: [glow_resp]
    }

    # 规则 2：主条件未满足（load.ratio > 极大值），走 backup: :unmet 分支触发 resp.release
    rule2 = %Rule{
      priority: 2,
      readings: [
        %Glyph{index: 42, id: "cond.read", params: %{"signal_id" => "load.ratio", "op" => "gt", "threshold_raw" => 999_999}}
      ],
      responses: [],
      backup: :unmet,
      backup_response: release_resp
    }

    group = %{fb_group | rules: [rule1, rule2]}

    launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {15.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {17.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, fb_quote, {32, 0}, launch, 1_000_000)
    entry = put_in(entry.structure.glow_capable, true)
    state = minimal_world(catalog, %{{32, 0} => entry})

    hit = %{
      actor: %{cid: 10, identity: nil, life_generation: 1, position: {2.0, 5.0, 5.0}},
      target: %{
        id: 20,
        identity: %{scene_id: 1, session_epoch: 1},
        life_generation: 2,
        position: {5.0, 5.0, 5.0},
        velocity: {0.0, 0.0, 0.0},
        tissue_k: 310.0,
        tissue_c_j_per_k: 2000.0,
        profile: %{mass_kg: 74.4, radius: 0.35, half_height: 0.9}
      },
      impact_time_us: 1_200_000,
      sampled_us: 1_200_000
    }

    {frozen_state, _} = Structures.hit_body(state, {32, 0}, 0.2, {5.0, 5.0, 5.0}, hit)
    frozen_entry = frozen_state.thermal.structures[{32, 0}]

    # 1. rule1 的 resp.adjust 已生效（glow_w 已被调高），且冻结交付锁定 rule2（0-based 下标 1）的 :unmet 备份释放分支
    assert frozen_entry.structure.glow_w == 100
    assert frozen_entry.delivery.release_rule == 1
    assert frozen_entry.delivery.release_outcome == :unmet

    # 2. deliver 时按冻结的 release_rule + release_outcome 正确释放而不丢失释放分支，且账目闭合
    {delivered_state, _extra, accepted} =
      Structures.deliver(frozen_state, {32, 0}, {:ok, %{apply_tick: 1}})

    assert accepted == true
    assert_ledger_closed(delivered_state.thermal)

    # 3. C8 (#01): 规则 0 为 cond.contact -> resp.split，规则 1 为 cond.contact -> resp.release 时，
    #    命中人物按执行顺序先触发分裂（不崩溃、生成碎片、无冻结交付）！
    {_ps, split_group, _qs} = preset!(catalog, "split_burst")
    split_resp = split_group.rules |> hd() |> Map.fetch!(:responses) |> Enum.find(&(&1.id == "resp.split"))
    contact_glyph = %Glyph{index: 40, id: "cond.contact", params: %{}}
    split_rule = %Rule{priority: 1, readings: [contact_glyph], responses: [split_resp]}
    rel_rule = %Rule{priority: 2, readings: [contact_glyph], responses: [release_resp]}
    sr_group = %{fb_group | rules: [split_rule, rel_rule]}
    sr_entry = make_entry(catalog, sr_group, fb_quote, {33, 0}, launch, 1_000_000)
    sr_state = minimal_world(catalog, %{{33, 0} => sr_entry})

    {after_sr, sr_extra} = Structures.hit_body(sr_state, {33, 0}, 0.2, {5.0, 5.0, 5.0}, hit)
    refute Map.has_key?(after_sr.thermal.structures, {33, 0})
    assert Map.has_key?(after_sr.thermal.structures, {33, 1})
    assert Map.has_key?(after_sr.thermal.structures, {33, 2})
    assert Map.has_key?(sr_extra.structures, {33, 1})
    assert_ledger_closed(after_sr.thermal)
  end

  test "C8c: 黏滞场按弦段相交时长阻尼（穿出终点仍减速）且按热拍累积 mJ 计入反噬", %{
    catalog: catalog
  } do
    {_pf, field_group, field_quote} = preset!(catalog, "viscous_field")

    field_launch = %{
      origin: {5.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {5.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    field_entry = make_entry(catalog, field_group, field_quote, {40, 0}, field_launch, 1_000_000)
    # 设一个窄黏滞场（半宽 0.5 m，覆盖 X ∈ [4.5, 5.5]）
    field_entry = put_in(field_entry.body.half, {0.5, 1.0, 1.0})

    {_pb, proj_group, proj_quote} = preset!(catalog, "kinetic_boulder")

    # 弹丸从 x=2.0 以 100 m/s 飞 0.05 s → 终点 x=7.0（已穿出场外！但弦段穿过整个 [4.5, 5.5] 耗时 0.01 s）
    proj_launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {100.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {102.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    proj_quote = %{proj_quote | kinetic_mj: 5_000_000}
    proj_entry = make_entry(catalog, proj_group, proj_quote, {41, 0}, proj_launch, 1_000_000, 11)

    state = minimal_world(catalog, %{{40, 0} => field_entry, {41, 0} => proj_entry})

    {after_state, _extra, damped?} =
      Structures.apply_viscous_damping(state, {41, 0}, 0.05, 0.05, 1_050_000)

    assert damped? == true
    assert after_state.thermal.structures[{41, 0}].structure.kinetic_mj < 5_000_000
    # 空气格无权威热节点时不得伪造缺 material 的热源，耗散热归入辐射账且账目闭合
    assert after_state.thermal.sources == %{}
    assert_ledger_closed(after_state.thermal)
    # 按热拍 0.5 s 平均功率记入 :mech_dissipation_w（含重力功流入，不按小 dt_s 放大 10 倍）
    gravity_in = Map.get(after_state.thermal, :structure_gravity_work_mj, 0)
    dissipated_mj = 5_000_000 + gravity_in - after_state.thermal.structures[{41, 0}].structure.kinetic_mj
    expected_w = dissipated_mj / 1000.0 / 0.5
    assert_in_delta Map.get(after_state.thermal, :mech_dissipation_w, %{})[{40, 0}], expected_w, 1.0e-3

    # C8 (#10): 同一空间两处完全重合的调速场（k=2.0 与 k=0.5）按乘积合成 k_prod = 1.0，不得误触发阻尼！
    field_2x = %{field_entry | structure: %{field_entry.structure | rate_mods: %{mech_dissipation: 20_000}}}

    field_half = %{
      field_entry
      | structure: %{field_entry.structure | id: {42, 0}, rate_mods: %{mech_dissipation: 5_000}}
    }

    state_cancel =
      minimal_world(catalog, %{{40, 0} => field_2x, {42, 0} => field_half, {41, 0} => proj_entry})

    {_after_cancel, _extra_c, damped_cancel?} =
      Structures.apply_viscous_damping(state_cancel, {41, 0}, 0.05, 0.05, 1_050_000)

    assert damped_cancel? == false
  end

  test "C8d: 缺席 contact_pressure 不把边沿读数覆写为 0；多角色载荷逐人算撞击能再求和", %{
    catalog: catalog
  } do
    # 1. contact.pressure 边沿测试：先在压力 500 N 下触发上升沿（last_holds=true），再收到缺席 contact_pressure 的接触事件，
    #    后续热拍若压力维持 500 N 不应因中途被写 0 而二次误触发！
    {_ps, shield_group, shield_quote} = preset!(catalog, "contact_shield")
    glow_resp = %Glyph{index: 64, id: "resp.adjust", params: %{"knob_id" => "glow.power", "value_raw" => 100}}

    pressure_rule = %Rule{
      priority: 1,
      readings: [
        %Glyph{
          index: 42,
          id: "cond.read",
          params: %{"signal_id" => "contact.pressure", "op" => "rise", "threshold_raw" => 200}
        }
      ],
      responses: [glow_resp]
    }

    shield_group = %{shield_group | rules: [pressure_rule]}
    s0 = Structure.new({50, 0}, shield_group, shield_quote, 0)
    # 拍 1：压力 100 N (below -> last_holds = false)
    {s1, t1} = Structure.evaluate_rules(s0, %{contact: false, contact_pressure: 100}, 1, catalog)
    assert t1 == []
    # 拍 2：压力 500 N (rise -> triggers! last_holds = true)
    {s2, t2} = Structure.evaluate_rules(s1, %{contact: false, contact_pressure: 500}, 2, catalog)
    assert length(t2) == 1
    # 拍 3：弹体受击求值（不带 :contact_pressure 键）
    {s3, _t3} = Structure.evaluate_rules(s2, %{contact: false, contact_hit: true}, 3, catalog)
    # 拍 4：压力仍是 500 N，不得把拍 3 误当作压力跌到 0 从而在拍 4 再次触发上升沿！
    {_s4, t4} = Structure.evaluate_rules(s3, %{contact: false, contact_pressure: 500}, 4, catalog)
    assert t4 == []

    # 2. 多人撞击载荷逐人算能：角色 A 静站/轻推 (impulse=100, approach=0.5 < 1.5)，角色 B 撞击 (impulse=10, approach=4.0)
    #    旧实现会错算 0.5 * (100+10) * 4.0 * 1000 = 220_000 mJ；正确应仅计角色 B：0.5 * 10 * 4.0 * 1000 = 20_000 mJ！
    {_p, sh_group, sh_quote} = preset!(catalog, "contact_shield")

    sh_launch = %{
      origin: {5.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {5.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    sh_entry = make_entry(catalog, sh_group, sh_quote, {51, 0}, sh_launch)
    state = minimal_world(catalog, %{{51, 0} => sh_entry})

    {state, true} =
      Structures.record_contact_load(state, 1, %{
        {51, 0} => %{impulse_ns: 100.0, support_ticks: 10, max_approach_mps: 0.5, hit_count: 0, weight_n: 730.0, work_mj: 0}
      })

    {state, true} =
      Structures.record_contact_load(state, 2, %{
        {51, 0} => %{impulse_ns: 10.0, support_ticks: 0, max_approach_mps: 4.0, hit_count: 1, weight_n: 730.0, work_mj: 0}
      })

    {after_tick, _} = Structures.tick(state, 1, %{}, %{})
    assert after_tick.thermal.structures[{51, 0}].structure.contact_layer.absorbed_mj == 20_000
  end

  test "C8f: 带质量投射物下落命中地形时按高度差补齐重力功 W_g 且整数账目闭合", %{
    catalog: catalog
  } do
    {_p, group, quote} = preset!(catalog, "kinetic_boulder")
    # 1 kg 投射物从 y=10.0 水平抛射，初动能 50 J (50_000 mJ)，落到 y=5.0（下落 5 m，W_g ≈ 1 * 9.81 * 5 = 49.05 J = 49_050 mJ）
    quote = %{quote | kinetic_mj: 50_000}

    launch = %{
      origin: {2.0, 10.0, 5.0},
      velocity: {10.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {12.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, quote, {60, 0}, launch)
    # 明确质量为 1000 g
    entry = put_in(entry.body.mass_g, 1000)
    state = minimal_world(catalog, %{{60, 0} => entry})

    target = %{micro: {96, 40, 40}, granularity: 0, material: 1, owner: {0, 0}, incarnation: 0}
    {landed, _extra} = Structures.land(state, {60, 0}, 1.0, {12.0, 5.0, 5.0}, target)

    # 下落 5 m，重力对弹体做正功约 49_050 mJ（严格按弹道中心 traj_pos 计算，不吃外移半尺寸，且零时命中为 0）
    traj_y = elem(Semblance.position(launch.origin, launch.velocity, 1.0, false), 1)
    expected_g_mj = round(1000 * Semblance.gravity() * (10.0 - traj_y))
    assert Map.get(landed.thermal, :structure_gravity_work_mj, 0) == expected_g_mj
    assert_in_delta Map.get(landed.thermal, :semblance_gravity_work_j, 0.0), expected_g_mj / 1000.0, 0.01
    assert_ledger_closed(landed.thermal)

    # C8 (#08): 零时贴墙落地即使推出落点 y 偏移 0.5 m，重力功也必须为 0
    {landed_zero, _} = Structures.land(state, {60, 0}, 0.0, {2.0, 10.5, 5.0}, target, 1_000_000)
    assert Map.get(landed_zero.thermal, :structure_gravity_work_mj, 0) == 0
    assert_ledger_closed(landed_zero.thermal)
  end
end
