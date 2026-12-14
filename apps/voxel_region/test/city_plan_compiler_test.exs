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

    # 城墙段 z=5 处从地表 sy=12 向上堆起砌石城墙（Masonry 46）
    assert edits_map[{10, 13, 5}] == 46
    # 城门节点 (10, _, 10) 处门洞净空，不得被石墙封堵
    refute Map.get(edits_map, {10, 13, 10}) in [11, 46, 47]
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

  test "terrace_pad edge_mode: natural_slope 自动生成 <= 20.5° 填/挖放坡过渡带，buttress 生成周期石扶壁" do
    # 1. 平地 sy=10，抬升台地 [6, 10] x [6, 10] 至 target_y=13 (+3 m)，natural_slope 放坡：
    #    tan(20.5°) ≈ 0.37388：
    #    - x=10 (中心 10.5, d=0.5): drop = ceil(0.187) = 1 -> slope_y = 12 (填 y=11 填料, y=12 面料)
    #    - x=13 (中心 13.5, d=3.5): drop = ceil(1.309) = 2 -> slope_y = 11 (填 y=11 面料)
    #    - x=15 (中心 15.5, d=5.5): drop = ceil(2.056) = 3 -> slope_y = 10 == sy (不修改)
    flat_box = {{0, 6, 0}, {20, 20, 20}}

    flat_cells =
      for x <- 0..19, z <- 0..19, y <- 6..19, into: %{} do
        {{x, y, z}, {if(y <= 10, do: 11, else: 0), <<>>}}
      end

    flat_site = Compiler.site_from_parcel(%{seq: 1, box: flat_box, cells: flat_cells})

    {:ok, raise_plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "bounds_macro_xyz" => [[0, 6, 0], [20, 20, 20]],
          "earthworks" => [
            %{
              "id" => "ew_slope_raise",
              "kind" => "terrace_pad",
              "phase_id" => "p1",
              "polygon_xz" => [[6.0, 6.0], [10.0, 6.0], [10.0, 10.0], [6.0, 10.0]],
              "target_y" => 13,
              "surface_material" => 14,
              "fill_material" => 10,
              "edge_mode" => "natural_slope"
            }
          ]
        })
      )

    assert {:ok, c_raise} = Compiler.compile(raise_plan, flat_site, %{})
    em = Map.new(c_raise.edits)
    # 台地内部升至 y=13
    assert em[{7, 13, 7}] == 14
    # 外侧 d=0.5 -> slope_y=12
    assert em[{10, 11, 7}] == 10
    assert em[{10, 12, 7}] == 14
    refute Map.has_key?(em, {10, 13, 7})
    # 外侧 d=3.5 -> slope_y=11
    assert em[{13, 11, 7}] == 14
    refute Map.has_key?(em, {13, 12, 7})
    # 外侧 d=5.5 -> 与原地面齐平，零修改
    refute Map.has_key?(em, {15, 11, 7})

    # 2. 下挖台地：平地 sy=13，下挖至 target_y=10 (-3 m)，natural_slope 外侧削坡：
    high_cells =
      for x <- 0..19, z <- 0..19, y <- 6..19, into: %{} do
        {{x, y, z}, {if(y <= 13, do: 11, else: 0), <<>>}}
      end

    high_site = Compiler.site_from_parcel(%{seq: 2, box: flat_box, cells: high_cells})

    {:ok, cut_plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "bounds_macro_xyz" => [[0, 6, 0], [20, 20, 20]],
          "earthworks" => [
            %{
              "id" => "ew_slope_cut",
              "kind" => "terrace_pad",
              "phase_id" => "p1",
              "polygon_xz" => [[6.0, 6.0], [10.0, 6.0], [10.0, 10.0], [6.0, 10.0]],
              "target_y" => 10,
              "surface_material" => 14,
              "fill_material" => 10,
              "edge_mode" => "natural_slope"
            }
          ]
        })
      )

    assert {:ok, c_cut} = Compiler.compile(cut_plan, high_site, %{})
    em_cut = Map.new(c_cut.edits)
    # 外侧 d=0.5 -> slope_y=11，挖空 y=12..13 并铺表层 y=11
    assert em_cut[{10, 13, 7}] == 0
    assert em_cut[{10, 12, 7}] == 0
    assert em_cut[{10, 11, 7}] == 14
    # 外侧 d=5.5 -> 与原地面齐平，不被误挖
    refute Map.has_key?(em_cut, {15, 13, 7})

    # 3. 扶壁模式 buttress：高差 5 m (sy=10 -> target_y=15)，外侧周期性生成二阶石扶壁
    {:ok, but_plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "bounds_macro_xyz" => [[0, 6, 0], [20, 20, 20]],
          "earthworks" => [
            %{
              "id" => "ew_buttress",
              "kind" => "terrace_pad",
              "phase_id" => "p1",
              "polygon_xz" => [[6.0, 6.0], [10.0, 6.0], [10.0, 10.0], [6.0, 10.0]],
              "target_y" => 15,
              "surface_material" => 14,
              "fill_material" => 10,
              "edge_mode" => "buttress"
            }
          ]
        })
      )

    assert {:ok, c_but} = Compiler.compile(but_plan, flat_site, %{})
    em_but = Map.new(c_but.edits)
    # 东侧第 1 环 x=10, z=6 (Integer.mod(10+6, 4) == 0) 生成一阶扶壁 y=11..14
    assert em_but[{10, 14, 6}] == 10
    refute Map.has_key?(em_but, {10, 15, 6})
    # 相邻非扶壁柱 x=10, z=7 保持原地面空，体现周期石墩
    refute Map.has_key?(em_but, {10, 14, 7})
    # 外侧第 2 环 x=11, z=6 在高差 >= 5 m 时生成低阶墩 y=11..12
    assert em_but[{11, 12, 6}] == 10
    refute Map.has_key?(em_but, {11, 13, 6})
  end

  test "物理分层与五层管线：裸地采样跳过树木花草，城墙/道路/台地彻底清树不骑树、台地边统一墙顶扎根且跨渠留水门" do
    # 场地 [0, 28) x [4, 28) x [0, 24)：裸地统一 y=10 (Grass=1, 地下 Stone=11)
    # 在城墙必经之路 (10, 11..18, 6) 放一棵完整野生橡树（树干 Wood=19 高至 y=16，树冠 OakLeaves=28 半径 2 覆盖 y=15..18）
    # 在台地自然放坡外侧 (20, 11..17, 18) 放另一棵远处的完整树（不得被误砍）
    # 在道路路径 (18, 11..18, 6) 放一棵树，验证道路清净空直达树顶不留悬空树冠
    box = {{0, 4, 0}, {28, 28, 24}}

    base_cells =
      for x <- 0..27, z <- 0..23, y <- 4..27, into: %{} do
        mat =
          cond do
            y < 10 -> 11
            y == 10 -> 1
            true -> 0
          end

        {{x, y, z}, {mat, <<>>}}
      end

    # 地被花草 (ShortGrass=32) 铺在 y=11
    cells =
      Enum.reduce(0..27, base_cells, fn x, acc ->
        Map.put(acc, {x, 11, 6}, {32, <<>>})
      end)

    plant_tree = fn cells_map, tx, tz ->
      with_trunk =
        Enum.reduce(11..16, cells_map, fn y, a -> Map.put(a, {tx, y, tz}, {19, <<>>}) end)

      for dx <- -2..2, dz <- -2..2, y <- 15..18, reduce: with_trunk do
        a ->
          if dx == 0 and dz == 0 and y <= 16 do
            a
          else
            Map.put(a, {tx + dx, y, tz + dz}, {28, <<>>})
          end
      end
    end

    cells =
      cells
      |> plant_tree.(10, 6)
      |> plant_tree.(18, 6)
      |> plant_tree.(22, 19)

    site = Compiler.site_from_parcel(%{seq: 9, box: box, cells: cells})

    # Layer A 验证：裸地高程必须跳过树干、树叶与花草，全部识别为 y=10
    assert site.surface_y[{10, 6}] == 10
    assert site.surface_y[{11, 6}] == 10
    assert site.surface_y[{18, 6}] == 10
    assert site.surface_y[{22, 19}] == 10

    # 规划：
    # - Layer B 台地 [2, 10] x [2, 12] 抬升至 y=12（东边恰贴城墙 x=10.5！）
    # - Layer B 河渠东西贯穿 z=15（宽 4m -> z=13..16, bed_y=7, water_y=9）
    # - Layer C 城墙沿 x=10.5 从 z=2.5 到 z=21.5（同时贴台地边、穿树 (10,6)、跨河渠 z=15！）
    # - Layer C 道路沿 x=18.5 从 z=2.5 到 z=10.5（穿树 (18,6)）
    {:ok, plan} =
      CityPlan.new(
        base_plan_attrs(%{
          "bounds_macro_xyz" => [[0, 4, 0], [28, 28, 24]],
          "earthworks" => [
            %{
              "id" => "ew_pad",
              "kind" => "terrace_pad",
              "phase_id" => "p1",
              "polygon_xz" => [[2.0, 2.0], [10.0, 2.0], [10.0, 12.0], [2.0, 12.0]],
              "target_y" => 12,
              "surface_material" => 14,
              "fill_material" => 10,
              "edge_mode" => "retaining_wall"
            },
            %{
              "id" => "ew_canal",
              "kind" => "channel_basin",
              "phase_id" => "p1",
              "points_xz" => [[2.0, 15.0], [24.0, 15.0]],
              "width_m" => 4.0,
              "bed_y" => 7,
              "water_y" => 9,
              "bank_material" => 11
            }
          ],
          "networks" => %{
            "nodes" => [
              %{
                "id" => "n_r1",
                "pos_xz" => [18.5, 2.5],
                "y_override" => nil,
                "kind" => "junction",
                "label_zh" => nil
              },
              %{
                "id" => "n_r2",
                "pos_xz" => [18.5, 10.5],
                "y_override" => nil,
                "kind" => "junction",
                "label_zh" => nil
              }
            ],
            "road_edges" => [
              %{
                "id" => "r_thru_tree",
                "from_node_id" => "n_r1",
                "to_node_id" => "n_r2",
                "control_points" => [[18.5, 2.5], [18.5, 10.5]],
                "kind" => "major_arterial",
                "width_m" => 3.0,
                "paving_material" => 14,
                "stair_slope_deg" => 12.0,
                "bridge_prefab_id" => nil,
                "phase_id" => "p2",
                "entry_label" => nil
              }
            ],
            "linear_chains" => [
              %{
                "id" => "wall_layered",
                "kind" => "wall",
                "points" => [[10.5, 2.5], [10.5, 21.5]],
                "closed" => false,
                "waterfront_flags" => [false],
                "segment_prefab_id" => nil,
                "corner_prefab_id" => nil,
                "tower_prefab_id" => nil,
                "spacing_m" => 8.0,
                "gate_openings" => [],
                "phase_id" => "p2"
              }
            ]
          }
        })
      )

    assert {:ok, compiled} = Compiler.compile(plan, site, %{})
    edits = Map.new(compiled.edits)

    final_mat = fn coord ->
      Map.get(edits, coord, elem(Map.get(cells, coord, {0, <<>>}), 0))
    end

    # 1. 城墙穿树 (10, 6)：不得骑上树顶 (y=20..24 必须为空气)，树干与悬空残叶必须全部清除！
    assert final_mat.({10, 17, 6}) == 47
    assert final_mat.({10, 18, 6}) == 0
    assert final_mat.({10, 20, 6}) == 0
    # 树干被砍后，旁边 2 格的悬空残叶 (12, 16..18, 6) 也已联动清除
    assert final_mat.({12, 17, 6}) == 0

    # 2. 台地边缘墙顶内外统一、外侧实心向下扎根到裸地 y=10：
    #    内侧 x=9 (台地 y=12) 与外侧 x=11 (裸地 y=10) 同断面墙顶统一在 base=12 -> 护墙 y=18
    assert final_mat.({9, 18, 6}) == 46
    assert final_mat.({11, 18, 6}) == 46
    #    外侧 x=11 在 y=11, 12 必须实心扎根（绝不悬空）
    assert final_mat.({11, 11, 6}) == 46
    assert final_mat.({11, 12, 6}) == 46

    # 3. 城墙跨渠 (z=15)：保留过水拱洞 (water_y=9 -> y=8..11 必须通透为空气，不堵死河道)，上方墙身平顺跨越！
    assert final_mat.({10, 9, 15}) == 0
    assert final_mat.({10, 10, 15}) == 0
    assert final_mat.({10, 11, 15}) == 0
    assert final_mat.({10, 14, 15}) == 46
    assert final_mat.({10, 15, 15}) == 47

    # 4. 道路穿树 (18, 6)：铺装落在真裸地 y=10，上方树干与 4..8m 树冠全部清为空气（绝不留悬空树冠）
    assert final_mat.({18, 10, 6}) == 14

    for y <- 11..18 do
      assert final_mat.({18, y, 6}) == 0, "expected clear air above road at y=#{y}"
    end

    # 5. 远离施工区的自然树 (22, 19) 完整保留，未被误伤
    assert final_mat.({22, 15, 19}) == 19
    assert final_mat.({23, 17, 19}) == 28
  end
end
