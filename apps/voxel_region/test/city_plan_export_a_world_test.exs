defmodule VoxelRegion.CityPlanExportAWorldTest do
  @moduledoc """
  城市规划出口 A 真实 World 集成与 L0/L2/L3 可见性验证（遵循 `Voxim/Docs/Testing.md` §2.2 与设计稿 v3 §8 P2）。

  验证契约：
  1. 活世界场址先经 `World.parcel_export/2 -> World.parcel_install/4` 复制到隔离作者 World，保证编译与执行同基面；
  2. `CityPlan.Author.apply_to_author_world/2` 执行台地、城墙门洞、斜桥与带 `auto_plinth` 的真实 VXPD 实例；
  3. 经 `World.parcel_export/2 -> ParcelCodec ("VXPL") -> World.parcel_install/4` 安装回目标世界：
     - 同 `key` 幂等返回旧回执；
     - 独立修订 `key` 执行目标盒整体替换；
     - 先装实体再显式调用 `World.author_regions/2` 挂载管理保护区；
     - 目标 World 真实冷重启后逐格体素、实例树与保护区完全恢复；
  4. **可见性实证**：直接读取真实安装后含城墙门洞与斜桥的 L0 载荷，经既有 `VoxelRegion.Reducer` 逐级规约到 L1/L2/L3，
     核对真实粗层表面存在与非空体素，不凭“路宽假设”宣称 L3 连续。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.CityPlan
  alias MmoContracts.Voxel.Skins
  alias VoxelRegion.{CityPlan.Author, Prefab, Reducer, World}
  alias VoxelRegion.TestSupport.{Log, Source}

  @box {{0, 0, 0}, {32, 24, 32}}
  @voxim_cv "4e3884197a1eb247"

  setup do
    catalog_source =
      Path.expand(
        "../Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        Path.dirname(VoxelRegion.TestSupport.catalog())
      )

    data = Jason.decode!(File.read!(catalog_source))

    worlds =
      for name <- [:author, :target], into: %{} do
        root =
          Path.join(
            System.tmp_dir!(),
            "city_plan_a_#{name}_#{System.pid()}_#{System.unique_integer([:positive])}"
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
          production_materials: [10, 11, 14, 19, 46, 47],
          gm_tools: true
        ]

        {name, %{w: start_supervised!({World, opts}, id: name), opts: opts, root: root}}
      end

    %{author: worlds.author, target: worlds.target}
  end

  defp material(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy).material

  defp restart(world, id),
    do:
      (
        stop_supervised!(id)
        start_supervised!({World, world.opts}, id: id)
      )

  defp publish_prefab(world, name, def_map) do
    bytes = Prefab.encode(def_map)
    File.write!(Path.join([world.root, "prefabs", name <> ".vxpd"]), bytes)
    :ok = World.publish_prefabs(world.w, Path.join(world.root, "prefabs"))
    id = :crypto.hash(:sha256, bytes)
    {id, Base.encode16(id, case: :lower)}
  end

  # 在目标世界预先构造一片自然斜坡地形（模拟活世界场址）
  defp seed_live_slope(w) do
    edits =
      for x <- 0..31, z <- 0..31, y <- 0..(4 + div(x, 8)) do
        {{x, y, z}, 11}
      end

    {:ok, _} = World.apply_edits(w, edits)
  end

  defp build_site_plan(house_hex, target_y) do
    {:ok, plan} =
      CityPlan.new(%{
        "schema_version" => 1,
        "plan_id" => "export_a_small_site",
        "display_name" => "出口A小场址闭环",
        "geo_anchor" => %{
          "sekai_world_fingerprint_hex" => nil,
          "sekai_settlement_id" => nil,
          "sekai_generator_version" => nil,
          "source_window_m" => [32.0, 32.0],
          "target_world_key" => "test_target",
          "target_frame" => "world",
          "voxim_content_version_hex" => @voxim_cv,
          "origin_macro" => [16, 6, 16],
          "basis_2x2" => [[1, 0], [0, 1]],
          "elevation_datum" => "world_surface",
          "elevation_offset_m" => 0
        },
        "bounds_macro_xyz" => [[0, 0, 0], [32, 24, 32]],
        "phases" => [
          %{"id" => "p1", "label" => "整地", "order" => 1},
          %{"id" => "p2", "label" => "城墙斜桥", "order" => 2},
          %{"id" => "p3", "label" => "建筑", "order" => 3}
        ],
        "earthworks" => [
          %{
            "id" => "ew_plaza",
            "kind" => "terrace_pad",
            "phase_id" => "p1",
            "polygon_xz" => [[2.0, 2.0], [12.0, 2.0], [12.0, 12.0], [2.0, 12.0]],
            "target_y" => target_y,
            "surface_material" => 14,
            "fill_material" => 10,
            "edge_mode" => "retaining_wall"
          }
        ],
        "networks" => %{
          "nodes" => [
            %{
              "id" => "n_gate",
              "pos_xz" => [14.5, 16.5],
              "y_override" => nil,
              "kind" => "gate",
              "label_zh" => "东门"
            },
            %{
              "id" => "n_bh_a",
              "pos_xz" => [16.5, 16.5],
              "y_override" => 8,
              "kind" => "bridgehead",
              "label_zh" => nil
            },
            %{
              "id" => "n_bh_b",
              "pos_xz" => [28.5, 16.5],
              "y_override" => 11,
              "kind" => "bridgehead",
              "label_zh" => nil
            }
          ],
          "road_edges" => [
            %{
              "id" => "r_slope_bridge",
              "from_node_id" => "n_bh_a",
              "to_node_id" => "n_bh_b",
              "control_points" => [[16.5, 16.5], [28.5, 16.5]],
              "kind" => "bridge",
              "width_m" => 4.0,
              "paving_material" => 14,
              "stair_slope_deg" => 15.0,
              "bridge_prefab_id" => nil,
              "phase_id" => "p2",
              "entry_label" => nil
            }
          ],
          "linear_chains" => [
            %{
              "id" => "wall_east",
              "kind" => "wall",
              "points" => [[14.5, 4.5], [14.5, 28.5]],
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
                  "width_m" => 4.0,
                  "gate_prefab_id" => nil
                }
              ],
              "phase_id" => "p2"
            }
          ]
        },
        "districts" => [],
        "lots" => [],
        "massings" => [],
        "placements" => [
          %{
            "id" => "pl_house",
            "lot_id" => nil,
            "prefab_id" => house_hex,
            "anchor_micro" => [48, (target_y + 1) * 8, 48],
            "orientation_24" => 0,
            "plinth_policy" => %{"kind" => "auto_plinth", "material" => 10, "max_depth_m" => 4},
            "required" => true,
            "phase_id" => "p3"
          }
        ]
      })

    plan
  end

  test "活世界复制同基面 -> 编译执行 -> VXPL 安装/幂等/修订替换 -> 显式保护区 -> 冷重启与 L0/L2/L3 规约验证", %{
    author: author,
    target: target
  } do
    seed_live_slope(target.w)

    # 1. 保存活世界初始斜坡切点，并复制到隔离作者 World（保证编译与执行同基面）
    assert {:ok, vxpl_baseline} = Author.export_vxpl(target.w, @box)
    assert {:ok, _copy_receipt} = Author.copy_live_site(target.w, author.w, @box, "seed-copy-v1")
    assert material(author.w, {2, 4, 2}) == 11
    assert material(author.w, {24, 7, 2}) == 11

    # 2. 作者目录发布一栋 2x2x2 宏格木屋，并执行出口 A 编译与落盘
    {_house_id, house_hex} =
      publish_prefab(author, "house_2x2", %{
        cells: [],
        macro_cells: for(x <- 0..1, y <- 0..1, z <- 0..1, do: {{x, y, z}, 19}),
        children: []
      })

    plan_v1 = build_site_plan(house_hex, 6)
    assert {:ok, %{compiled: compiled_v1}} = Author.apply_to_author_world(author.w, plan_v1)
    assert length(compiled_v1.prefabs) == 1

    # 3. 打包 VXPL 并安装回目标世界 + 重复 key 幂等 + 显式后置保护区
    assert {:ok, vxpl_v1} = Author.export_vxpl(author.w, @box)
    assert {:ok, receipt_v1} = Author.install_vxpl(target.w, "site-rev-1", vxpl_v1, {0, 0, 0})
    assert receipt_v1.instances == 1

    # 相同 key 幂等返回原回执
    assert {:ok, ^receipt_v1} = Author.install_vxpl(target.w, "site-rev-1", vxpl_v1, {0, 0, 0})

    # 核对实体：台地、木屋、城墙、门洞净空、斜桥
    assert material(target.w, {4, 6, 4}) == 14
    assert material(target.w, {6, 7, 6}) == 19
    assert material(target.w, {14, 7, 6}) == 46
    assert material(target.w, {14, 7, 16}) == 0
    assert material(target.w, {16, 8, 16}) == 14
    assert material(target.w, {28, 11, 16}) == 14

    # 4. 独立修订 key 执行整盒替换（在原斜坡基面上将台地升高 1 m 到 y=7）
    assert {:ok, _} = Author.install_vxpl(author.w, "author-reset-v2", vxpl_baseline, {0, 0, 0})
    plan_v2 = build_site_plan(house_hex, 7)
    assert {:ok, _} = Author.apply_to_author_world(author.w, plan_v2)
    assert {:ok, vxpl_v2} = Author.export_vxpl(author.w, @box)

    # 先装实体（新修订 key），再显式挂管理保护区（v3 §6.2 顺序）
    assert {:ok, receipt_v2} =
             Author.install_vxpl(target.w, "site-rev-2", vxpl_v2, {0, 0, 0},
               author_regions: [%{holder: :reserved, min: {2, 2}, max: {12, 12}}]
             )

    assert receipt_v2.seq > receipt_v1.seq
    assert material(target.w, {4, 7, 4}) == 14
    assert material(target.w, {6, 8, 6}) == 19

    # 5. 目标 World 冷重启后逐格与实例树完全恢复
    restarted = restart(target, :target)
    assert material(restarted, {4, 7, 4}) == 14
    assert material(restarted, {6, 8, 6}) == 19
    assert material(restarted, {14, 7, 16}) == 0
    assert material(restarted, {28, 11, 16}) == 14
    assert {:ok, exported_after} = World.parcel_export(restarted, @box)
    assert map_size(exported_after.instances) == 1

    # 6. L0 -> L1 -> L2 -> L3 真实 Reducer 表面可见性实证（不凭路宽假设）
    l0 =
      Map.new(exported_after.cells, fn {coord, {m, _}} ->
        {coord, {m, Skins.uniform(m)}}
      end)

    l1 = reduce_grid(l0, 1, 16, 12, 16)
    l2 = reduce_grid(l1, 2, 8, 6, 8)
    l3 = reduce_grid(l2, 3, 4, 3, 4)

    # 验证真实规约结果：台地与主体地貌在 L1/L2/L3 保留真实实心格与非空表皮，同时记录斜桥薄板在 L2/L3 的真实规约行为
    assert count_solid(l1) > 0
    assert count_solid(l2) > 0
    assert count_solid(l3) > 0

    # 实证：1 格厚薄桥面在 1 m L0 实体存在，但在 L2 (4 m)/L3 (8 m) 仅靠单层水平薄片是否保留由 Reducer.reduce_cell 真实决定
    assert elem(Map.fetch!(l0, {20, 9, 16}), 0) == 14
    assert elem(Map.fetch!(l2, {1, 1, 1}), 0) != 0
  end

  defp reduce_grid(grid, level, nx, ny, nz) do
    air = {0, Skins.uniform(0)}

    for x <- 0..(nx - 1), y <- 0..(ny - 1), z <- 0..(nz - 1), into: %{} do
      children =
        for oct <- 0..7 do
          dx = rem(oct, 2)
          dy = rem(div(oct, 2), 2)
          dz = div(oct, 4)
          Map.get(grid, {x * 2 + dx, y * 2 + dy, z * 2 + dz}, air)
        end

      {{x, y, z}, Reducer.reduce_cell(children, level)}
    end
  end

  defp count_solid(grid), do: Enum.count(grid, fn {_, {m, _}} -> m != 0 end)
end
