defmodule MmoContracts.CityPlanTest do
  @moduledoc """
  城市规划 P0 纯契约测试（遵循 `Voxim/Docs/Testing.md` §2.1）。

  覆盖契约：
  - `GeoAnchor` 正交 2×2 带符号置换基校验（含手性反射与剪切拒绝）、非对称带标高窗口手算点/朝向/绕序/宏微格量化与逆变换往返；
  - `CityPlan` v1 JSON 编解码与单次信任边界校验（含 `nodes[].id` 桥/门显式拓扑、3D `bounds_macro_xyz`、64-hex Sekai 指纹与 16-hex Voxim CV 分离）；
  - `CityLocalOverride` v1 校验与通过 `GeoAnchor` 反变换回写未量化 Sekai 坐标。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.CityPlan
  alias MmoContracts.CityPlan.{GeoAnchor, LocalOverride}

  @sekai_fp String.duplicate("a", 64)
  @voxim_cv "4e3884197a1eb247"
  @prefab_sha String.duplicate("b", 64)

  defp sample_anchor_map(overrides \\ %{}) do
    Map.merge(
      %{
        "sekai_world_fingerprint_hex" => @sekai_fp,
        "sekai_settlement_id" => 42,
        "sekai_generator_version" => 9,
        "source_window_m" => [1000.0, 700.0],
        "target_world_key" => "galaxia_island",
        "target_frame" => "island_local",
        "voxim_content_version_hex" => @voxim_cv,
        "origin_macro" => [120, 400, -300],
        "basis_2x2" => [[1, 0], [0, -1]],
        "elevation_datum" => "world_surface",
        "elevation_offset_m" => -10
      },
      overrides
    )
  end

  defp sample_plan_map(overrides \\ %{}) do
    Map.merge(
      %{
        "schema_version" => 1,
        "plan_id" => "galaxia_palmin_p0",
        "display_name" => "帕尔明小场址",
        "geo_anchor" => sample_anchor_map(),
        "bounds_macro_xyz" => [[0, 380, -600], [600, 480, 0]],
        "phases" => [
          %{"id" => "p1_earthworks", "label" => "整地", "order" => 1},
          %{"id" => "p2_networks", "label" => "路墙桥", "order" => 2},
          %{"id" => "p3_buildings", "label" => "建筑", "order" => 3}
        ],
        "earthworks" => [
          %{
            "id" => "ew_plaza",
            "kind" => "terrace_pad",
            "phase_id" => "p1_earthworks",
            "polygon_xz" => [[100.0, -320.0], [140.0, -320.0], [140.0, -280.0], [100.0, -280.0]],
            "target_y" => 404,
            "surface_material" => 14,
            "fill_material" => 11,
            "edge_mode" => "retaining_wall"
          }
        ],
        "networks" => %{
          "nodes" => [
            %{
              "id" => "n_gate_east",
              "pos_xz" => [220.5, -300.25],
              "y_override" => nil,
              "kind" => "gate",
              "label_zh" => "东桥门"
            },
            %{
              "id" => "n_bh_west",
              "pos_xz" => [240.0, -300.25],
              "y_override" => 404,
              "kind" => "bridgehead",
              "label_zh" => nil
            },
            %{
              "id" => "n_bh_east",
              "pos_xz" => [280.0, -300.25],
              "y_override" => 404,
              "kind" => "bridgehead",
              "label_zh" => nil
            }
          ],
          "road_edges" => [
            %{
              "id" => "r_east_arterial",
              "from_node_id" => "n_gate_east",
              "to_node_id" => "n_bh_west",
              "control_points" => [[220.5, -300.25], [240.0, -300.25]],
              "kind" => "major_arterial",
              "width_m" => 8.0,
              "paving_material" => 14,
              "stair_slope_deg" => 18.0,
              "bridge_prefab_id" => nil,
              "phase_id" => "p2_networks",
              "entry_label" => "往 诺苏尼尔"
            },
            %{
              "id" => "r_east_bridge",
              "from_node_id" => "n_bh_west",
              "to_node_id" => "n_bh_east",
              "control_points" => [[240.0, -300.25], [280.0, -300.25]],
              "kind" => "bridge",
              "width_m" => 8.0,
              "paving_material" => 11,
              "stair_slope_deg" => 12.0,
              "bridge_prefab_id" => @prefab_sha,
              "phase_id" => "p2_networks",
              "entry_label" => nil
            }
          ],
          "linear_chains" => [
            %{
              "id" => "wall_main",
              "kind" => "wall",
              "points" => [[220.5, -350.0], [220.5, -250.0], [80.0, -250.0], [80.0, -350.0]],
              "closed" => true,
              "waterfront_flags" => [false, false, true, false],
              "segment_prefab_id" => nil,
              "corner_prefab_id" => nil,
              "tower_prefab_id" => nil,
              "spacing_m" => 56.0,
              "gate_openings" => [
                %{
                  "node_id" => "n_gate_east",
                  "segment_index" => 0,
                  "width_m" => 8.0,
                  "gate_prefab_id" => nil
                }
              ],
              "phase_id" => "p2_networks"
            }
          ]
        },
        "districts" => [
          %{
            "id" => "d_smith",
            "name_zh" => "铁匠坊",
            "zone" => "craftsmen",
            "polygons_xz" => [
              [[110.0, -330.0], [150.0, -330.0], [150.0, -300.0], [110.0, -300.0]]
            ],
            "anchor_xz" => [130.0, -315.0],
            "is_inner" => true
          }
        ],
        "lots" => [
          %{
            "id" => "lot_0",
            "district_id" => "d_smith",
            "footprint_xz" => [[112.0, -328.0], [128.0, -328.0], [128.0, -312.0], [112.0, -312.0]],
            "front_dir" => 0,
            "max_height_m" => 24,
            "phase_id" => "p3_buildings"
          }
        ],
        "massings" => [
          %{
            "id" => "m_0",
            "lot_id" => "lot_0",
            "bounds_macro_xyz" => [[112, 404, -328], [128, 420, -312]],
            "orientation_4" => 1,
            "label_zh" => "锻造工坊白模",
            "phase_id" => "p3_buildings"
          }
        ],
        "placements" => [
          %{
            "id" => "pl_0",
            "lot_id" => "lot_0",
            "prefab_id" => @prefab_sha,
            "anchor_micro" => [896, 3232, -2624],
            "orientation_24" => 1,
            "plinth_policy" => %{"kind" => "auto_plinth", "material" => 11, "max_depth_m" => 8},
            "required" => true,
            "phase_id" => "p3_buildings"
          }
        ]
      },
      overrides
    )
  end

  defp signed_area_2x(points) do
    pairs = Enum.zip(points, tl(points) ++ [hd(points)])

    Enum.reduce(pairs, 0.0, fn {{x0, y0}, {x1, y1}}, acc ->
      acc + (x0 * y1 - x1 * y0)
    end)
  end

  describe "GeoAnchor 正交 2×2 带符号置换基与手算往返" do
    test "非对称带标高窗口东南点、det=-1 反射绕序、朝向角与宏微格量化严格匹配手算值" do
      assert {:ok, anchor} = GeoAnchor.new(sample_anchor_map())
      assert GeoAnchor.determinant(anchor) == -1

      # 东南点 (812.5, 520.25)，高程 14.375 m
      {tx, ty, tz} = GeoAnchor.forward_point_3d(anchor, {812.5, 14.375, 520.25})
      assert_in_delta tx, 432.5, 1.0e-9
      assert_in_delta ty, 404.375, 1.0e-9
      assert_in_delta tz, -470.25, 1.0e-9

      # 宏格与微格量化（含负坐标 floor 恒等式 floor_div(micro, 8) == macro）
      assert GeoAnchor.quantize_macro({tx, ty, tz}) == {432, 404, -471}
      assert GeoAnchor.quantize_micro({tx, ty, tz}) == {3460, 3235, -3762}
      assert Integer.floor_div(-3762, 8) == -471

      # 逆变换 0 误差往返
      assert {:ok, {sx, se, sy}} = GeoAnchor.inverse_point_3d(anchor, {tx, ty, tz})
      assert_in_delta sx, 812.5, 1.0e-9
      assert_in_delta se, 14.375, 1.0e-9
      assert_in_delta sy, 520.25, 1.0e-9

      # 朝向角：东偏南 30° (+pi/6) 经南向反射后为 -pi/6，逆变换回到 +pi/6
      angle = :math.pi() / 6.0
      target_angle = GeoAnchor.forward_angle(anchor, angle)
      assert_in_delta target_angle, -:math.pi() / 6.0, 1.0e-9
      assert_in_delta GeoAnchor.inverse_angle(anchor, target_angle), angle, 1.0e-9

      # 非对称三角形绕序：det = -1 时自动翻转顶点顺序，保持有向面积同号
      src_poly = [{510.0, 360.0}, {530.0, 360.0}, {510.0, 390.0}]
      assert_in_delta signed_area_2x(src_poly), 600.0, 1.0e-9

      dst_poly = GeoAnchor.forward_polygon_xz(anchor, src_poly)
      assert dst_poly == [{130.0, -340.0}, {150.0, -310.0}, {130.0, -310.0}]
      assert_in_delta signed_area_2x(dst_poly), 600.0, 1.0e-9

      assert GeoAnchor.inverse_polygon_xz(anchor, dst_poly) == src_poly
    end

    test "fixed_y 标高基准把所有源高程投到固定基准面，反变换返回 :fixed_datum" do
      assert {:ok, anchor} =
               GeoAnchor.new(
                 sample_anchor_map(%{
                   "origin_macro" => [0, 20, 0],
                   "elevation_datum" => "fixed_y",
                   "elevation_offset_m" => 10
                 })
               )

      {_, ty, _} = GeoAnchor.forward_point_3d(anchor, {500.0, 123.4, 350.0})
      assert ty == 30.0

      assert {:error, :non_invertible_fixed_y} =
               GeoAnchor.inverse_point_3d(anchor, {0.0, 30.0, 0.0})
    end

    test "显式拒绝剪切矩阵、缩放矩阵、零矩阵与错误长度的指纹/CV" do
      # 剪切矩阵 det == 1，但不是带符号置换矩阵，必须拒绝
      assert {:error, :invalid_basis_2x2} =
               GeoAnchor.new(sample_anchor_map(%{"basis_2x2" => [[1, 1], [0, 1]]}))

      # 缩放矩阵拒绝
      assert {:error, :invalid_basis_2x2} =
               GeoAnchor.new(sample_anchor_map(%{"basis_2x2" => [[2, 0], [0, 1]]}))

      # 零矩阵拒绝
      assert {:error, :invalid_basis_2x2} =
               GeoAnchor.new(sample_anchor_map(%{"basis_2x2" => [[0, 0], [0, 0]]}))

      # Sekai 指纹必须是 64 位小写 hex（不是 16 位）
      assert {:error, :invalid_sekai_fingerprint} =
               GeoAnchor.new(sample_anchor_map(%{"sekai_world_fingerprint_hex" => @voxim_cv}))

      # Voxim CV 必须是 16 位小写 hex（不是 64 位）
      assert {:error, :invalid_voxim_content_version} =
               GeoAnchor.new(sample_anchor_map(%{"voxim_content_version_hex" => @sekai_fp}))
    end
  end

  describe "CityPlan v1 校验与 JSON 往返" do
    test "合法 CityPlan v1 经 JSON 编解码往返逐字段一致" do
      assert {:ok, plan} = CityPlan.new(sample_plan_map())
      assert {:ok, json} = CityPlan.to_json(plan)
      assert {:ok, decoded} = CityPlan.from_json(json)
      assert decoded == plan
    end

    test "显式拒绝断链节点、桥梁未接 bridgehead、墙门洞未接 gate、非法 phase 与非正 3D 盒" do
      # 道路引用不存在的节点
      bad_road =
        put_in(sample_plan_map(), ["networks", "road_edges"], [
          %{
            "id" => "r_bad",
            "from_node_id" => "n_missing",
            "to_node_id" => "n_bh_west",
            "control_points" => [[0.0, 0.0], [10.0, 0.0]],
            "kind" => "major_arterial",
            "width_m" => 6.0,
            "paving_material" => 14,
            "stair_slope_deg" => 18.0,
            "bridge_prefab_id" => nil,
            "phase_id" => "p2_networks",
            "entry_label" => nil
          }
        ])

      assert {:error, {:unknown_node, "n_missing"}} = CityPlan.new(bad_road)

      # 桥梁边连接到非 bridgehead 节点
      bad_bridge =
        put_in(sample_plan_map(), ["networks", "road_edges"], [
          %{
            "id" => "r_bad_bridge",
            "from_node_id" => "n_gate_east",
            "to_node_id" => "n_bh_east",
            "control_points" => [[220.5, -300.25], [280.0, -300.25]],
            "kind" => "bridge",
            "width_m" => 8.0,
            "paving_material" => 11,
            "stair_slope_deg" => 12.0,
            "bridge_prefab_id" => nil,
            "phase_id" => "p2_networks",
            "entry_label" => nil
          }
        ])

      assert {:error, {:bridge_requires_bridgehead, "r_bad_bridge", "n_gate_east"}} =
               CityPlan.new(bad_bridge)

      # 墙链门洞指向非 gate 节点
      bad_gate =
        put_in(sample_plan_map(), ["networks", "linear_chains"], [
          %{
            "id" => "wall_bad",
            "kind" => "wall",
            "points" => [[0.0, 0.0], [10.0, 0.0]],
            "closed" => false,
            "waterfront_flags" => [false],
            "segment_prefab_id" => nil,
            "corner_prefab_id" => nil,
            "tower_prefab_id" => nil,
            "spacing_m" => 56.0,
            "gate_openings" => [
              %{
                "node_id" => "n_bh_west",
                "segment_index" => 0,
                "width_m" => 6.0,
                "gate_prefab_id" => nil
              }
            ],
            "phase_id" => "p2_networks"
          }
        ])

      assert {:error, {:gate_opening_requires_gate_node, "wall_bad", "n_bh_west"}} =
               CityPlan.new(bad_gate)

      # 倒置 3D 盒拒绝
      assert {:error, :invalid_bounds_macro_xyz} =
               CityPlan.new(
                 sample_plan_map(%{"bounds_macro_xyz" => [[10, 10, 10], [10, 20, 20]]})
               )

      # 未知分期拒绝
      bad_phase =
        put_in(sample_plan_map(), ["earthworks"], [
          %{
            "id" => "ew_bad",
            "kind" => "terrace_pad",
            "phase_id" => "p99_unknown",
            "polygon_xz" => [[0.0, 0.0], [10.0, 0.0], [10.0, 10.0]],
            "target_y" => 400,
            "surface_material" => 14,
            "fill_material" => 11,
            "edge_mode" => "retaining_wall"
          }
        ])

      assert {:error, {:unknown_phase, "p99_unknown"}} = CityPlan.new(bad_phase)

      # 非法水位（water_y < bed_y）必须返回标准 {:error, :invalid_water_below_bed} 二元元组
      bad_water =
        put_in(sample_plan_map(), ["earthworks"], [
          %{
            "id" => "ew_bad_canal",
            "kind" => "channel_basin",
            "phase_id" => "p1_earthworks",
            "points_xz" => [[0.0, 0.0], [10.0, 0.0]],
            "width_m" => 4.0,
            "bed_y" => 10,
            "water_y" => 8,
            "bank_material" => 11
          }
        ])

      assert {:error, :invalid_water_below_bed} = CityPlan.new(bad_water)
    end
  end

  describe "CityLocalOverride v1 逆变换回写" do
    test "未量化坐标经 GeoAnchor 逆变换回写后经 JSON 往返一致且保持 Sekai 窗口边界校验" do
      assert {:ok, plan} = CityPlan.new(sample_plan_map())

      # n_gate_east 在目标帧为 (220.5, -300.25) -> 逆变换回 Sekai 窗口:
      # ux = 220.5 - 120 = +100.5 -> dx_e = +100.5 -> x_m = 600.5
      # uz = -300.25 - (-300) = -0.25 -> dy_s = (-1)*(-0.25) = +0.25 -> y_m = 350.25
      assert {:ok, override} =
               LocalOverride.from_plan_changes(plan, %{
                 city_name_zh: "新帕尔明",
                 gate_overrides: [
                   %{
                     gate_index: 0,
                     node_id: "n_gate_east",
                     angle_target_rad: 0.0,
                     name_zh: "青岚东门"
                   }
                 ],
                 district_renames: [%{district_index: 0, name_zh: "玄铁工坊"}]
               })

      [gate] = override.gate_overrides
      assert_in_delta elem(gate.position_m, 0), 600.5, 1.0e-9
      assert_in_delta elem(gate.position_m, 1), 350.25, 1.0e-9
      assert gate.name_zh == "青岚东门"

      assert {:ok, json} = LocalOverride.to_json(override)
      assert {:ok, decoded} = LocalOverride.from_json(json)
      assert decoded == override
    end
  end
end
