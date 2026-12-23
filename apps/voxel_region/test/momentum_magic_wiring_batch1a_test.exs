defmodule VoxelRegion.MomentumMagicWiringBatch1aTest do
  @moduledoc """
  只测试：动量 × 魔法接线切片 1A（C1 / C3 / C4 / C6 / C7）的最小证伪测试。
  - C1: 穿甲续飞结构带 `:launch_origin` 经 `persisted_thermal/1` + `restore/1` 正常冷恢复。
  - C3: 投掷 `cpl.contact` 结构落地后进入 `contact_solids/1`；投掷 `geo.hinge` 落地后按实际落点重绑枢轴；贴墙零时有初速结构不绕过接触结算。
  - C4: 受击护盾触发 `resp.split` 正常生成碎片，且非 `ends_on_contact` 结构不产出非法 `live=2`。
  - C6: 飞行中 `resp.split` 拆分出的碎片继承父体当前速度与 `flight` 状态，不悬停带幽灵 `kinetic_mj`。
  - C7: `contact_targets/2` 过滤飞行中结构；旋转门在 `raycast_structure` 用局部反旋转 OBB 求交；运动门受击崩解与 `act.adjust` 释放按实时 `now_us` 位姿计算爆心。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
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

    def set(ref, us), do: :atomics.put(ref, 1, us)
    def now(ref), do: :atomics.get(ref, 1)
  end

  setup_all do
    catalog = Catalog.load(Catalog.published_path())
    %{catalog: catalog}
  end

  defp preset!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id)) || raise("missing preset #{id}")
    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)
    quote = Cost.quote_structure(prog, catalog, @site)
    {prog, hd(prog.groups), quote}
  end

  defp minimal_world(catalog, structures, opts \\ []) do
    created_mj = Structures.stored_mj(structures)

    default_air =
      for x <- 0..20,
          y <- 0..10,
          z <- 0..20,
          into: %{},
          do: {{x, y, z}, VoxelRegion.RefinedSlots.empty()}

    %{
      seq: Keyword.get(opts, :seq, 500),
      cv: Keyword.get(opts, :cv, 1),
      magic: catalog,
      server_clock: Keyword.get(opts, :server_clock, {MmoContracts.ServerTime, nil}),
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: Keyword.get(opts, :refined, default_air),
      refined_owners: %{},
      macro_owners: %{},
      attachments: %{},
      attachment_regions: %{},
      aid_regions: %{},
      instances: %{},
      prefabs: %{},
      liquid_units: %{},
      overlay: %{},
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{},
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
      halo: VoxelRegion.World.Halo.new([]),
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

  test "C1: 穿甲续飞结构带 :launch_origin 落盘后可正常冷恢复", %{catalog: catalog} do
    {_prog, group, quote} = preset!(catalog, "kinetic_boulder")

    launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {50.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {52.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, quote, {10, 0}, launch)
    pierced_entry = put_in(entry.body[:launch_origin], {0.5, 5.0, 5.0})
    state = minimal_world(catalog, %{{10, 0} => pierced_entry})

    persisted = %{state | thermal: Structures.persisted_thermal(state.thermal)}
    restored = Structures.restore(persisted)

    assert restored.thermal.structures[{10, 0}].body.launch_origin == {0.5, 5.0, 5.0}
  end

  test "C3a & C3c: 投掷承力结构落地后进入 contact_solids，且投掷铰链按实际落点重绑枢轴", %{
    catalog: catalog
  } do
    {_prog, group, quote} = preset!(catalog, "hinge_pusher")

    launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {10.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {12.0, 1.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, quote, {20, 0}, launch, 1_000_000)
    state = minimal_world(catalog, %{{20, 0} => entry})
    assert Structures.contact_solids(state) == []

    target = %{micro: {48, 32, 40}, granularity: 0, material: 1, owner: {0, 0}, incarnation: 0}
    {landed_state, _extra} = Structures.land(state, {20, 0}, 0.4, {6.0, 4.5, 5.0}, target)

    # C3a: 落地后必须进入 contact_solids，即便 body.velocity 保留了初速
    assert [solid] = Structures.contact_solids(landed_state)
    assert {solid.seq, solid.n} == {20, 0}
    # C3c: 铰链枢轴必须重绑到实际落点 {6.0, 4.5, 5.0}，而非出生预测 {12.0, 1.0, 5.0}
    assert Structures.position(landed_state.thermal.structures[{20, 0}], 1_000_000) == {6.0, 4.5, 5.0}

    # C3 (#06): 飞行期间已调角（target_cdeg=9000）的铰链落地后，angle0 统一归 0、重算行程时长，
    # 落地瞬间 World 位姿与 SolidCollider 位姿一致从实际落点起步（不再分叉）。
    mid_adjusted_entry =
      update_in(entry.structure.hinge, fn h -> %{h | angle0_cdeg: 0.0, target_cdeg: 9000.0} end)

    state_adj = minimal_world(catalog, %{{21, 0} => put_in(mid_adjusted_entry.structure.id, {21, 0})})
    {landed_adj, _} = Structures.land(state_adj, {21, 0}, 0.4, {6.0, 4.5, 5.0}, target, 2_000_000)
    hinge_after = landed_adj.thermal.structures[{21, 0}].structure.hinge
    assert hinge_after.angle0_cdeg == 0.0
    assert hinge_after.target_cdeg == 9000.0
    assert hinge_after.t1_us > hinge_after.t0_us
    assert Structures.position(landed_adj.thermal.structures[{21, 0}], 2_000_000) == {6.0, 4.5, 5.0}

    # C3b: 贴墙零时有初速结构（flight_s == 0.0, velocity != 0, contact == nil）必须保持 flying=true 交由后续接触结算
    zero_launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {10.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {2.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    zero_body =
      Structures.body(
        group,
        catalog,
        %{cid: 10, controller: :player},
        zero_launch,
        1_000_000,
        {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}
      )

    assert zero_body.flight != nil
  end

  test "C4: 受击护盾触发 resp.split 正常产出碎片，且非 ends_on_contact 不产出非法 live=2", %{
    catalog: catalog
  } do
    {_p1, shield_group, shield_quote} = preset!(catalog, "contact_shield")
    {_ps, split_group, _qs} = preset!(catalog, "split_burst")
    split_resp = split_group.rules |> hd() |> Map.fetch!(:responses) |> Enum.find(&(&1.id == "resp.split"))

    hit_split_rule = %Rule{
      priority: 1,
      readings: [
        %Glyph{
          index: 42,
          id: "cond.read",
          params: %{"signal_id" => "contact.hit", "op" => "trigger", "threshold_raw" => 0}
        }
      ],
      responses: [split_resp]
    }

    shield_group = %{shield_group | rules: [hit_split_rule]}

    shield_launch = %{
      origin: {10.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {10.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    shield_entry = make_entry(catalog, shield_group, shield_quote, {30, 0}, shield_launch)
    refute shield_entry.body.ends_on_contact

    {_p2, proj_group, proj_quote} = preset!(catalog, "kinetic_boulder")

    proj_launch = %{
      origin: {5.0, 5.0, 5.0},
      velocity: {10.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {15.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    proj_entry = make_entry(catalog, proj_group, proj_quote, {31, 0}, proj_launch, 1_000_000, 11)

    state = minimal_world(catalog, %{{30, 0} => shield_entry, {31, 0} => proj_entry})

    {after_state, extra} =
      Structures.hit_structure(state, {31, 0}, {30, 0}, 0.4, {9.25, 5.0, 5.0}, {-1.0, 0.0, 0.0})

    # 护盾分裂必须生成碎片并写入 state 与 extra.structures
    assert Map.has_key?(after_state.thermal.structures, {30, 1})
    assert Map.has_key?(after_state.thermal.structures, {30, 2})
    assert Map.has_key?(extra.structures, {30, 1})
    assert Map.has_key?(extra.structures, {30, 2})

    # 护盾自身记录必须能通过 Codec 编码（不能出现 ends_on_contact=false 却 live=2）
    assert extra.structures[{30, 0}].live != 2
    assert is_binary(Codec.encode_structures(extra.structures))
  end

  test "C6: 飞行中定时 resp.split 产生的子碎片继承父体速度与飞行态，不悬停带幽灵动能", %{
    catalog: catalog
  } do
    {_prog, group, quote} = preset!(catalog, "split_burst")
    # 设定为 1 拍后分裂，赋予有质量弹道与动能
    rule0 = hd(group.rules)

    fast_rule = %{
      rule0
      | readings: [
          %Glyph{index: 35, id: "cond.timer", params: %{"duration_cs" => 50, "from" => nil}}
        ]
    }
    shape0 = hd(group.shape)
    heavy_shape = %{shape0 | params: Map.put(shape0.params, "mass_g", 1000)}
    group = %{group | shape: [heavy_shape], rules: [fast_rule]}
    quote = %{quote | kinetic_mj: 200_000}

    launch = %{
      origin: {2.0, 8.0, 5.0},
      velocity: {20.0, 0.0, 0.0},
      flight_s: 2.0,
      rest: {42.0, 2.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    entry = make_entry(catalog, group, quote, {40, 0}, launch, 1_000_000)
    assert entry.structure.kinetic_mj == 200_000
    assert entry.body.flight != nil

    state = minimal_world(catalog, %{{40, 0} => entry})
    # C6 / C8 (#07): 推进到非零飞行年龄 0.5 s（下落 Δy ≈ 1.226 m）再定时分裂，
    # 子体合计动能必须等于父体结清重力功后的真实瞬时动能，整账闭合。
    state = Structures.advance(state, {40, 0}, 0.5)
    {after_state, _extra} = Structures.tick(state, 1, %{}, %{})

    frag1 = Map.fetch!(after_state.thermal.structures, {40, 1})
    frag2 = Map.fetch!(after_state.thermal.structures, {40, 2})
    frag3 = Map.fetch!(after_state.thermal.structures, {40, 3})

    assert frag1.structure.kinetic_mj > 0
    assert frag1.body.flight != nil
    assert frag2.body.flight != nil
    assert frag3.body.flight != nil
    assert elem(frag1.body.velocity, 0) == 20.0
    assert elem(frag1.body.velocity, 1) < -4.0
    assert :flying in frag1.wire.status
    gravity_in = Map.get(after_state.thermal, :structure_gravity_work_mj, 0)
    assert gravity_in > 10_000
    assert frag1.structure.kinetic_mj + frag2.structure.kinetic_mj + frag3.structure.kinetic_mj == 200_000 + gravity_in
  end

  test "C7: contact_targets 过滤飞行盾，旋转门 raycast 使用局部反旋转 OBB，且运动门释放取实时位姿", %{
    catalog: catalog
  } do
    clock = FakeClock.new(1_000_000)

    # 1. 飞行中的 cpl.contact 结构不应出现在 contact_targets 中
    {_p1, shield_group, shield_quote} = preset!(catalog, "contact_shield")

    fly_launch = %{
      origin: {2.0, 5.0, 5.0},
      velocity: {15.0, 0.0, 0.0},
      flight_s: 1.0,
      rest: {17.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    fly_entry = make_entry(catalog, shield_group, shield_quote, {50, 0}, fly_launch, 1_000_000)
    state_fly = minimal_world(catalog, %{{50, 0} => fly_entry}, server_clock: {FakeClock, clock})
    assert Structures.contact_targets(state_fly, {99, 0}) == []

    # 2. 旋转门（长宽薄门板）：旋转 90° 后，raycast_structure 应对旋转后姿态求交而非未旋转 AABB
    {_p2, door_group, door_quote} = preset!(catalog, "hinge_pusher")

    door_launch = %{
      origin: {10.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {10.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    door_entry = make_entry(catalog, door_group, door_quote, {51, 0}, door_launch, 1_000_000, 10)
    rotated_h = %{door_entry.structure.hinge | angle0_cdeg: 9000.0, target_cdeg: 9000.0, t0_us: 1_000_000, t1_us: 1_000_000}
    door_entry = put_in(door_entry.structure.hinge, rotated_h)
    center_90 = Structures.position(door_entry, 1_000_000)
    {cx, cy, cz} = center_90
    {hx, _hy, hz} = door_entry.body.half
    assert abs(hz - hx) > 0.3

    state_door = minimal_world(catalog, %{{51, 0} => door_entry}, server_clock: {FakeClock, clock})

    offset = max(hx, hz) - 0.1

    assert {:ok, {51, 0}, _dist, _center} =
             Structures.raycast_structure(
               state_door,
               10,
               {cx + offset, cy, cz - 2.0},
               {0.0, 0.0, 1.0},
               5.0
             )

    assert :none ==
             Structures.raycast_structure(
               state_door,
               10,
               {cx - 2.0, cy, cz + offset},
               {1.0, 0.0, 0.0},
               5.0
             )

    # 3. 运动门远程 act.adjust release：爆心与释放位置必须是当前实时位姿 center_90，而非初始 body.rest
    release_glyph = %Glyph{
      index: 0,
      id: "act.adjust",
      params: %{"target_op" => "release"}
    }

    assert {:ok, _after_rel, rel_extra} =
             Structures.apply_caster_adjust(state_door, {51, 0}, 10, release_glyph, catalog)

    assert %{{:structure, {51, 0}} => burst} = rel_extra.bursts
    {bx, by, bz} = burst.center
    assert_in_delta bx, cx, 1.0e-4
    assert_in_delta by, cy, 1.0e-4
    assert_in_delta bz, cz, 1.0e-4
  end
end
