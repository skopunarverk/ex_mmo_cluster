defmodule NpcServer.CityProjectExportBTest do
  @moduledoc """
  城市规划出口 B 线上协同建城权威守恒、多人+NPC 共用入口与冷重启回归测试
  （遵循 `Voxim/Docs/Testing.md` 与设计稿 v3 §6.3、§8 P4）。

  验证不变量：
  1. 未批准项目 / 版本不匹配 / 未知单元 / 未解锁分期均显式拒绝，零世界变更、零回执；
  2. 射程外 / 材料不足 / 保护区越权 / 他人占用格均显式拒绝，绝不扣料、绝不产出完工回执；
  3. 玩家 A、玩家 B 与 1 名 NPC（经 `NpcServer.Skills.CityBuild`）共用同一 `{project_id, plan_rev, unit_id}` 施工入口，
     协同完成「两期蓝图（期 1：小台地 + 1 段路；期 2：2 栋已发布 VXPD 建筑）」，每笔真实扣料守恒；
  4. 同一施工键重放幂等返回原回执，零二次扣料、零 seq 增长；
  5. `VoxelRegion.World` 真实冷重启后，体素、实例、余额与全部 `city_unit_receipts` 无损恢复，
     `WorldServer.CityProject.status/3` 纯从 World 持久回执派生 100% 完成态。
  """
  use ExUnit.Case, async: false

  Code.require_file("../../voxel_region/test/support/world_fixtures.exs", __DIR__)

  alias MmoContracts.CityPlan
  alias NpcServer.Skills.CityBuild
  alias VoxelRegion.{Prefab, World}
  alias VoxelRegion.TestSupport.{Log, Source}
  alias WorldServer.CityProject

  @voxim_cv "4e3884197a1eb247"

  # 单跑也必须经共享角色账本扣料，冷重启只从 World 恢复空间状态与完工回执。
  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    catalog_source =
      Path.expand(
        "../Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        Path.dirname(VoxelRegion.TestSupport.catalog())
      )

    data = Jason.decode!(File.read!(catalog_source))

    root =
      Path.join(
        System.tmp_dir!(),
        "city_plan_b_#{System.pid()}_#{System.unique_integer([:positive])}"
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

    opts = [
      source: Source,
      log: Log,
      root: root,
      observer: self(),
      name: nil,
      property_catalog_path: Path.join(root, "catalog.json"),
      thermal_environment_path: Path.join(root, "environment.json"),
      prefab_catalog_path: Path.join(root, "prefabs"),
      production_materials: [10, 11, 14, 19],
      gm_tools: true
    ]

    world = start_supervised!({World, opts}, id: :city_b_world)
    project_srv = start_supervised!({CityProject, name: nil}, id: :city_b_project)

    # 先造一块平地（y = 0..2 为石基 mat=11），让台地抬升到 y=3 与铺石路产生明确可测的填方扣料
    base_edits =
      for x <- 0..23, z <- 0..23, y <- 0..2 do
        {{x, y, z}, 11}
      end

    assert {:ok, _} = World.apply_edits(world, :operator, base_edits)

    # 发布一栋 2×2×2 真实 VXPD 木石小屋
    house_bytes =
      Prefab.encode(%{
        macro_cells:
          for x <- 0..1, y <- 0..1, z <- 0..1 do
            {{x, y, z}, if(y == 0, do: 11, else: 19)}
          end,
        cells: [],
        children: []
      })

    File.write!(Path.join([root, "prefabs", "town_house.vxpd"]), house_bytes)
    :ok = World.publish_prefabs(world, Path.join(root, "prefabs"))
    house_id = :crypto.hash(:sha256, house_bytes)
    house_hex = Base.encode16(house_id, case: :lower)

    %{
      world: world,
      world_opts: opts,
      project_srv: project_srv,
      house_id: house_id,
      house_hex: house_hex
    }
  end

  defp material(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy).material

  defp balance(w, cid, mat) do
    World.material_balances(w, cid)
    |> Enum.find(%{balance: 0}, &(&1.material == mat))
    |> Map.fetch!(:balance)
  end

  defp macro_cost(w, cid, mat) do
    World.material_balances(w, cid)
    |> Enum.find(&(&1.material == mat))
    |> Map.fetch!(:cost)
  end

  defp supply(w, cid, key, quantities) do
    {:ok, _} = World.material_supply(w, cid, key, quantities)
  end

  defp actor(cid, {x, y, z}, opts \\ []) do
    %{
      cid: cid,
      eye: {x * 1.0, y * 1.0, z * 1.0},
      guild_id: Keyword.get(opts, :guild_id),
      client_intent_seq: Keyword.get(opts, :seq, 1)
    }
  end

  defp build_two_phase_plan(house_hex) do
    {:ok, plan} =
      CityPlan.new(%{
        "schema_version" => 1,
        "plan_id" => "qinglan_outpost_p4",
        "display_name" => "青岚拓荒新坊",
        "geo_anchor" => %{
          "sekai_world_fingerprint_hex" => nil,
          "sekai_settlement_id" => nil,
          "sekai_generator_version" => nil,
          "source_window_m" => [24.0, 24.0],
          "target_world_key" => "overworld",
          "target_frame" => "world",
          "voxim_content_version_hex" => @voxim_cv,
          "origin_macro" => [12, 3, 12],
          "basis_2x2" => [[1, 0], [0, 1]],
          "elevation_datum" => "world_surface",
          "elevation_offset_m" => 0
        },
        "bounds_macro_xyz" => [[0, 0, 0], [24, 16, 24]],
        "phases" => [
          %{"id" => "phase_1", "label" => "一期整地铺路", "order" => 1},
          %{"id" => "phase_2", "label" => "二期建房", "order" => 2}
        ],
        "earthworks" => [
          %{
            "id" => "ew_pad_1",
            "kind" => "terrace_pad",
            "phase_id" => "phase_1",
            "polygon_xz" => [[4.0, 4.0], [8.0, 4.0], [8.0, 8.0], [4.0, 8.0]],
            "target_y" => 3,
            "surface_material" => 11,
            "fill_material" => 11,
            "edge_mode" => "retaining_wall"
          }
        ],
        "networks" => %{
          "nodes" => [
            %{
              "id" => "n_west",
              "kind" => "junction",
              "pos_xz" => [4.5, 12.5],
              "y_override" => nil,
              "label_zh" => nil
            },
            %{
              "id" => "n_east",
              "kind" => "junction",
              "pos_xz" => [8.5, 12.5],
              "y_override" => nil,
              "label_zh" => nil
            }
          ],
          "road_edges" => [
            %{
              "id" => "rd_main",
              "kind" => "major_arterial",
              "from_node_id" => "n_west",
              "to_node_id" => "n_east",
              "control_points" => [[4.5, 12.5], [8.5, 12.5]],
              "width_m" => 2.0,
              "paving_material" => 14,
              "stair_slope_deg" => 15.0,
              "bridge_prefab_id" => nil,
              "phase_id" => "phase_1",
              "entry_label" => nil
            }
          ],
          "linear_chains" => []
        },
        "districts" => [],
        "lots" => [],
        "massings" => [],
        "placements" => [
          %{
            "id" => "pl_house_a",
            "lot_id" => nil,
            "prefab_id" => house_hex,
            "anchor_micro" => [4 * 8, 4 * 8, 4 * 8],
            "orientation_24" => 0,
            "plinth_policy" => %{"kind" => "none"},
            "required" => true,
            "phase_id" => "phase_2"
          },
          %{
            "id" => "pl_house_b",
            "lot_id" => nil,
            "prefab_id" => house_hex,
            "anchor_micro" => [12 * 8, 3 * 8, 4 * 8],
            "orientation_24" => 0,
            "plinth_policy" => %{"kind" => "none"},
            "required" => true,
            "phase_id" => "phase_2"
          }
        ]
      })

    plan
  end

  test "权威拒绝矩阵：未批准/版本错/锁定分期/缺料/超射程/保护区/他人占用格均拒绝且零回执", %{
    world: w,
    project_srv: srv,
    house_hex: house_hex
  } do
    plan = build_two_phase_plan(house_hex)
    {:ok, summary} = CityProject.approve_project(srv, "proj_reject", 1, plan, w)
    assert summary.total_units >= 3

    {:ok, st0} = CityProject.status(srv, "proj_reject", w)
    assert st0.active_phase == "phase_1"
    [edits_unit | _] = st0.available_units
    assert edits_unit.kind == :edits

    p1_near = actor(101, {6, 5, 6})
    p1_far = actor(101, {22, 14, 22})

    # 1. 未批准项目 / 版本不匹配 / 未知单元
    assert {:error, :project_not_found} =
             CityProject.execute_unit(srv, w, p1_near, {"no_such_proj", 1, edits_unit.unit_id})

    assert {:error, {:plan_rev_mismatch, 1, 99}} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 99, edits_unit.unit_id})

    assert {:error, :unit_not_found} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 1, "u_fake_spoof"})

    # 2. 未解锁分期（试图跳过 phase_1 直接建 phase_2 建筑）
    assert {:error, {:phase_locked, "phase_2", "phase_1"}} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 1, "u_prefab_pl_house_a"})

    # 3. 射程外拒绝，零回执
    assert {:error, :out_of_reach} =
             CityProject.execute_unit(srv, w, p1_far, {"proj_reject", 1, edits_unit.unit_id})

    assert World.city_unit_receipts(w, "proj_reject", 1) == %{}

    # 4. 材料不足拒绝，零体素写入、零回执
    assert {:error, :insufficient_material} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 1, edits_unit.unit_id})

    assert material(w, {5, 3, 5}) == 0
    assert World.city_unit_receipts(w, "proj_reject", 1) == %{}

    # 给足材料后测“他人占用格”与“保护区”拒绝
    supply(w, 101, "p1_mat", %{11 => 200_000_000, 14 => 200_000_000, 19 => 200_000_000})
    supply(w, 202, "p202_mat", %{11 => 200_000_000})

    # 5. 他人占用格显式拒绝：角色 202 先在其中一个格位放置体素，角色 101 试图覆盖整单元必须拒绝且零回执
    p202 = actor(202, {6, 5, 6})

    conflict_unit = %{
      unit_id: "u_p202_claim",
      phase_id: "phase_1",
      kind: :edits,
      edits: [{{5, 3, 5}, 11}]
    }

    assert {:ok, _} =
             World.city_unit_intent(w, p202, {"other_proj", 1, "u_p202_claim"}, conflict_unit)

    assert material(w, {5, 3, 5}) == 11

    assert {:error, :occupied_by_other} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 1, edits_unit.unit_id})

    assert World.city_unit_receipts(w, "proj_reject", 1) == %{}

    # 6. 保护区拒绝（划定 :reserved 覆盖 [0..10, 0..15]）
    assert {:ok, _} =
             World.author_regions(w, [
               %{id: {1, 1}, holder: :reserved, min: {0, 0}, max: {10, 15}}
             ])

    assert {:error, :protected_region} =
             CityProject.execute_unit(srv, w, p1_near, {"proj_reject", 1, edits_unit.unit_id})

    assert World.city_unit_receipts(w, "proj_reject", 1) == %{}
  end

  test "两期多人+NPC 协同建城、材料守恒、幂等重放与冷重启无损恢复", %{
    world: w,
    world_opts: world_opts,
    project_srv: srv,
    house_hex: house_hex
  } do
    plan = build_two_phase_plan(house_hex)
    {:ok, summary} = CityProject.approve_project(srv, "qinglan_b1", 1, plan, w)
    assert length(summary.phases) == 2

    # 三个真实角色：玩家 A（1001）、玩家 B（1002）、NPC 工匠（2001）
    player_a = actor(1001, {6, 5, 8})
    player_b = actor(1002, {5, 5, 5})
    npc_c = actor(2001, {12, 4, 5})

    initial_11 = 200_000_000
    initial_14 = 200_000_000
    initial_19 = 200_000_000

    supply(w, 1001, "s_1001", %{11 => initial_11, 14 => initial_14})
    supply(w, 1002, "s_1002", %{11 => initial_11, 19 => initial_19})
    supply(w, 2001, "s_2001", %{11 => initial_11, 19 => initial_19})

    # 查询当前 World 目录的真实单宏格扣料额（用于精确库存守恒断言）
    macro_cost_11 = macro_cost(w, 1002, 11)
    macro_cost_19 = macro_cost(w, 1002, 19)

    # ---- Phase 1：玩家 A 完成全部整地与铺路单元 ----
    {:ok, st1} = CityProject.status(srv, "qinglan_b1", w)
    assert st1.active_phase == "phase_1"
    phase1_units = st1.available_units
    assert phase1_units != []
    assert Enum.all?(phase1_units, &(&1.kind == :edits))

    receipts_p1 =
      Enum.map(phase1_units, fn u ->
        # 将眼点置于本单元首个格旁确保在工具射程内
        {cx, cy, cz} = elem(hd(u.edits), 0)
        a = %{player_a | eye: {cx * 1.0, (cy + 1) * 1.0, cz * 1.0}}
        assert {:ok, receipt} = CityProject.execute_unit(srv, w, a, {"qinglan_b1", 1, u.unit_id})
        assert receipt.actor_cid == 1001
        receipt
      end)

    # 核对玩家 A 库存守恒（实际余额 == 初始余额 + 全部单元 material_delta 之和；铺路挖旧石回收可抵扣台地填石）
    expected_delta_11 = Enum.sum(Enum.map(receipts_p1, &Map.get(&1.material_delta, 11, 0)))
    expected_delta_14 = Enum.sum(Enum.map(receipts_p1, &Map.get(&1.material_delta, 14, 0)))
    assert expected_delta_14 < 0
    assert expected_delta_11 != 0
    assert balance(w, 1001, 11) == initial_11 + expected_delta_11
    assert balance(w, 1001, 14) == initial_14 + expected_delta_14

    # 核对台地与道路真实写入
    assert material(w, {5, 3, 5}) == 11
    assert material(w, {6, 2, 12}) == 14

    # Phase 1 全部有回执后，Phase 2 自动解锁（无需人工切换）
    {:ok, st2} = CityProject.status(srv, "qinglan_b1", w)
    assert st2.active_phase == "phase_2"

    assert Enum.sort(Enum.map(st2.available_units, & &1.unit_id)) == [
             "u_prefab_pl_house_a",
             "u_prefab_pl_house_b"
           ]

    # ---- Phase 2：玩家 B 建房 A，NPC C 经 NpcServer.Skills.CityBuild 共用同一入口建房 B ----
    assert {:ok, rec_a} =
             CityProject.execute_unit(srv, w, player_b, {"qinglan_b1", 1, "u_prefab_pl_house_a"})

    assert rec_a.kind == :prefab
    assert rec_a.actor_cid == 1002

    # 2×2×2 小屋：底层 4 格石(11) + 顶层 4 格木(19)
    assert balance(w, 1002, 11) == initial_11 - 4 * macro_cost_11
    assert balance(w, 1002, 19) == initial_19 - 4 * macro_cost_19

    # NPC 通过正式 Skill.run/3 共用同一施工键入口完成建筑 B
    npc_ctx = %{
      world: w,
      city_project_server: srv,
      actor: npc_c
    }

    assert {:ok, rec_b} =
             CityBuild.run(
               npc_ctx,
               %{
                 "project_id" => "qinglan_b1",
                 "plan_rev" => 1,
                 "unit_id" => "u_prefab_pl_house_b"
               },
               %{}
             )

    assert rec_b.kind == :prefab
    assert rec_b.actor_cid == 2001
    assert balance(w, 2001, 11) == initial_11 - 4 * macro_cost_11
    assert balance(w, 2001, 19) == initial_19 - 4 * macro_cost_19

    # 核对两栋建筑实落位
    assert material(w, {4, 4, 4}) == 11
    assert material(w, {4, 5, 4}) == 19
    assert material(w, {12, 3, 4}) == 11
    assert material(w, {12, 4, 4}) == 19

    # ---- 幂等重放验证（断线重试 / 重复提交零扣料、零 seq 增长） ----
    seq_before_replay = World.seq(w)
    bal_b_11 = balance(w, 1002, 11)
    bal_a_11 = balance(w, 1001, 11)

    assert {:ok, ^rec_a} =
             CityProject.execute_unit(srv, w, player_b, {"qinglan_b1", 1, "u_prefab_pl_house_a"})

    first_p1 = hd(phase1_units)
    first_rec_p1 = hd(receipts_p1)

    assert {:ok, ^first_rec_p1} =
             World.city_unit_intent(w, player_a, {"qinglan_b1", 1, first_p1.unit_id}, first_p1)

    assert World.seq(w) == seq_before_replay
    assert balance(w, 1002, 11) == bal_b_11
    assert balance(w, 1001, 11) == bal_a_11

    {:ok, st_done} = CityProject.status(srv, "qinglan_b1", w)
    assert st_done.active_phase == :completed
    assert st_done.progress.completed == st_done.progress.total
    assert st_done.progress.percent == 100.0

    # ---- 真实冷重启 World + 重建 CityProject：进度 100% 纯从 World 持久回执无损恢复 ----
    stop_supervised!(:city_b_world)
    stop_supervised!(:city_b_project)

    w2 = start_supervised!({World, world_opts}, id: :city_b_world)
    srv2 = start_supervised!({CityProject, name: nil}, id: :city_b_project)

    # 重启后的 CityProject 仅重新挂载同一批准修订（不迁移任何进程内存状态），直接从 World 持久回执派生进度
    {:ok, _} =
      CityProject.approve_project(srv2, "qinglan_b1", 1, plan, w2,
        compiled: %{
          plan_id: plan.plan_id,
          source_seq: 0,
          bounds_macro_xyz: plan.bounds_macro_xyz,
          edits: Enum.flat_map(phase1_units, & &1.edits),
          prefabs:
            Enum.map(plan.placements, fn pl ->
              %{
                id: pl.id,
                definition_id: Base.decode16!(pl.prefab_id, case: :mixed),
                anchor_micro: pl.anchor_micro,
                orientation: pl.orientation_24,
                phase_id: pl.phase_id
              }
            end),
          earthwork_summary: %{cut_cells: 0, fill_cells: 0, net_fill_cells: 0},
          diagnostics: %{skipped_optional: []}
        }
      )

    {:ok, st_restarted} = CityProject.status(srv2, "qinglan_b1", w2)
    assert st_restarted.active_phase == :completed
    assert st_restarted.progress.completed == summary.total_units
    assert st_restarted.progress.total == summary.total_units
    assert st_restarted.available_units == []

    # 核对冷重启后体素、实例与全部角色库存余额完全守恒
    assert material(w2, {5, 3, 5}) == 11
    assert material(w2, {6, 2, 12}) == 14
    assert material(w2, {4, 4, 4}) == 11
    assert material(w2, {12, 4, 4}) == 19
    assert balance(w2, 1001, 11) == initial_11 + expected_delta_11
    assert balance(w2, 1002, 11) == initial_11 - 4 * macro_cost_11
    assert balance(w2, 2001, 11) == initial_11 - 4 * macro_cost_11
  end
end
