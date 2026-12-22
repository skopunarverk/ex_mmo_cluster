defmodule VoxelRegion.CityPlanSandboxTest do
  @moduledoc """
  城市规划沙盒工作副本 SSOT（`VoxelRegion.CityPlan.Sandbox`）真实双 World 集成测试。

  验证契约：
  1. `open/1` 从活世界切出有界地块副本并注册至 `WorldRegistry`（完整运行真实 World 与涌现，绝不污染活世界）；
  2. `apply_plan/2` 增量 Diff 提交：新增台地/城墙/建筑（含荧光石照明）仅修改沙盒 World，并返回精确 `dirty_regions`；
  3. 修改与删除无损复原：拆除城墙与移动建筑后，原城墙下被砍掉的野生树木与地表从基线 100% 复原，无残洞；
  4. `refresh_from_live/1` 同步外部变化：外部活世界新增体素改动后，刷新可将最新外部基线合并入沙盒并重演当前 `CityPlan`；
  5. `publish_to_live/3` 发布落盘回活世界；
  6. `close/1` 自动摘除 `WorldRegistry` 并清理临时目录。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.CityPlan
  alias VoxelRegion.{CityPlan.Sandbox, Prefab, World, WorldRegistry}
  alias VoxelRegion.TestSupport.{Log, Source}

  @box {{0, 0, 0}, {32, 24, 32}}
  @voxim_cv "4e3884197a1eb247"

  setup do
    start_supervised!({Registry, keys: :unique, name: VoxelRegion.WorldRegistry.Registry})
    start_supervised!({Registry, keys: :unique, name: VoxelRegion.CityPlan.Sandbox.Registry})

    start_supervised!(
      {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.WorldSupervisor},
      id: VoxelRegion.WorldSupervisor
    )

    start_supervised!(
      {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.CityPlan.SandboxSupervisor}
    )

    catalog_source =
      Path.expand(
        "../Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        Path.dirname(VoxelRegion.TestSupport.catalog())
      )

    data = Jason.decode!(File.read!(catalog_source))

    root =
      Path.join(
        System.tmp_dir!(),
        "city_plan_sb_live_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)
    File.write!(Path.join(root, "catalog.json"), Jason.encode!(data))

    File.write!(
      Path.join(root, "environment.json"),
      Jason.encode!(%{
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 0.0,
        tolerance_kelvin: 0.00001,
        emissivity: 0.0,
        view_range_cells: 8,
        circuit_min_power_w: 1.0
      })
    )

    # 发布一个带荧光石（23）灯顶的 2x2x2 宏格建筑 Prefab，验证沙盒真实涌现/光照承载
    lantern_house = %{
      cells: [],
      macro_cells:
        for(
          x <- 0..1,
          y <- 0..1,
          z <- 0..1,
          do: {{x, y, z}, if(y == 1 and x == 0 and z == 0, do: 23, else: 46)}
        ),
      children: []
    }

    house_bytes = Prefab.encode(lantern_house)
    File.write!(Path.join([root, "prefabs", "lantern_house.vxpd"]), house_bytes)
    house_hex = Base.encode16(:crypto.hash(:sha256, house_bytes), case: :lower)

    # 纯微格房脚（无 macro_cells，仅 1 颗微格）用于验证 R5 P0-1 贴地拆房不丢土
    micro_foot_bytes = Prefab.encode(%{cells: [{{0, 0, 0}, 46}], macro_cells: [], children: []})
    File.write!(Path.join([root, "prefabs", "micro_foot.vxpd"]), micro_foot_bytes)
    micro_foot_hex = Base.encode16(:crypto.hash(:sha256, micro_foot_bytes), case: :lower)

    shared_world_opts = [
      source: Source,
      log: Log,
      observer: self(),
      property_catalog_path: Path.join(root, "catalog.json"),
      thermal_environment_path: Path.join(root, "environment.json"),
      prefab_catalog_path: Path.join(root, "prefabs"),
      production_materials: [1, 10, 11, 14, 19, 23, 28, 46, 47],
      gm_tools: true
    ]

    live_opts =
      shared_world_opts ++
        [root: root, name: nil]

    live_world = start_supervised!({World, live_opts}, id: :live_world)

    # 在活世界构建裸地（y=0..5）+ 城墙路径上 (14, 6..10, 10) 的一棵野生树（树干 19 + 树叶 28）
    ground_edits =
      for x <- 0..31, z <- 0..31, y <- 0..5 do
        {{x, y, z}, if(y == 5, do: 1, else: 11)}
      end

    tree_edits =
      for(y <- 6..9, do: {{14, y, 10}, 19}) ++
        for(
          dx <- -1..1,
          dz <- -1..1,
          y <- 9..11,
          not (dx == 0 and dz == 0 and y == 9),
          do: {{14 + dx, y, 10 + dz}, 28}
        )

    {:ok, _} = World.apply_edits(live_world, ground_edits ++ tree_edits)

    %{
      live_world: live_world,
      shared_world_opts: shared_world_opts,
      house_hex: house_hex,
      micro_foot_hex: micro_foot_hex
    }
  end

  defp mat_at(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy).material

  defp make_plan(opts) do
    walls =
      if Keyword.get(opts, :with_wall, true) do
        [
          %{
            "id" => "wall_1",
            "kind" => "wall",
            "points" => [[14.5, 4.5], [14.5, 16.5]],
            "closed" => false,
            "waterfront_flags" => [false],
            "segment_prefab_id" => nil,
            "corner_prefab_id" => nil,
            "tower_prefab_id" => nil,
            "spacing_m" => 8.0,
            "gate_openings" => [],
            "phase_id" => "p1"
          }
        ]
      else
        []
      end

    placements =
      case Keyword.get(opts, :house_anchor) do
        nil ->
          []

        {hx, hy, hz} ->
          [
            %{
              "id" => "pl_house",
              "lot_id" => nil,
              "prefab_id" => Keyword.fetch!(opts, :house_hex),
              "anchor_micro" => [hx * 8, hy * 8, hz * 8],
              "orientation_24" => 0,
              "plinth_policy" => %{"kind" => "auto_plinth", "material" => 10, "max_depth_m" => 3},
              "required" => true,
              "phase_id" => "p1"
            }
          ]
      end

    {:ok, plan} =
      CityPlan.new(%{
        "schema_version" => 1,
        "plan_id" => "sandbox_e2e",
        "display_name" => "沙盒工作副本闭环",
        "geo_anchor" => %{
          "sekai_world_fingerprint_hex" => nil,
          "sekai_settlement_id" => nil,
          "sekai_generator_version" => nil,
          "source_window_m" => [32.0, 32.0],
          "target_world_key" => "test_live",
          "target_frame" => "world",
          "voxim_content_version_hex" => @voxim_cv,
          "origin_macro" => [16, 6, 16],
          "basis_2x2" => [[1, 0], [0, 1]],
          "elevation_datum" => "world_surface",
          "elevation_offset_m" => 0
        },
        "bounds_macro_xyz" => [[0, 0, 0], [32, 24, 32]],
        "phases" => [%{"id" => "p1", "label" => "一期", "order" => 1}],
        "earthworks" => [
          %{
            "id" => "ew_pad",
            "kind" => "terrace_pad",
            "phase_id" => "p1",
            "polygon_xz" => [[2.0, 2.0], [10.0, 2.0], [10.0, 10.0], [2.0, 10.0]],
            "target_y" => 7,
            "surface_material" => 14,
            "fill_material" => 10,
            "edge_mode" => "retaining_wall"
          }
        ],
        "networks" => %{"nodes" => [], "road_edges" => [], "linear_chains" => walls},
        "districts" => [],
        "lots" => [],
        "massings" => [],
        "placements" => placements
      })

    plan
  end

  test "沙盒副本完整闭环：隔离编辑 -> 增量Diff无损复原 -> 刷新外部变化 -> 发布落盘 -> 自动清理", %{
    live_world: live_world,
    shared_world_opts: shared_world_opts,
    house_hex: house_hex
  } do
    # 1. 从活世界打开沙盒工作副本（带初始台地 + 穿树城墙 + 荧光石照明建筑）
    plan_v1 = make_plan(with_wall: true, house_anchor: {4, 8, 4}, house_hex: house_hex)

    assert {:ok, opened} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_v1,
               world_opts: shared_world_opts
             )

    sandbox_id = opened.sandbox_id
    world_id = opened.world_id
    assert {:ok, sb_world} = WorldRegistry.fetch(world_id)

    # 沙盒内已真砍树并砌好 6m 砌石垛口城墙 + 台地 + 荧光石灯顶建筑
    assert mat_at(sb_world, {4, 7, 4}) == 14
    assert mat_at(sb_world, {4, 9, 4}) == 23
    assert mat_at(sb_world, {14, 10, 10}) == 47
    # 活世界纹丝不动（原草地与树干完好）
    assert mat_at(live_world, {4, 7, 4}) == 0
    assert mat_at(live_world, {14, 8, 10}) == 19

    # 2. 增量 Diff 编辑：拆除城墙、把建筑从 (4,8,4) 移到 (6,8,6)
    plan_v2 = make_plan(with_wall: false, house_anchor: {6, 8, 6}, house_hex: house_hex)
    assert {:ok, applied} = Sandbox.apply_plan(sandbox_id, plan_v2)
    assert applied.removed_prefabs == 1
    assert applied.added_prefabs == 1
    assert applied.diff_edits_count > 0
    assert {0, {0, 0, 0}} in applied.dirty_regions

    # 原城墙位置的野生树干与树叶必须 100% 无损从基线复原，且旧建筑已被移除、新建筑就位！
    assert mat_at(sb_world, {14, 8, 10}) == 19
    assert mat_at(sb_world, {15, 10, 10}) == 28
    assert mat_at(sb_world, {4, 9, 4}) == 0
    assert mat_at(sb_world, {6, 9, 6}) == 23

    # 3. 外部活世界发生变化（例如另一名玩家在 (24, 6..9, 24) 修了一根大理石柱），调用 refresh_from_live 同步！
    assert {:ok, _} =
             World.apply_edits(live_world, [
               {{24, 6, 24}, 14},
               {{24, 7, 24}, 14},
               {{24, 8, 24}, 14}
             ])

    assert mat_at(sb_world, {24, 8, 24}) == 0
    assert {:ok, refreshed} = Sandbox.refresh_from_live(sandbox_id)
    assert refreshed.changed == true
    assert refreshed.source_seq > opened.source_seq

    # 外部新增的大理石柱已同步到沙盒，同时我们的台地与建筑仍完整保留！
    assert mat_at(sb_world, {24, 8, 24}) == 14
    assert mat_at(sb_world, {4, 7, 4}) == 14
    assert mat_at(sb_world, {6, 9, 6}) == 23

    # 再次刷新（外部无新变更）：幂等快返回 changed: false
    assert {:ok, %{changed: false, dirty_regions: []}} = Sandbox.refresh_from_live(sandbox_id)

    # 4. 发布沙盒工作副本到活世界（出口 A VXPL -> parcel_install/4）
    assert {:ok, published} = Sandbox.publish_to_live(sandbox_id, "sandbox-pub-v1")
    assert published.vxpl_bytes > 0
    assert mat_at(live_world, {4, 7, 4}) == 14
    assert mat_at(live_world, {6, 9, 6}) == 23
    assert mat_at(live_world, {24, 8, 24}) == 14

    # 5. 关闭沙盒：WorldRegistry 自动摘除
    assert :ok = Sandbox.close(sandbox_id)
    assert {:error, :unknown_world} = WorldRegistry.fetch(world_id)
    assert {:error, :unknown_sandbox} = Sandbox.status(sandbox_id)
  end

  test "P0 原子基线 CAS、跨修订二次发布、盒外免疫与冲突态阻断发布", %{
    live_world: live_world,
    shared_world_opts: shared_world_opts,
    house_hex: house_hex
  } do
    plan_v1 = make_plan(with_wall: true, house_anchor: {4, 8, 4}, house_hex: house_hex)

    assert {:ok, opened} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_v1,
               world_opts: shared_world_opts
             )

    sandbox_id = opened.sandbox_id

    # 1. 第一稿发布成功
    assert {:ok, pub1} = Sandbox.publish_to_live(sandbox_id, "pub-cas-v1")
    assert mat_at(live_world, {14, 10, 10}) == 47

    # 2. 盒外活世界发生修改（{50, 5, 50} 在 @box {0..32} 外）不得触发 CAS 误冲突
    assert {:ok, _} = World.apply_edit(live_world, {50, 5, 50}, 14)

    # 继续编辑规划（拆墙）并用新修订 key 二次发布：必须成功且产出新 seq，不得复用旧回执，且原野生树叶(28)无损复原
    plan_v2 = make_plan(with_wall: false, house_anchor: {4, 8, 4}, house_hex: house_hex)
    assert {:ok, _} = Sandbox.apply_plan(sandbox_id, plan_v2)
    assert {:ok, pub2} = Sandbox.publish_to_live(sandbox_id, "pub-cas-v2")
    assert pub2.live_seq > pub1.live_seq
    assert mat_at(live_world, {14, 10, 10}) == 28

    # 3. 盒内活世界被外部修改后，未刷新直接发布必须被原子 CAS 拦截，且外部修改完好保留！
    assert {:ok, _} = World.apply_edit(live_world, {26, 7, 26}, 14)

    assert {:error, {:stale_live_parcel, info}} =
             Sandbox.publish_to_live(sandbox_id, "pub-cas-v3")

    assert info.expected != info.actual
    assert mat_at(live_world, {26, 7, 26}) == 14

    # 4. 刷新外部地块合并后再用 pub-cas-v3 发布：立即成功且外部修改与规划并存
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sandbox_id)
    assert {:ok, pub3} = Sandbox.publish_to_live(sandbox_id, "pub-cas-v3")
    assert pub3.live_seq > pub2.live_seq
    assert mat_at(live_world, {26, 7, 26}) == 14

    # 5. 外部在 required 建筑 {4, 8..10, 4} 位置放实体制造冲突 -> refresh 报错并置冲突态 -> 禁止 publish！
    assert {:ok, _} = World.apply_edit(live_world, {4, 9, 4}, 10)

    assert {:error, {:external_conflict, {:placement_conflict, "pl_house", _}}} =
             Sandbox.refresh_from_live(sandbox_id)

    assert {:error, {:sandbox_in_conflict, _}} =
             Sandbox.publish_to_live(sandbox_id, "pub-cas-blocked")

    # 6. 非法 sandbox_id（路径穿越）与超限盒显式拒绝
    assert {:error, :invalid_sandbox_id} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               sandbox_id: "../escape",
               world_opts: shared_world_opts
             )

    assert {:error, :box_too_large} =
             Sandbox.open(
               source_world: live_world,
               box: {{0, 0, 0}, {600, 64, 600}},
               world_opts: shared_world_opts
             )

    assert :ok = Sandbox.close(sandbox_id)
  end

  test "P1 干地造渠自动注水进入沙盒与 VXPL，删渠后自动排干", %{
    live_world: live_world,
    shared_world_opts: shared_world_opts
  } do
    # 复用 live_world 的属性目录（含 28/47 等材质）并补齐 liquid 配置，验证干地造渠 -> 沙盒自动注水 -> 删渠自动排干
    base_catalog_path = Keyword.fetch!(shared_world_opts, :property_catalog_path)
    liq_root = Path.dirname(base_catalog_path)

    catalog =
      Jason.decode!(File.read!(base_catalog_path))
      |> Map.put("liquid", %{
        "step_seconds" => 3600,
        "gravity_units_per_step" => 524_288,
        "side_units_per_step" => 131_072,
        "side_threshold_units" => 0
      })

    liq_catalog_path = Path.join(liq_root, "liq_catalog.json")
    File.write!(liq_catalog_path, Jason.encode!(catalog))

    liq_world_opts =
      shared_world_opts
      |> Keyword.put(:property_catalog_path, liq_catalog_path)
      |> Keyword.put(:liquid_bounds, @box)
      |> Keyword.put(:production_materials, [1, 10, 11, 14, 19, 21, 23, 28, 46, 47])

    {:ok, canal_plan} =
      CityPlan.new(%{
        "schema_version" => 1,
        "plan_id" => "canal_water_test",
        "display_name" => "干地造渠自动注水测试",
        "geo_anchor" => %{
          "target_world_key" => "test_live",
          "target_frame" => "world",
          "voxim_content_version_hex" => "4e3884197a1eb247",
          "origin_macro" => [16, 6, 16],
          "basis_2x2" => [[1, 0], [0, 1]],
          "elevation_datum" => "world_surface",
          "elevation_offset_m" => 0,
          "source_window_m" => [32.0, 32.0]
        },
        "bounds_macro_xyz" => [[0, 0, 0], [32, 24, 32]],
        "phases" => [%{"id" => "p1", "label" => "一期", "order" => 1}],
        "earthworks" => [
          %{
            "id" => "ew_canal",
            "kind" => "channel_basin",
            "phase_id" => "p1",
            "points_xz" => [[6.0, 16.0], [20.0, 16.0]],
            "width_m" => 4.0,
            "bed_y" => 3,
            "water_y" => 5,
            "bank_material" => 10
          }
        ],
        "networks" => %{"nodes" => [], "road_edges" => [], "linear_chains" => []},
        "districts" => [],
        "lots" => [],
        "massings" => [],
        "placements" => []
      })

    assert {:ok, opened} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: canal_plan,
               world_opts: liq_world_opts
             )

    assert opened.liquid_cells_count > 0
    {:ok, sb_world} = WorldRegistry.fetch(opened.world_id)
    q = World.simulation_snapshot(sb_world, [], @box).liquid_quantities
    full_q = Map.get(q, {12, 4, 16}, 0)
    assert full_q > 0
    assert Map.get(q, {12, 5, 16}, 0) == full_q

    # 1. 无关编辑不得排干重灌既有渠水（把一格水减半后再在远处加台地，该格半满水量必须原样保留）
    # 模拟自然流淌半量（half_q）后，静置 changes_since 必须按序回传脏区与真实水尺液量读数（Top 4）
    {:ok, pre_half_status} = Sandbox.status(opened.sandbox_id)

    assert {:ok, idle_same} =
             Sandbox.changes_since(opened.sandbox_id, pre_half_status.sandbox_seq)

    assert idle_same.dirty_regions == []
    assert idle_same.reset_required == false

    half_q = div(full_q, 2)
    assert {:ok, _} = World.apply_liquid_cells(sb_world, [{{12, 5, 16}, half_q}], 21)

    assert {:ok, idle_liq} =
             Sandbox.changes_since(opened.sandbox_id, pre_half_status.sandbox_seq,
               probe_box: {{11, 3, 15}, {14, 7, 18}}
             )

    assert idle_liq.sandbox_seq > pre_half_status.sandbox_seq
    assert {0, {0, 0, 0}} in idle_liq.dirty_regions
    assert idle_liq.telemetry.wet_cells >= 2
    assert idle_liq.telemetry.total_liquid_units >= full_q + half_q
    assert idle_liq.telemetry.max_water_y == 5
    assert idle_liq.telemetry.observed_at_seq == idle_liq.sandbox_seq

    unrelated_pad_plan = %{
      canal_plan
      | earthworks:
          canal_plan.earthworks ++
            [
              %{
                id: "ew_far_pad",
                kind: "terrace_pad",
                phase_id: "p1",
                polygon_xz: [{24.0, 4.0}, {28.0, 4.0}, {28.0, 8.0}, {24.0, 8.0}],
                target_y: 7,
                surface_material: 14,
                fill_material: 10,
                edge_mode: "retaining_wall"
              }
            ]
    }

    assert {:ok, _} = Sandbox.apply_plan(opened.sandbox_id, unrelated_pad_plan)
    q_after_unrelated = World.simulation_snapshot(sb_world, [], @box).liquid_quantities
    assert Map.get(q_after_unrelated, {12, 5, 16}, 0) == half_q
    assert Map.get(q_after_unrelated, {12, 4, 16}, 0) == full_q

    # 2. VXPL 导出 + 安装到另一开启液体的目标世界：材质与实际水量逐格保留
    target_liq_name = :"voxim_sb_liq_target_#{System.unique_integer([:positive])}"
    target_liq_root = Path.join(liq_root, "liq_target_#{System.unique_integer([:positive])}")
    File.mkdir_p!(target_liq_root)
    on_exit(fn -> File.rm_rf!(target_liq_root) end)

    start_supervised!(
      {World,
       liq_world_opts
       |> Keyword.put(:root, target_liq_root)
       |> Keyword.put(:name, target_liq_name)},
      id: target_liq_name
    )

    assert {:ok, vxpl} = VoxelRegion.CityPlan.Author.export_vxpl(sb_world, @box)

    assert {:ok, _} =
             VoxelRegion.CityPlan.Author.install_vxpl(
               target_liq_name,
               "canal-vxpl-v1",
               vxpl,
               {0, 0, 0}
             )

    q_target = World.simulation_snapshot(target_liq_name, [], @box).liquid_quantities
    assert Map.get(q_target, {12, 4, 16}, 0) == full_q
    assert Map.get(q_target, {12, 5, 16}, 0) == half_q

    # 3. 删掉河渠再增量应用：沙盒内水体必须自动排干
    dry_plan = %{canal_plan | earthworks: []}
    assert {:ok, applied} = Sandbox.apply_plan(opened.sandbox_id, dry_plan)
    assert applied.liquid_cells_count == 0
    q_after = World.simulation_snapshot(sb_world, [], @box).liquid_quantities
    assert Map.get(q_after, {12, 4, 16}, 0) == 0
    assert Map.get(q_after, {12, 5, 16}, 0) == 0

    assert :ok = Sandbox.close(opened.sandbox_id)

    # 3b. 反例 R4 P0-2（1）：发布河渠 -> 外部远处加房触发 full 刷新 -> 删渠再发布，原底土 y=4(11) 与 y=5(1) 必须 100% 恢复不留空坑
    liq_live_name = :"voxim_sb_liq_live_#{System.unique_integer([:positive])}"
    liq_live_root = Path.join(liq_root, "liq_live_#{System.unique_integer([:positive])}")
    File.mkdir_p!(liq_live_root)
    on_exit(fn -> File.rm_rf!(liq_live_root) end)

    # 构造纯砌石（46，不含发光发热体以避免背景热力 tick 干扰液量 CAS 断言）2 格外部建筑用于触发 full refresh（必须在 World 启动前落盘）
    File.mkdir_p!(Path.join(liq_live_root, "prefabs"))

    ext_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, 46}, {{0, 1, 0}, 46}],
        children: []
      })

    house_def_id = :crypto.hash(:sha256, ext_bytes)
    File.write!(Path.join([liq_live_root, "prefabs", "stone_pillar.vxpd"]), ext_bytes)

    start_supervised!(
      {World,
       liq_world_opts |> Keyword.put(:root, liq_live_root) |> Keyword.put(:name, liq_live_name)},
      id: liq_live_name
    )

    base_ground =
      for x <- 0..31, z <- 0..31, y <- 0..5 do
        {{x, y, z}, if(y == 5, do: 1, else: 11)}
      end

    assert {:ok, _} = World.apply_edits(liq_live_name, base_ground)

    assert {:ok, sb_c1} =
             Sandbox.open(
               source_world: liq_live_name,
               box: @box,
               plan: canal_plan,
               world_opts: liq_world_opts
             )

    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_c1.sandbox_id, "r4-p02-pub1")
    # 远处加外部房触发 full refresh
    assert {:ok, _} = World.place_prefab(liq_live_name, house_def_id, {24 * 8, 6 * 8, 24 * 8}, 0)

    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_c1.sandbox_id)
    assert {:ok, _} = Sandbox.apply_plan(sb_c1.sandbox_id, dry_plan)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c1.sandbox_id, "r4-p02-pub2-dry")

    assert mat_at(liq_live_name, {12, 4, 16}) == 11
    assert mat_at(liq_live_name, {12, 5, 16}) == 1
    assert :ok = Sandbox.close(sb_c1.sandbox_id)

    # 3c. 反例 R4 P0-2（2）：发布河渠 -> 外部在活世界把 {12,5,16} 改为半量 -> full 刷新后再发布，外部半量绝不被重新灌满
    assert {:ok, sb_c2} =
             Sandbox.open(
               source_world: liq_live_name,
               box: @box,
               plan: canal_plan,
               world_opts: liq_world_opts
             )

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c2.sandbox_id, "r4-p02-half-pub1")

    assert {:ok, _} = World.apply_liquid_cells(liq_live_name, [{{12, 5, 16}, half_q}], 21)
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_c2.sandbox_id)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c2.sandbox_id, "r4-p02-half-pub2")

    q_live_half = World.simulation_snapshot(liq_live_name, [], @box).liquid_quantities
    assert Map.get(q_live_half, {12, 5, 16}, 0) == half_q

    # 反例 R5 P0-2：再放第二根独立石柱触发第二次 full refresh 并再发布，外部半量水绝不被重新灌满！
    assert {:ok, _} = World.place_prefab(liq_live_name, house_def_id, {28 * 8, 6 * 8, 24 * 8}, 0)
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_c2.sandbox_id)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c2.sandbox_id, "r5-p02-half-pub3")

    q_live_half2 = World.simulation_snapshot(liq_live_name, [], @box).liquid_quantities
    assert Map.get(q_live_half2, {12, 5, 16}, 0) == half_q

    # 反例 R6 P1-4：外部半量水格仍在当前河渠规划范围内，单格水尺探针的计划分母必须计为 1（不因去归属变成 0）
    assert {:ok, gauge_half} =
             Sandbox.changes_since(sb_c2.sandbox_id, 0, probe_box: {{12, 5, 16}, {13, 6, 17}})

    assert gauge_half.telemetry.wet_cells == 1
    assert gauge_half.telemetry.planned_water_cells == 1

    # 反例 R5 P0-2（降水位）：把河渠 water_y 从 5 降到 4，也不得把外部半量水 {12,5,16} 清空
    lower_canal = %{
      canal_plan
      | earthworks: Enum.map(canal_plan.earthworks, &%{&1 | water_y: 4})
    }

    assert {:ok, _} = Sandbox.apply_plan(sb_c2.sandbox_id, lower_canal)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c2.sandbox_id, "r5-p02-half-pub4-lower")

    q_live_half3 = World.simulation_snapshot(liq_live_name, [], @box).liquid_quantities
    assert Map.get(q_live_half3, {12, 5, 16}, 0) == half_q

    # 反例 R6 §4.1 + R7 §3（纯等量相变 21->20，不额外加柱）：删渠未发布 -> 活世界把 {13,4,16} 冻成等量冰 20 -> 直接刷新（自动走 full）并发布删渠，冰与液量必须完整保留
    ice_q = Map.get(q_live_half3, {13, 4, 16}, 0)
    assert ice_q > 0
    assert mat_at(liq_live_name, {13, 4, 16}) == 21
    assert {:ok, _} = Sandbox.apply_plan(sb_c2.sandbox_id, %{canal_plan | earthworks: []})
    {:ok, cell_parcel} = World.parcel_export(liq_live_name, {{13, 4, 16}, {14, 5, 17}})
    frozen_entry = put_elem(Map.fetch!(cell_parcel.cells, {13, 4, 16}), 0, 20)

    ice_parcel = %{
      cell_parcel
      | cells: Map.put(cell_parcel.cells, {13, 4, 16}, frozen_entry),
        property_rows: []
    }

    assert {:ok, _} =
             World.parcel_install(liq_live_name, "r6-s41-freeze-ice", ice_parcel, {0, 0, 0})

    assert mat_at(liq_live_name, {13, 4, 16}) == 20
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_c2.sandbox_id)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_c2.sandbox_id, "r6-s41-ice-preserve")

    assert mat_at(liq_live_name, {13, 4, 16}) == 20
    q_live_ice = World.simulation_snapshot(liq_live_name, [], @box).liquid_quantities
    assert Map.get(q_live_ice, {13, 4, 16}, 0) == ice_q
    assert :ok = Sandbox.close(sb_c2.sandbox_id)

    # 4. 未启用液体配置的世界打开注水河渠必须显式报错 :liquid_disabled，不得静默吞错
    assert {:error, :liquid_disabled} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: canal_plan,
               world_opts: shared_world_opts
             )
  end

  test "P0-2/3/4/5 复审反例：重放旧 key 不污染 CAS、全量刷新清旧房、H+X 冲突保外改、失败回滚刷新实例 ID", %{
    live_world: live_world,
    shared_world_opts: shared_world_opts,
    house_hex: house_hex
  } do
    # --- 反例 A（P0-2）：发 K1 -> 活世界写 X -> 重放 K1 -> 改稿发 K2，必须报 stale 且保留 X ---
    plan_a = make_plan(with_wall: true, house_anchor: {4, 8, 4}, house_hex: house_hex)

    assert {:ok, opened} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_a,
               world_opts: shared_world_opts
             )

    sb_id = opened.sandbox_id
    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_id, "repro-k1")
    # 活世界外部写入 X={28, 7, 28}
    assert {:ok, _} = World.apply_edit(live_world, {28, 7, 28}, 14)
    # 重放同版 K1（返回 replayed: true），绝不可把 X 吸收进 live_ref_fingerprint
    assert {:ok, %{replayed: true}} = Sandbox.publish_to_live(sb_id, "repro-k1")

    # 改稿（移房 A -> B），复用旧 key K1 必被显式拒绝；用新 key K2 必撞 stale_live_parcel，且传 nil 也不能绕过 CAS
    plan_b = make_plan(with_wall: true, house_anchor: {10, 8, 4}, house_hex: house_hex)
    assert {:ok, _} = Sandbox.apply_plan(sb_id, plan_b)

    assert {:error, {:publish_key_already_used, "repro-k1"}} =
             Sandbox.publish_to_live(sb_id, "repro-k1")

    assert {:error, {:stale_live_parcel, _}} =
             Sandbox.publish_to_live(sb_id, "repro-k2", expected_base_fingerprint: nil)

    assert mat_at(live_world, {28, 7, 28}) == 14

    # --- 反例 B（P0-3）：已发布 A、沙盒已移到 B，此时活世界新增外部建筑触发 full refresh，再发布后活世界绝不能残留 A ---
    {:ok, house_def_id} = Base.decode16(house_hex, case: :lower)

    assert {:ok, _ext_birth} =
             World.place_prefab(live_world, house_def_id, {24 * 8, 6 * 8, 24 * 8}, 0)

    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_id)
    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_id, "repro-k2")

    # 外部建筑（dy=0 为 46 砌石、dy=1 为 23 荧光石）与远处 X 完整保留；新房 B 在 {10,8..9,4}；旧房 A 在 {4,8..9,4} 已彻底消失！
    assert mat_at(live_world, {28, 7, 28}) == 14
    assert mat_at(live_world, {24, 6, 24}) == 46
    assert mat_at(live_world, {24, 7, 24}) == 23
    assert mat_at(live_world, {10, 8, 4}) == 46
    assert mat_at(live_world, {10, 9, 4}) == 23
    assert mat_at(live_world, {4, 8, 4}) == 0
    assert mat_at(live_world, {4, 9, 4}) == 0

    # --- 反例 C（P0-4）：外部同时写冲突足迹 H={10,9,4} 与远处 X2={27,7,27}，冲突后挪走房 B 再发布，X2 与 H 必须都保留 ---
    assert {:ok, _} = World.apply_edits(live_world, [{{10, 9, 4}, 10}, {{27, 7, 27}, 14}])

    assert {:error, {:external_conflict, {:placement_conflict, "pl_house", [{10, 9, 4}]}}} =
             Sandbox.refresh_from_live(sb_id)

    assert {:error, {:sandbox_in_conflict, _}} = Sandbox.publish_to_live(sb_id, "repro-blocked")

    # 挪走房 B 到 {4, 8, 4} 解除冲突并发布：远处 X2 与原冲突障碍 H 必须完好保留在活世界！
    plan_c = make_plan(with_wall: true, house_anchor: {4, 8, 4}, house_hex: house_hex)
    assert {:ok, _} = Sandbox.apply_plan(sb_id, plan_c)
    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_id, "repro-k3")
    assert mat_at(live_world, {27, 7, 27}) == 14
    assert mat_at(live_world, {10, 9, 4}) == 10
    assert mat_at(live_world, {4, 8, 4}) == 46
    assert mat_at(live_world, {4, 9, 4}) == 23

    # --- 反例 D（P0-5）：移房(pl_house 排首位先成功) + 第二栋 pl_z_collide(字典序排第二) plinth=none 撞原有地面实格 y=5 失败 ---
    # 验证已新增的 pl_house({8,8,4}) 被精确清除，旧房({4,8,4})回滚恢复且新 birth_seq 可再次迁移
    bad_second_plan = %{
      plan_c
      | placements: [
          %{hd(plan_c.placements) | anchor_micro: {8 * 8, 8 * 8, 4 * 8}},
          %{
            id: "pl_z_collide",
            lot_id: nil,
            prefab_id: house_hex,
            anchor_micro: {18 * 8, 4 * 8, 18 * 8},
            orientation_24: 0,
            plinth_policy: %{kind: "none"},
            required: true,
            phase_id: "p1"
          }
        ]
    }

    assert {:error, {:place_prefab_failed, "pl_z_collide", _}} =
             Sandbox.apply_plan(sb_id, bad_second_plan)

    {:ok, sb_world} = WorldRegistry.fetch(opened.world_id)
    # 回滚后旧房仍在 {4,8..9,4}，首栋曾成功放置的 {8,8..9,4} 已被彻底清理
    assert mat_at(sb_world, {4, 8, 4}) == 46
    assert mat_at(sb_world, {4, 9, 4}) == 23
    assert mat_at(sb_world, {8, 8, 4}) == 0
    assert mat_at(sb_world, {8, 9, 4}) == 0

    # 用回滚刷新后的新 birth_seq 再次合法移房到 {8,8,4}：必须成功（不会因旧 instance_id 报 instance_not_found）
    plan_d = make_plan(with_wall: true, house_anchor: {8, 8, 4}, house_hex: house_hex)
    assert {:ok, _} = Sandbox.apply_plan(sb_id, plan_d)
    assert mat_at(sb_world, {8, 8, 4}) == 46
    assert mat_at(sb_world, {8, 9, 4}) == 23
    assert mat_at(sb_world, {4, 8, 4}) == 0

    assert :ok = Sandbox.close(sb_id)
  end

  test "P0-A/B/C/D 连续操作反例：原地 full 后删房零残影、未撤障连刷不误清冲突、损坏锁禁 apply、跨沙盒同 key 拒绝", %{
    live_world: live_world,
    shared_world_opts: shared_world_opts,
    house_hex: house_hex,
    micro_foot_hex: micro_foot_hex
  } do
    # --- 反例 P0-A：裸地建房 A({10,8,4}) 发布 -> 保持原位触发 full refresh -> 删房 A 再发布，活世界不得残留旧材质 46/23 ---
    plan_bare_a = make_plan(with_wall: false, house_anchor: {10, 8, 4}, house_hex: house_hex)
    plan_bare_a = %{plan_bare_a | earthworks: []}

    assert {:ok, sb_a} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_bare_a,
               world_opts: shared_world_opts
             )

    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_a.sandbox_id, "p0a-pub-1")
    assert mat_at(live_world, {10, 8, 4}) == 46
    assert mat_at(live_world, {10, 9, 4}) == 23

    # 保持 A 原位，活世界远处新增外部建筑触发 full refresh
    {:ok, house_def_id} = Base.decode16(house_hex, case: :lower)
    assert {:ok, _} = World.place_prefab(live_world, house_def_id, {24 * 8, 6 * 8, 24 * 8}, 0)
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_a.sandbox_id)

    # 删掉房 A 再发布：活世界房身 {10,8..9,4} 与下方石基座 {10,6..7,4} 必须全部归零，原草地地表 {10,5,4} 复原为 1，远处外部房完整保留
    plan_no_house = %{plan_bare_a | placements: []}
    assert {:ok, _} = Sandbox.apply_plan(sb_a.sandbox_id, plan_no_house)
    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_a.sandbox_id, "p0a-pub-2")
    assert mat_at(live_world, {10, 8, 4}) == 0
    assert mat_at(live_world, {10, 9, 4}) == 0
    assert mat_at(live_world, {10, 6, 4}) == 0
    assert mat_at(live_world, {10, 7, 4}) == 0
    assert mat_at(live_world, {10, 5, 4}) == 1
    assert mat_at(live_world, {24, 6, 24}) == 46
    {:ok, exported_live} = World.parcel_export(live_world, @box)
    refute Map.has_key?(exported_live.macro_owners, {10, 8, 4})

    # --- 反例 P0-D：另一沙盒 B 以及关闭后用相同显式 sandbox_id 重开的沙盒复用旧 key，必须均显式拒绝而非假成功 ---
    assert {:ok, sb_b} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_no_house,
               world_opts: shared_world_opts
             )

    assert {:error, {:publish_key_already_used, "p0a-pub-1"}} =
             Sandbox.publish_to_live(sb_b.sandbox_id, "p0a-pub-1")

    assert :ok = Sandbox.close(sb_b.sandbox_id)
    assert :ok = Sandbox.close(sb_a.sandbox_id)

    # 同显式 sandbox_id 关闭重开（两次 revision 均为 1）：因 session_nonce 不同，复用旧 key 必拒
    assert {:ok, sb_reopen1} =
             Sandbox.open(
               sandbox_id: "explicit_reopen_sb",
               source_world: live_world,
               box: @box,
               plan: plan_no_house,
               world_opts: shared_world_opts
             )

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_reopen1.sandbox_id, "reopen-same-k")

    assert :ok = Sandbox.close(sb_reopen1.sandbox_id)

    assert {:ok, sb_reopen2} =
             Sandbox.open(
               sandbox_id: "explicit_reopen_sb",
               source_world: live_world,
               box: @box,
               plan: plan_no_house,
               world_opts: shared_world_opts
             )

    assert {:error, {:publish_key_already_used, "reopen-same-k"}} =
             Sandbox.publish_to_live(sb_reopen2.sandbox_id, "reopen-same-k")

    assert :ok = Sandbox.close(sb_reopen2.sandbox_id)

    # --- 反例 P0-B：未发布 required + auto_plinth 房，外部在屋顶上方 y=10 放石块 + 远处 X，连刷两次仍报冲突不铲石块；撤障自愈 ---
    plan_unpub = make_plan(with_wall: false, house_anchor: {10, 8, 4}, house_hex: house_hex)

    assert {:ok, sb_obs} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_unpub,
               world_opts: shared_world_opts
             )

    # 故意把障碍放在屋顶上方一格 {10, 10, 4}（超出房身 y=8..9，但在 auto_plinth 切削包络内）
    assert {:ok, _} = World.apply_edits(live_world, [{{10, 10, 4}, 10}, {{27, 7, 27}, 14}])

    # 第 1 次刷新：报屋顶上方石块冲突，绝不静默切空；同时冲突诊断必带已落盘的远处 X 脏区与全部冲突列表（Top 5）
    assert {:error, {:external_conflict, {:placement_conflict, "pl_house", [{10, 10, 4}]}}} =
             Sandbox.refresh_from_live(sb_obs.sandbox_id)

    assert {:ok, diag} = Sandbox.conflict_diagnostics(sb_obs.sandbox_id)
    assert {0, {0, 0, 0}} in diag.dirty_regions
    assert {27, 7, 27} in diag.merged_ext_cells
    assert [%{placement_id: "pl_house", conflict_cells: [{10, 10, 4}]}] = diag.conflicts

    # --- 反例 Top 4：静置模拟/水体增量 changes_since 与有界水尺探针 ---
    assert {:ok, sb_stat} = Sandbox.status(sb_obs.sandbox_id)
    assert {:ok, idle_empty} = Sandbox.changes_since(sb_obs.sandbox_id, sb_stat.sandbox_seq)
    assert idle_empty.dirty_regions == []
    assert idle_empty.reset_required == false

    # 直接对沙盒 World 写入静置荧光石材质 23（voxim_materials.json: 23=glowstone, 51=gilded_stone）
    sb_world_ref = VoxelRegion.WorldRegistry.whereis(sb_obs.world_id)
    assert is_pid(sb_world_ref)
    assert {:ok, _} = World.apply_edits(sb_world_ref, [{{4, 6, 4}, 23}, {{5, 6, 4}, 51}])

    assert {:ok, idle_chg} =
             Sandbox.changes_since(sb_obs.sandbox_id, sb_stat.sandbox_seq,
               probe_box: {{3, 5, 3}, {6, 8, 6}}
             )

    assert idle_chg.sandbox_seq > sb_stat.sandbox_seq
    assert {0, {0, 0, 0}} in idle_chg.dirty_regions
    assert idle_chg.telemetry.luminous_material_cells == 1
    assert idle_chg.telemetry.observed_at_seq == idle_chg.sandbox_seq
    # 阻挡格 H 不得混入 merged_ext_cells
    refute {10, 10, 4} in diag.merged_ext_cells

    # 第 2 次刷新（未撤障，触发 full refresh）：仍必须报同一冲突，且绝不暗自递增 revision 导致原盒携带 expected_revision 修稿失联（R6 §4.3）
    assert {:error, {:external_conflict, {:placement_conflict, "pl_house", [{10, 10, 4}]}}} =
             Sandbox.refresh_from_live(sb_obs.sandbox_id)

    assert {:ok, stat_after_full_409} = Sandbox.status(sb_obs.sandbox_id)
    assert stat_after_full_409.revision == sb_obs.revision

    # 反例 R4 P0-3（1）+ R6 §4.3：携带原修订与 nonce 把冲突房改 optional，必须成功提交并记入 skipped_optional 而绝不切空 H
    plan_opt = %{
      plan_unpub
      | placements: Enum.map(plan_unpub.placements, &%{&1 | required: false})
    }

    assert {:ok, opt_res} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_opt,
               expected_revision: sb_obs.revision,
               expected_session_nonce: sb_obs.session_nonce
             )

    assert Enum.any?(opt_res.skipped_optional, &(&1.id == "pl_house"))
    assert mat_at(live_world, {10, 10, 4}) == 10

    # 反例 R4 P0-3（2）：把房移到先前外部同时放下的远端石块 X={27,7,27} 所在列下方，同样必须拦截冲突不准切空 X
    plan_moved_to_x = make_plan(with_wall: false, house_anchor: {27, 6, 27}, house_hex: house_hex)

    assert {:error, {:placement_conflict, "pl_house", [{27, 7, 27}]}} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_moved_to_x)

    # 切回原稿验证仍受阻
    assert {:error, {:placement_conflict, "pl_house", [{10, 10, 4}]}} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_unpub)

    # 外部真正撤除障碍 H（清回空气 0）后刷新：自动解除冲突并保留远处 X
    assert {:ok, _} = World.apply_edit(live_world, {10, 10, 4}, 0)
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_obs.sandbox_id)
    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_obs.sandbox_id, "p0b-healed")
    assert mat_at(live_world, {27, 7, 27}) == 14
    assert mat_at(live_world, {10, 8, 4}) == 46

    # --- 反例 R4 P0-1：同格先切土再盖房（锚点 y=5 与原地表草格 1 重叠）-> 发布 -> full 刷新 -> 拆房发布，原草格 1 必须 100% 恢复 ---
    plan_flush_ground =
      make_plan(with_wall: false, house_anchor: {14, 5, 14}, house_hex: house_hex)

    assert mat_at(live_world, {14, 5, 14}) == 1

    assert {:ok, sb_p01} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_flush_ground,
               world_opts: shared_world_opts
             )

    assert {:ok, %{replayed: false}} = Sandbox.publish_to_live(sb_p01.sandbox_id, "r4-p01-pub1")
    assert mat_at(live_world, {14, 5, 14}) == 46
    # 远处加外部房触发 full refresh
    {:ok, p01_house_def_id} = Base.decode16(house_hex, case: :lower)
    assert {:ok, _} = World.place_prefab(live_world, p01_house_def_id, {20 * 8, 6 * 8, 20 * 8}, 0)

    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_p01.sandbox_id)
    assert {:ok, _} = Sandbox.apply_plan(sb_p01.sandbox_id, plan_no_house)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_p01.sandbox_id, "r4-p01-pub2-rm")

    assert mat_at(live_world, {14, 5, 14}) == 1
    assert :ok = Sandbox.close(sb_p01.sandbox_id)

    # --- 反例 R5 P0-1：纯微格房脚（macro_cells: []，仅 cells 微格）贴地 y=5 发布 -> full 刷新 -> 拆房，原草格 1 必须 100% 恢复 ---
    plan_micro_foot =
      make_plan(with_wall: false, house_anchor: {16, 5, 14}, house_hex: micro_foot_hex)

    assert mat_at(live_world, {16, 5, 14}) == 1

    assert {:ok, sb_micro} =
             Sandbox.open(
               source_world: live_world,
               box: @box,
               plan: plan_micro_foot,
               world_opts: shared_world_opts
             )

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_micro.sandbox_id, "r5-p01-micro-pub1")

    {:ok, live_micro_snap} = World.parcel_export(live_world, @box)
    assert Map.has_key?(live_micro_snap.refined, {16, 5, 14})
    assert {:ok, _} = World.place_prefab(live_world, p01_house_def_id, {22 * 8, 6 * 8, 20 * 8}, 0)
    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_micro.sandbox_id)
    assert {:ok, _} = Sandbox.apply_plan(sb_micro.sandbox_id, plan_no_house)

    assert {:ok, %{replayed: false}} =
             Sandbox.publish_to_live(sb_micro.sandbox_id, "r5-p01-micro-pub2-rm")

    assert mat_at(live_world, {16, 5, 14}) == 1
    assert :ok = Sandbox.close(sb_micro.sandbox_id)

    # --- 反例 R5 P0-3（台地切障）：刷新立即发现台地切削外部实格 H，且即便把冲突房改为 optional 跳过，apply/validate 仍被土方障碍复核拦住 ---
    assert {:ok, _} = World.apply_edit(live_world, {6, 10, 6}, 10)

    assert {:error, {:external_conflict, {:placement_conflict, "earthwork", [{6, 10, 6}]}}} =
             Sandbox.refresh_from_live(sb_obs.sandbox_id)

    plan_terrace_cut = make_plan(with_wall: false, house_anchor: {6, 8, 6}, house_hex: house_hex)

    plan_terrace_opt = %{
      plan_terrace_cut
      | placements: Enum.map(plan_terrace_cut.placements, &%{&1 | required: false})
    }

    assert {:error, {:placement_conflict, "earthwork", [{6, 10, 6}]}} =
             Sandbox.validate_plan(sb_obs.sandbox_id, plan_terrace_opt)

    assert {:error, {:placement_conflict, "earthwork", [{6, 10, 6}]}} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_terrace_opt)

    assert {:ok, _} = World.apply_edit(live_world, {6, 10, 6}, 0)

    # --- 反例 R5 P0-4（同会话乱序 apply）：携带过时 expected_revision 必拒 ---
    assert {:error, {:sandbox_revision_mismatch, _}} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_no_house, expected_revision: 0)

    # --- 反例 R4 P0-4：活动同名沙盒禁止被第二方 open 劫持，且过时 session_nonce 携带未用新 key 必拒 ---
    assert {:error, :sandbox_id_already_exists} =
             Sandbox.open(
               sandbox_id: sb_obs.sandbox_id,
               source_world: live_world,
               box: @box,
               plan: plan_no_house,
               world_opts: shared_world_opts
             )

    assert {:error, {:sandbox_session_mismatch, _}} =
             Sandbox.publish_to_live(sb_obs.sandbox_id, "r4-p04-unused-key",
               expected_session_nonce: "0000000000000000"
             )

    # --- 反例 P0-C：进入 {:sandbox_corrupted, ...} 损坏锁后，普通 apply_plan/validate_plan/publish 均被严拒 ---
    [{sb_pid, _}] = Registry.lookup(VoxelRegion.CityPlan.Sandbox.Registry, sb_obs.sandbox_id)

    :sys.replace_state(sb_pid, fn st ->
      %{st | conflict_reason: {:sandbox_corrupted, :injected_failure, :rollback_failed}}
    end)

    assert {:error,
            {:sandbox_in_conflict, {:sandbox_corrupted, :injected_failure, :rollback_failed}}} =
             Sandbox.apply_plan(sb_obs.sandbox_id, plan_unpub)

    assert {:error,
            {:sandbox_in_conflict, {:sandbox_corrupted, :injected_failure, :rollback_failed}}} =
             Sandbox.validate_plan(sb_obs.sandbox_id, plan_unpub)

    assert {:error,
            {:sandbox_in_conflict, {:sandbox_corrupted, :injected_failure, :rollback_failed}}} =
             Sandbox.publish_to_live(sb_obs.sandbox_id, "p0c-corrupt-blocked")

    assert {:ok, %{changed: true}} = Sandbox.refresh_from_live(sb_obs.sandbox_id)
    assert :ok = Sandbox.close(sb_obs.sandbox_id)
  end
end
