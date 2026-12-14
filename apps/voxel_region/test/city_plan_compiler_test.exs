defmodule VoxelRegion.CityPlanCompilerTest do
  @moduledoc """
  城市规划单点编译器纯算法单测（遵循 `Voxim/Docs/Testing.md` §2.1 与设计稿 v3 §8 P2）。

  不启动数据库、网络或 World 进程；只证明纯输入 → 输出语义：
  - 同输入两次编译逐项/逐字节完全相等；
  - 斜坡台地（`terrace_pad`）挖填方手算账本精确匹配；
  - 斜坡建筑 `auto_plinth` 逐列下延深度手算匹配（含 `max_depth_m` 封顶）；
  - 城墙 `gate_openings -> nodes[].id` 留出通行门洞与独立 `bridge` 边跨桥桥面/桥墩；
  - `required: true` 冲突显式报错、`required: false` 跳过并记入诊断。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.Compiler
  alias VoxelRegion.Prefab

  @voxim_cv "4e3884197a1eb247"

  defp make_compiled_prefab(definition) do
    bytes = Prefab.encode(definition)
    id = :crypto.hash(:sha256, bytes)
    {:ok, catalog} = Prefab.publish(%{id => definition})
    {id, Base.encode16(id, case: :lower), Map.fetch!(catalog, id)}
  end

  # 构造斜坡测试场地：box = [0, 20) x [8, 24) x [0, 20)
  # 地表高程按 x 线性变化：surface_y(x, z) = 10 + div(x, 4)（x=0..3 -> 10, 4..7 -> 11, 8..11 -> 12, 12..15 -> 13, 16..19 -> 14）
  defp sloped_site do
    box = {{0, 8, 0}, {20, 24, 20}}

    cells =
      for x <- 0..19, z <- 0..19, y <- 8..23, into: %{} do
        sy = 10 + div(x, 4)
        mat = if y <= sy, do: 11, else: 0
        {{x, y, z}, {mat, <<>>}}
      end

    Compiler.site_from_parcel(%{seq: 7, box: box, cells: cells})
  end

  defp base_plan_attrs(overrides) do
    Map.merge(
      %{
        "schema_version" => 1,
        "plan_id" => "compiler_unit_p2",
        "display_name" => "编译器手算样例",
        "geo_anchor" => %{
          "sekai_world_fingerprint_hex" => nil,
          "sekai_settlement_id" => nil,
          "sekai_generator_version" => nil,
          "source_window_m" => [20.0, 20.0],
          "target_world_key" => "test_world",
          "target_frame" => "world",
          "voxim_content_version_hex" => @voxim_cv,
          "origin_macro" => [10, 10, 10],
          "basis_2x2" => [[1, 0], [0, 1]],
          "elevation_datum" => "world_surface",
          "elevation_offset_m" => 0
        },
        "bounds_macro_xyz" => [[0, 8, 0], [20, 24, 20]],
        "phases" => [
          %{"id" => "p1", "label" => "整地", "order" => 1},
          %{"id" => "p2", "label" => "路墙桥", "order" => 2},
          %{"id" => "p3", "label" => "建筑", "order" => 3}
        ],
        "earthworks" => [],
        "networks" => %{"nodes" => [], "road_edges" => [], "linear_chains" => []},
        "districts" => [],
        "lots" => [],
        "massings" => [],
        "placements" => []
      },
      overrides
    )
  end

  test "同输入确定性编译逐字节相等，且斜坡台地挖填方手算精确匹配" do
    # 矩形台地 x ∈ [2, 14] (x=2..13 在严格内部或边上，取闭区间 [2,13]x[2,5] 4 行):
    # 为手算精确，取 x ∈ [2.0, 13.0] × z ∈ [2.0, 5.0]（格心 x+0.5, z+0.5 落在 [2,13]×[2,5] => x=2..12 共11列, z=2..4 共3行）
    # x=2,3: sy=10 -> 填 2 格/列 (y=11 填料10, y=12 面料14) => 2*3*2 = 12 填
    # x=4..7 (4列): sy=11 -> 填 1 格/列 (y=12 面料14) => 4*3*1 = 12 填
    # x=8..11 (4列): sy=12 -> 挖0填0，表层 y=12 改面料 14（置换，不计净增填方）
    # x=12 (1列): sy=13 -> 挖 y=13 (3 格挖方)，表层 y=12 改面料 14
    {:ok, plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "earthworks" => [
            %{
              "id" => "ew_pad",
              "kind" => "terrace_pad",
              "phase_id" => "p1",
              "polygon_xz" => [[2.0, 2.0], [13.0, 2.0], [13.0, 5.0], [2.0, 5.0]],
              "target_y" => 12,
              "surface_material" => 14,
              "fill_material" => 10,
              "edge_mode" => "retaining_wall"
            }
          ]
        })
      )

    site = sloped_site()
    assert {:ok, c1} = Compiler.compile(plan, site, %{})
    assert {:ok, c2} = Compiler.compile(plan, site, %{})
    assert :erlang.term_to_binary(c1) == :erlang.term_to_binary(c2)

    edits_map = Map.new(c1.edits)
    # x=2,z=2 原 sy=10 -> y=11 填10，y=12 填14
    assert edits_map[{2, 11, 2}] == 10
    assert edits_map[{2, 12, 2}] == 14
    # x=12,z=2 原 sy=13 -> y=13 挖空为 0，y=12 改面料 14
    assert edits_map[{12, 13, 2}] == 0
    assert edits_map[{12, 12, 2}] == 14
    # 精确挖填方：填 24 格，挖 3 格，净填 21 格
    assert c1.earthwork_summary == %{cut_cells: 3, fill_cells: 24, net_fill_cells: 21}
  end

  test "斜坡 auto_plinth 逐列下延深度手算匹配（含 max_depth_m 封顶）" do
    # 2x1 宏格木屋底面在宏格 (3, 14, 10) 与 (12, 14, 10) 附近 -> 做一个 3x1 长条木块 (0,0,0),(1,0,0),(2,0,0)
    # 锚在 macro (3, 14, 10) => micro (24, 112, 80)
    # 占用宏格:
    #   (3, 14, 10): sy = 10 -> 需要下延 y=13, 12, 11（3 格，恰触 max_depth_m = 3，停止）
    #   (4, 14, 10): sy = 11 -> 需要下延 y=13, 12（2 格）
    #   (5, 14, 10): sy = 11 -> 需要下延 y=13, 12（2 格）
    # 再放一栋在 macro (16, 14, 10): sy = 14 -> 脚下已有实心格，下延 0 格
    {id_bin, id_hex, compiled_def} =
      make_compiled_prefab(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, 19}, {{1, 0, 0}, 19}, {{2, 0, 0}, 19}],
        children: []
      })

    {:ok, plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "placements" => [
            %{
              "id" => "pl_slope",
              "lot_id" => nil,
              "prefab_id" => id_hex,
              "anchor_micro" => [24, 112, 80],
              "orientation_24" => 0,
              "plinth_policy" => %{"kind" => "auto_plinth", "material" => 10, "max_depth_m" => 3},
              "required" => true,
              "phase_id" => "p3"
            },
            %{
              "id" => "pl_flat",
              "lot_id" => nil,
              "prefab_id" => id_hex,
              "anchor_micro" => [128, 120, 80],
              "orientation_24" => 0,
              "plinth_policy" => %{"kind" => "auto_plinth", "material" => 10, "max_depth_m" => 3},
              "required" => true,
              "phase_id" => "p3"
            }
          ]
        })
      )

    # pl_flat 在 macro (16, 15, 10), sy=14 => 紧贴地面，0 格基座；pl_slope 填 3 + 2 + 2 = 7 格基座
    assert {:ok, compiled} = Compiler.compile(plan, sloped_site(), %{id_bin => compiled_def})
    edits_map = Map.new(compiled.edits)

    assert edits_map[{3, 13, 10}] == 10
    assert edits_map[{3, 12, 10}] == 10
    assert edits_map[{3, 11, 10}] == 10
    refute Map.has_key?(edits_map, {3, 10, 10})

    assert edits_map[{4, 13, 10}] == 10
    assert edits_map[{4, 12, 10}] == 10
    refute Map.has_key?(edits_map, {4, 11, 10})

    assert edits_map[{5, 13, 10}] == 10
    assert edits_map[{5, 12, 10}] == 10
    refute Map.has_key?(edits_map, {16, 14, 10})
    assert length(compiled.edits) == 7
    assert length(compiled.prefabs) == 2
  end

  test "城墙门洞绑定 gate 节点留出净空、独立桥梁边铺桥面，且 required/optional 冲突分别报错与跳过" do
    {id_bin, id_hex, compiled_def} =
      make_compiled_prefab(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, 19}],
        children: []
      })

    base_net = %{
      "nodes" => [
        %{
          "id" => "n_gate",
          "pos_xz" => [10.5, 10.5],
          "y_override" => nil,
          "kind" => "gate",
          "label_zh" => "东门"
        },
        %{
          "id" => "n_bh_a",
          "pos_xz" => [12.5, 10.5],
          "y_override" => 14,
          "kind" => "bridgehead",
          "label_zh" => nil
        },
        %{
          "id" => "n_bh_b",
          "pos_xz" => [17.5, 10.5],
          "y_override" => 15,
          "kind" => "bridgehead",
          "label_zh" => nil
        }
      ],
      "road_edges" => [
        %{
          "id" => "r_bridge",
          "from_node_id" => "n_bh_a",
          "to_node_id" => "n_bh_b",
          "control_points" => [[12.5, 10.5], [17.5, 10.5]],
          "kind" => "bridge",
          "width_m" => 2.0,
          "paving_material" => 14,
          "stair_slope_deg" => 12.0,
          "bridge_prefab_id" => nil,
          "phase_id" => "p2",
          "entry_label" => nil
        }
      ],
      "linear_chains" => [
        %{
          "id" => "wall_0",
          "kind" => "wall",
          "points" => [[10.5, 4.5], [10.5, 16.5]],
          "closed" => false,
          "waterfront_flags" => [false],
          "segment_prefab_id" => nil,
          "corner_prefab_id" => nil,
          "tower_prefab_id" => nil,
          "spacing_m" => 8.0,
          "gate_openings" => [
            %{
              "node_id" => "n_gate",
              "segment_index" => 0,
              "width_m" => 3.0,
              "gate_prefab_id" => nil
            }
          ],
          "phase_id" => "p2"
        }
      ]
    }

    # 1. 无冲突：门洞 (10, 13, 10) 处必须为空气（不被城墙封死），两侧 (10, 13, 5) 有城墙石块，桥面 (15, 14..15, 10) 有铺装
    {:ok, plan_ok} =
      CityPlan.new(
        base_plan_attrs(%{
          "networks" => base_net,
          "placements" => [
            # 可选装饰物刻意放在已有桥面冲突格 (12, 14, 10) 上 -> 跳过并记诊断
            %{
              "id" => "pl_opt_conflict",
              "lot_id" => nil,
              "prefab_id" => id_hex,
              "anchor_micro" => [96, 112, 80],
              "orientation_24" => 0,
              "plinth_policy" => %{"kind" => "none"},
              "required" => false,
              "phase_id" => "p3"
            }
          ]
        })
      )

    assert {:ok, compiled} = Compiler.compile(plan_ok, sloped_site(), %{id_bin => compiled_def})
    edits_map = Map.new(compiled.edits)

    # 城墙段 z=5 处从地表 sy=12 向上堆起石墙
    assert edits_map[{10, 13, 5}] == 11
    # 城门节点 (10, _, 10) 处门洞净空，不得被石墙封堵
    refute Map.get(edits_map, {10, 13, 10}) == 11
    # 桥头与桥跨处有铺装桥面
    assert edits_map[{12, 14, 10}] == 14
    assert edits_map[{17, 15, 10}] == 14
    # 可选冲突项被跳过并记入诊断
    assert compiled.prefabs == []

    assert [%{id: "pl_opt_conflict", reason: :placement_conflict}] =
             compiled.diagnostics.skipped_optional

    # 2. 改为 required: true 后必须显式报错定位冲突
    {:ok, plan_req} =
      CityPlan.new(
        base_plan_attrs(%{
          "networks" => base_net,
          "placements" => [
            %{
              "id" => "pl_req_conflict",
              "lot_id" => nil,
              "prefab_id" => id_hex,
              "anchor_micro" => [96, 112, 80],
              "orientation_24" => 0,
              "plinth_policy" => %{"kind" => "none"},
              "required" => true,
              "phase_id" => "p3"
            }
          ]
        })
      )

    assert {:error, {:placement_conflict, "pl_req_conflict", [{12, 14, 10}]}} =
             Compiler.compile(plan_req, sloped_site(), %{id_bin => compiled_def})
  end
end
