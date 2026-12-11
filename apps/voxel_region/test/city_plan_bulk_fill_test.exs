defmodule VoxelRegion.CityPlanBulkFillTest do
  @moduledoc """
  城市规划 P3 批量填装辅助、CLI 子命令与导出基线测试（设计稿 v3 §8 P3）。

  验证契约：
  1. 既有手工绑定 `placements[]` 绝对保留、绝不覆盖；
  2. 未绑定白模按坊区 `zone` 确定性生成普通 `placements[]`，且 `anchor_micro`
     依 `VoxelRegion.Prefab` 基底 `min_y` 精确坐落于白模底面；
  3. 重复执行两次输出逐字节完全一致；
  4. 规则中出现未知 `prefab_id` 时显式报错，不静默兜底；
  5. `Cli.run(["bulk-fill", ...])` + `Cli.run(["compile", ...])` + `Cli.run(["export-override", ...])`
     全链路通过并返回耗时基线。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.{BulkFill, Cli, Compiler}
  alias VoxelRegion.Prefab

  defp make_prefab(min_y, mat) do
    def_map = %{
      cells: [],
      macro_cells: [{{0, min_y, 0}, mat}, {{1, min_y, 0}, mat}, {{0, min_y + 1, 0}, mat}],
      children: []
    }

    bytes = Prefab.encode(def_map)
    {:ok, id, compiled} = Prefab.compile(bytes, %{})
    {id, Base.encode16(id, case: :lower), bytes, compiled}
  end

  defp base_plan(manual_hex) do
    {:ok, plan} =
      CityPlan.new(%{
        schema_version: 1,
        plan_id: "p3_bulk_demo",
        display_name: "青溪批量填装示范城",
        geo_anchor: %{
          sekai_world_fingerprint_hex: String.duplicate("a", 64),
          sekai_settlement_id: 7,
          sekai_generator_version: 9,
          source_window_m: [64.0, 64.0],
          target_world_key: "qinglan_p3",
          target_frame: "world",
          voxim_content_version_hex: "4ecf1f7864707144",
          origin_macro: [0, 10, 0],
          basis_2x2: [[1, 0], [0, 1]],
          elevation_datum: "world_surface",
          elevation_offset_m: 0
        },
        bounds_macro_xyz: [[0, 0, 0], [64, 32, 64]],
        phases: [%{id: "p1", label: "一期", order: 1}],
        earthworks: [
          %{
            id: "ew_pad",
            kind: "terrace_pad",
            phase_id: "p1",
            polygon_xz: [[2.0, 2.0], [60.0, 2.0], [60.0, 60.0], [2.0, 60.0]],
            target_y: 10,
            surface_material: 10,
            fill_material: 11,
            edge_mode: "retaining_wall"
          }
        ],
        networks: %{
          nodes: [
            %{id: "n_gate", pos_xz: [30.0, 58.0], y_override: 10, kind: "gate", label_zh: "南门"}
          ],
          road_edges: [],
          linear_chains: []
        },
        districts: [
          %{
            id: "d_market",
            name_zh: "商肆坊",
            zone: "merchant",
            polygons_xz: [[[4.0, 4.0], [30.0, 4.0], [30.0, 56.0], [4.0, 56.0]]],
            anchor_xz: [16.0, 30.0],
            is_inner: true
          },
          %{
            id: "d_craft",
            name_zh: "百工坊",
            zone: "craftsmen",
            polygons_xz: [[[32.0, 4.0], [58.0, 4.0], [58.0, 56.0], [32.0, 56.0]]],
            anchor_xz: [44.0, 30.0],
            is_inner: true
          }
        ],
        lots: [
          %{
            id: "l_manual",
            district_id: "d_market",
            footprint_xz: [[8.0, 8.0], [16.0, 8.0], [16.0, 16.0], [8.0, 16.0]],
            front_dir: 0,
            max_height_m: 12,
            phase_id: "p1"
          },
          %{
            id: "l_auto_market",
            district_id: "d_market",
            footprint_xz: [[8.0, 26.0], [16.0, 26.0], [16.0, 34.0], [8.0, 34.0]],
            front_dir: 1,
            max_height_m: 12,
            phase_id: "p1"
          },
          %{
            id: "l_auto_craft",
            district_id: "d_craft",
            footprint_xz: [[38.0, 26.0], [46.0, 26.0], [46.0, 34.0], [38.0, 34.0]],
            front_dir: 2,
            max_height_m: 12,
            phase_id: "p1"
          }
        ],
        massings: [
          %{
            id: "m_manual",
            lot_id: "l_manual",
            bounds_macro_xyz: [[8, 11, 8], [16, 18, 16]],
            orientation_4: 0,
            label_zh: "手工主堂",
            phase_id: "p1"
          },
          %{
            id: "m_auto_market",
            lot_id: "l_auto_market",
            bounds_macro_xyz: [[8, 11, 26], [16, 18, 34]],
            orientation_4: 1,
            label_zh: "待填商铺",
            phase_id: "p1"
          },
          %{
            id: "m_auto_craft",
            lot_id: "l_auto_craft",
            bounds_macro_xyz: [[38, 11, 26], [46, 18, 34]],
            orientation_4: 2,
            label_zh: "待填工坊",
            phase_id: "p1"
          }
        ],
        placements: [
          %{
            id: "pl_manual_keep",
            lot_id: "l_manual",
            prefab_id: manual_hex,
            anchor_micro: [12 * 8, 11 * 8, 12 * 8],
            orientation_24: 0,
            plinth_policy: %{kind: "auto_plinth", material: 10, max_depth_m: 8},
            required: true,
            phase_id: "p1"
          }
        ]
      })

    plan
  end

  test "保留手工选型、按基底 min_y 精确落座、确定性一致并拒绝未知 prefab" do
    {id_manual, hex_manual, _b0, comp_manual} = make_prefab(0, 10)

    # 含 -2 基座的建筑：bounds y0=11 时，anchor_y 必须等于 11 - (-2) = 13，使底脚齐平落于 y=11。
    {id_shop, hex_shop, _b1, comp_shop} = make_prefab(-2, 14)
    {id_forge, hex_forge, _b2, comp_forge} = make_prefab(-1, 19)

    catalog = %{id_manual => comp_manual, id_shop => comp_shop, id_forge => comp_forge}
    plan = base_plan(hex_manual)
    rules = %{"merchant" => [hex_shop], "craftsmen" => [hex_forge]}

    {:ok, filled1, s1} = BulkFill.fill(plan, catalog, rules, required: true)
    {:ok, filled2, s2} = BulkFill.fill(plan, catalog, rules, required: true)

    assert s1 == %{added: 2, skipped_already_bound: 1, skipped_no_rule: 0, total_placements: 3}
    assert s1 == s2
    assert CityPlan.to_json(filled1) == CityPlan.to_json(filled2)

    # 手工绑定原样保留
    manual_pl = Enum.find(filled1.placements, &(&1.id == "pl_manual_keep"))
    assert manual_pl.prefab_id == hex_manual

    # 商铺基底 min_y=-2，y0=11 => anchor_y = 13 => micro_y = 104
    shop_pl = Enum.find(filled1.placements, &(&1.lot_id == "l_auto_market"))
    assert shop_pl.prefab_id == hex_shop
    assert shop_pl.anchor_micro == {12 * 8, 13 * 8, 30 * 8}
    assert shop_pl.orientation_24 == 1

    # 工坊基底 min_y=-1，y0=11 => anchor_y = 12 => micro_y = 96
    forge_pl = Enum.find(filled1.placements, &(&1.lot_id == "l_auto_craft"))
    assert forge_pl.prefab_id == hex_forge
    assert forge_pl.anchor_micro == {42 * 8, 12 * 8, 30 * 8}
    assert forge_pl.orientation_24 == 2

    # 批量填充产物可直接通过 Compiler 零冲突编译
    cells =
      for x <- 0..63, z <- 0..63, y <- 0..31, into: %{} do
        {{x, y, z}, if(y <= 10, do: {11, <<>>}, else: {0, <<>>})}
      end

    site = Compiler.site_from_parcel(%{seq: 1, box: {{0, 0, 0}, {64, 32, 64}}, cells: cells})
    assert {:ok, compiled} = Compiler.compile(filled1, site, catalog)
    assert length(compiled.prefabs) == 3
    assert compiled.diagnostics.skipped_optional == []

    # 规则含未知 prefab 必须显式报错
    bad_rules = %{"merchant" => [String.duplicate("f", 64)]}
    assert {:error, {:unknown_prefab_in_rules, _}} = BulkFill.fill(plan, catalog, bad_rules)
  end

  test "CLI bulk-fill + compile + export-override 端到端闭环" do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "p3_cli_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    prefab_dir = Path.join(tmp, "prefabs")
    File.mkdir_p!(prefab_dir)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {_id0, hex_manual, b0, _} = make_prefab(0, 10)
    {_id1, hex_shop, b1, _} = make_prefab(-2, 14)
    {_id2, hex_forge, b2, _} = make_prefab(-1, 19)
    File.write!(Path.join(prefab_dir, "manual.vxpd"), b0)
    File.write!(Path.join(prefab_dir, "shop.vxpd"), b1)
    File.write!(Path.join(prefab_dir, "forge.vxpd"), b2)

    plan = base_plan(hex_manual)
    plan_path = Path.join(tmp, "plan.json")
    filled_path = Path.join(tmp, "filled.json")
    rules_path = Path.join(tmp, "rules.json")
    override_path = Path.join(tmp, "override.json")

    {:ok, plan_json} = CityPlan.to_json(plan)
    File.write!(plan_path, plan_json)

    File.write!(
      rules_path,
      Jason.encode!(%{"merchant" => [hex_shop], "craftsmen" => [hex_forge]})
    )

    assert {:ok, %{added: 2, total_placements: 3}} =
             Cli.run([
               "bulk-fill",
               plan_path,
               "--prefab-dir",
               prefab_dir,
               "--rules",
               rules_path,
               "--required",
               "--out",
               filled_path
             ])

    assert {:ok, %{status: "ok", prefabs_count: 3, compile_ms: ms}} =
             Cli.run([
               "compile",
               filled_path,
               "--flat-y",
               "10",
               "--prefab-dir",
               prefab_dir
             ])

    assert is_integer(ms) and ms >= 0

    # 改名后导出局部回写补丁
    edited_plan = %{plan | display_name: "青溪示范新城"}
    edited_path = Path.join(tmp, "edited.json")
    {:ok, edited_json} = CityPlan.to_json(edited_plan)
    File.write!(edited_path, edited_json)

    assert {:ok, %{status: "ok", city_name_zh: "青溪示范新城"}} =
             Cli.run(["export-override", plan_path, edited_path, "--out", override_path])

    assert File.exists?(override_path)
  end
end
