defmodule VoxelRegion.CityPlan.Compiler do
  @moduledoc """
  分类：全局系统功能（城市总规 Linux 服务端唯一确定性编译器，单一事实源）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.1。
  纯函数模块（零进程、零 IO），输入已校验的 `MmoContracts.CityPlan`、冻结有界 L0 场地切点
  （来自 `World.parcel_export/2`）与 `World.prefab_catalog/1` 定义闭包，严格复用
  `VoxelRegion.Prefab` 既有几何展开、对齐与占用规则：

  - 不再二次应用 `GeoAnchor`（`CityPlan` 坐标已处于 `target_frame`）；
  - 按确定性顺序求值：Layer B 土方 → Layer C 路网/桥梁/城墙门洞 → Layer E 建筑落位与地基策略；
  - `required: true` 发生 3D 冲突或缺失定义时显式报错定位，`required: false` 跳过并记入诊断；
  - 输出有序、去重且过滤掉无变更格的 `edits`、有序 `prefabs`、土方挖填账本与诊断摘要。
  """

  alias MmoContracts.CityPlan
  alias MmoContracts.VoxelMaterialCatalog, as: Materials
  alias VoxelRegion.Prefab
  alias VoxelRegion.World.Prefabs

  # 城墙分层工程规格：3 m 宽（含 1 m 巡城马道 + 护墙/垛口）、马道 5 m + 护墙 6 m + 垛口 7 m、砌石(46)+条石(47)
  @wall_walkway_height_m 5
  @wall_half_width_m 1.45
  @wall_body_material 46
  @wall_trim_material 47
  @wall_water_gate_clear_m 2
  @road_headroom_m 3
  @bridge_pier_spacing_m 8
  @bridge_pier_material 11
  @pier_deck_material 19
  # 野生树冠水平半径与高度上界（与 voxim_worldgen/src/tree_shapes.rs TREE_RADIUS=3、TREE_CLEAR=16 对齐）
  @tree_canopy_radius_m 3
  @tree_canopy_max_height_m 16
  # 自然放坡最大休止角 20.5°（与全仓可建坡度阈值一致），水平过渡外扩上限 24 m 防止单块台地吞噬全图
  @natural_slope_tan :math.tan(20.5 * :math.pi() / 180.0)
  @max_slope_run_m 24
  @buttress_spacing_m 4

  @type site :: %{
          seq: non_neg_integer(),
          box: CityPlan.box3i(),
          cells: %{required({integer(), integer(), integer()}) => non_neg_integer()},
          surface_y: %{required({integer(), integer()}) => integer()},
          raw_top_y: %{required({integer(), integer()}) => integer()},
          wild_trunk_columns: MapSet.t({integer(), integer()}),
          occupied_macros: MapSet.t({integer(), integer(), integer()})
        }

  @type compiled :: %{
          plan_id: String.t(),
          source_seq: non_neg_integer(),
          bounds_macro_xyz: CityPlan.box3i(),
          edits: [{{integer(), integer(), integer()}, non_neg_integer()}],
          prefabs: [map()],
          earthwork_summary: %{
            cut_cells: non_neg_integer(),
            fill_cells: non_neg_integer(),
            net_fill_cells: integer()
          },
          diagnostics: %{
            skipped_optional: [map()]
          }
        }

  @doc "从 `World.parcel_export/2` 的冻结切点构造编译器场地输入（Layer A 严格分离裸地地形层与自然植被层）。"
  @spec site_from_parcel(map()) :: site()
  def site_from_parcel(%{box: {{x0, y0, z0}, {x1, y1, z1}} = box, cells: raw_cells} = parcel) do
    cells =
      Map.new(raw_cells, fn
        {coord, {mat, _skins}} -> {coord, mat}
        {coord, mat} when is_integer(mat) -> {coord, mat}
      end)

    # 已有实例占用的宏格（导出切点若含实例则登记为已有占用，避免新建落位静默覆盖已有实例）
    existing_macro_owners = Map.get(parcel, :macro_owners, %{}) |> Map.keys()
    existing_refined = Map.get(parcel, :refined, %{}) |> Map.keys()
    occupied_macros = MapSet.new(existing_macro_owners ++ existing_refined)

    {surface_y, raw_top_y, wild_trunk_columns} =
      for x <- x0..(x1 - 1), z <- z0..(z1 - 1), reduce: {%{}, %{}, MapSet.new()} do
        {sy_acc, rt_acc, wt_acc} ->
          {sy, rt, has_wild_trunk?} = scan_column(cells, occupied_macros, x, z, y0, y1)
          wt_acc = if has_wild_trunk?, do: MapSet.put(wt_acc, {x, z}), else: wt_acc
          {Map.put(sy_acc, {x, z}, sy), Map.put(rt_acc, {x, z}, rt), wt_acc}
      end

    %{
      seq: Map.get(parcel, :seq, 0),
      box: box,
      cells: cells,
      surface_y: surface_y,
      raw_top_y: raw_top_y,
      wild_trunk_columns: wild_trunk_columns,
      occupied_macros: occupied_macros
    }
  end

  @doc """
  向已有 `site` 增量合入外部单元格变更 `cell_edits`，仅重扫受影响 `{x, z}` 列的地表与自然植被信息
  （与 `site_from_parcel/1` 复用唯一 `scan_column/6` 逻辑，不污染既有 `occupied_macros`）。
  """
  @spec patch_site_cells(site(), [{{integer(), integer(), integer()}, non_neg_integer()}]) :: site()
  def patch_site_cells(site, []), do: site

  def patch_site_cells(%{box: {{_x0, y0, _z0}, {_x1, y1, _z1}}} = site, cell_edits) do
    next_cells =
      Enum.reduce(cell_edits, site.cells, fn {coord, mat}, acc ->
        Map.put(acc, coord, mat)
      end)

    touched_xz =
      cell_edits
      |> Enum.map(fn {{x, _y, z}, _mat} -> {x, z} end)
      |> Enum.uniq()

    {next_sy, next_rt, next_wt} =
      Enum.reduce(
        touched_xz,
        {site.surface_y, site.raw_top_y, site.wild_trunk_columns},
        fn {x, z}, {sy_acc, rt_acc, wt_acc} ->
          {sy, rt, has_wild_trunk?} = scan_column(next_cells, site.occupied_macros, x, z, y0, y1)

          wt_acc =
            if has_wild_trunk?,
              do: MapSet.put(wt_acc, {x, z}),
              else: MapSet.delete(wt_acc, {x, z})

          {Map.put(sy_acc, {x, z}, sy), Map.put(rt_acc, {x, z}, rt), wt_acc}
        end
      )

    %{
      site
      | cells: next_cells,
        surface_y: next_sy,
        raw_top_y: next_rt,
        wild_trunk_columns: next_wt
    }
  end

  defp scan_column(cells, occupied_macros, x, z, y0, y1) do
    {raw_top, bare_top, has_wild_trunk?} =
      Enum.reduce((y1 - 1)..y0//-1, {nil, nil, false}, fn y, {rt, bt, trunk?} ->
        mat = Map.get(cells, {x, y, z}, 0)

        if mat == 0 do
          {rt, bt, trunk?}
        else
          rt = rt || y
          owned? = MapSet.member?(occupied_macros, {x, y, z})
          veg? = not owned? and Materials.natural_vegetation?(mat)
          bt = if bt != nil or veg?, do: bt, else: y
          trunk? = trunk? or (bt == nil and not owned? and Materials.trunk?(mat))
          {rt, bt, trunk?}
        end
      end)

    {bare_top || y0 - 1, raw_top || y0 - 1, has_wild_trunk?}
  end

  @doc "执行单次确定性编译，返回 `{:ok, compiled}` 或显式错误。"
  @spec compile(CityPlan.t(), site(), map()) :: {:ok, compiled()} | {:error, term()}
  def compile(%CityPlan{} = plan, %{box: site_box} = site, catalog) when is_map(catalog) do
    if not box_contains_box?(site_box, plan.bounds_macro_xyz) do
      {:error, {:site_box_too_small, site_box, plan.bounds_macro_xyz}}
    else
      acc = %{
        bounds: plan.bounds_macro_xyz,
        orig_cells: site.cells,
        edits: %{},
        surface_y: site.surface_y,
        raw_top_y: Map.get(site, :raw_top_y, site.surface_y),
        wild_trunk_columns: Map.get(site, :wild_trunk_columns, MapSet.new()),
        channel_columns: %{},
        cut_cells: 0,
        fill_cells: 0,
        reserved_macros: site.occupied_macros,
        prefabs: [],
        skipped_optional: []
      }

      acc =
        acc
        |> apply_earthworks(plan.earthworks)
        |> apply_networks(plan.networks)

      phase_order = Map.new(plan.phases, &{&1.id, &1.order})

      sorted_placements =
        Enum.sort_by(plan.placements, fn pl -> {Map.get(phase_order, pl.phase_id, 0), pl.id} end)

      with {:ok, acc} <- apply_placements(acc, sorted_placements, catalog) do
        # 过滤掉与冻结原值完全相同的格，避免写无意义 overlay，并按坐标升序冻结确定性输出
        final_edits =
          acc.edits
          |> Enum.reject(fn {coord, mat} -> Map.get(acc.orig_cells, coord, 0) == mat end)
          |> Enum.sort_by(&elem(&1, 0))

        # 河渠水位意图：仅对仍在渠槽内、bed_y < y <= water_y 且最终为空气且未被建筑占用的格生成注水坐标列表
        {{_bx0, by0, _bz0}, {_bx1, by1, _bz1}} = acc.bounds

        liquid_cells =
          acc.channel_columns
          |> Enum.flat_map(fn {{x, z}, water_y} ->
            bed_y = Map.get(acc.surface_y, {x, z}, by0)
            y_lo = max(bed_y + 1, by0)
            y_hi = min(water_y, by1 - 1)

            if y_lo <= y_hi do
              for y <- y_lo..y_hi,
                  coord = {x, y, z},
                  Map.get(acc.edits, coord, Map.get(acc.orig_cells, coord, 0)) == 0,
                  not MapSet.member?(acc.reserved_macros, coord) do
                coord
              end
            else
              []
            end
          end)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok,
         %{
           plan_id: plan.plan_id,
           source_seq: site.seq,
           bounds_macro_xyz: plan.bounds_macro_xyz,
           edits: final_edits,
           liquid_cells: liquid_cells,
           prefabs: Enum.reverse(acc.prefabs),
           earthwork_summary: %{
             cut_cells: acc.cut_cells,
             fill_cells: acc.fill_cells,
             net_fill_cells: acc.fill_cells - acc.cut_cells
           },
           diagnostics: %{
             skipped_optional: Enum.reverse(acc.skipped_optional)
           }
         }}
      end
    end
  end

  # ---- Layer B：参数化土方 ----

  defp apply_earthworks(acc, earthworks) do
    Enum.reduce(earthworks, acc, fn
      %{kind: "terrace_pad"} = ew, acc -> apply_terrace_pad(acc, ew)
      %{kind: "channel_basin"} = ew, acc -> apply_channel_basin(acc, ew)
    end)
  end

  defp apply_terrace_pad(acc, ew) do
    {{bx0, _by0, bz0}, {bx1, _by1, bz1}} = acc.bounds
    {px0, px1, pz0, pz1} = poly_bbox_int(ew.polygon_xz, bx0, bx1 - 1, bz0, bz1 - 1)
    target_y = ew.target_y

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      # 1. 台地核心区域：统一整平至 target_y（retaining_wall 严格止步于边界，零外溢）
      acc =
        Enum.reduce(px0..px1, acc, fn x, acc ->
          Enum.reduce(pz0..pz1, acc, fn z, acc ->
            # 按格心 (x + 0.5, z + 0.5) 判定是否在多边形内（与手算边界一致）
            if point_in_polygon?({x + 0.5, z + 0.5}, ew.polygon_xz) do
              grade_column_to(acc, x, z, target_y, ew.surface_material, ew.fill_material, true)
            else
              acc
            end
          end)
        end)

      # 2. 按 edge_mode 处理周边过渡：
      #    - retaining_wall：高密度城区垂直石台，不侵占周边地块；
      #    - natural_slope：按 <= 20.5° 休止角向外自动填/挖缓坡，与自然地形无缝衔接；
      #    - buttress：高差 >= 2 m 临空边按 4 m 韵律外伸一至二阶石质扶壁。
      case ew.edge_mode do
        "natural_slope" -> apply_terrace_natural_slope(acc, ew)
        "buttress" -> apply_terrace_buttress(acc, ew)
        _ -> acc
      end
    end
  end

  defp grade_column_to(acc, x, z, dst_y, surface_mat, fill_mat, replace_equal?) do
    {{_, by0, _}, {_, by1, _}} = acc.bounds
    sy = Map.get(acc.surface_y, {x, z}, by0 - 1)

    acc =
      cond do
        sy < dst_y ->
          acc =
            if sy + 1 <= dst_y - 1 do
              Enum.reduce((sy + 1)..(dst_y - 1), acc, fn y, a ->
                put_edit_counted(a, {x, y, z}, fill_mat)
              end)
            else
              acc
            end

          acc
          |> put_edit_counted({x, dst_y, z}, surface_mat)
          |> clear_above_surface(x, z, dst_y, sy)

        sy > dst_y ->
          top_cut = min(sy, by1 - 1)

          acc =
            Enum.reduce((dst_y + 1)..top_cut, acc, fn y, a ->
              put_edit_counted(a, {x, y, z}, 0)
            end)

          acc
          |> put_edit_counted({x, dst_y, z}, surface_mat)
          |> clear_above_surface(x, z, dst_y, sy)

        replace_equal? ->
          acc
          |> put_edit_counted({x, dst_y, z}, surface_mat)
          |> clear_above_surface(x, z, dst_y, sy)

        true ->
          acc
      end

    %{acc | surface_y: Map.put(acc.surface_y, {x, z}, clamp(dst_y, by0 - 1, by1 - 1))}
  end

  defp apply_terrace_natural_slope(acc, ew) do
    {{bx0, by0, bz0}, {bx1, _by1, bz1}} = acc.bounds

    {sx0, sx1, sz0, sz1} =
      polyline_bbox_int(ew.polygon_xz, @max_slope_run_m, bx0, bx1 - 1, bz0, bz1 - 1)

    if sx0 > sx1 or sz0 > sz1 do
      acc
    else
      target_y = ew.target_y

      Enum.reduce(sx0..sx1, acc, fn x, acc ->
        Enum.reduce(sz0..sz1, acc, fn z, acc ->
          pt = {x + 0.5, z + 0.5}

          if point_in_polygon?(pt, ew.polygon_xz) do
            acc
          else
            d = dist_to_polyline(pt, ew.polygon_xz, true)

            if d > @max_slope_run_m do
              acc
            else
              sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
              drop = ceil(d * @natural_slope_tan)

              cond do
                sy < target_y and target_y - drop > sy ->
                  grade_column_to(
                    acc,
                    x,
                    z,
                    target_y - drop,
                    ew.surface_material,
                    ew.fill_material,
                    false
                  )

                sy > target_y and target_y + drop < sy ->
                  grade_column_to(
                    acc,
                    x,
                    z,
                    target_y + drop,
                    ew.surface_material,
                    ew.fill_material,
                    false
                  )

                true ->
                  acc
              end
            end
          end
        end)
      end)
    end
  end

  defp apply_terrace_buttress(acc, ew) do
    {{bx0, by0, bz0}, {bx1, _by1, bz1}} = acc.bounds
    {sx0, sx1, sz0, sz1} = polyline_bbox_int(ew.polygon_xz, 2.0, bx0, bx1 - 1, bz0, bz1 - 1)

    if sx0 > sx1 or sz0 > sz1 do
      acc
    else
      target_y = ew.target_y

      Enum.reduce(sx0..sx1, acc, fn x, acc ->
        Enum.reduce(sz0..sz1, acc, fn z, acc ->
          pt = {x + 0.5, z + 0.5}

          if point_in_polygon?(pt, ew.polygon_xz) do
            acc
          else
            {d, {qx, qz}} = nearest_point_on_polygon(pt, ew.polygon_xz)
            sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
            drop_h = target_y - sy

            # 沿多边形边投影点按 @buttress_spacing_m 周期对齐，保证二阶墩与一阶柱法向共线
            on_pier? = Integer.mod(floor(qx) + floor(qz), @buttress_spacing_m) == 0

            cond do
              not on_pier? or drop_h < 2 ->
                acc

              d <= 1.0 ->
                grade_column_to(
                  acc,
                  x,
                  z,
                  target_y - 1,
                  ew.fill_material,
                  ew.fill_material,
                  false
                )

              d <= 2.0 and drop_h >= 5 ->
                grade_column_to(
                  acc,
                  x,
                  z,
                  target_y - 3,
                  ew.fill_material,
                  ew.fill_material,
                  false
                )

              true ->
                acc
            end
          end
        end)
      end)
    end
  end

  defp apply_channel_basin(acc, ew) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    half_w = ew.width_m * 0.5

    {px0, px1, pz0, pz1} =
      polyline_bbox_int(ew.points_xz, half_w + 1.0, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          d = dist_to_polyline({x + 0.5, z + 0.5}, ew.points_xz, false)

          cond do
            d <= half_w ->
              sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
              top = min(max(max(sy, ew.water_y), Map.get(acc.raw_top_y, {x, z}, sy)), by1 - 1)

              acc =
                if sy < ew.bed_y - 1 do
                  Enum.reduce((sy + 1)..(ew.bed_y - 1), acc, fn y, a ->
                    put_edit_counted(a, {x, y, z}, ew.bank_material)
                  end)
                else
                  acc
                end

              acc =
                if ew.bed_y <= top do
                  Enum.reduce(ew.bed_y..top, acc, fn y, a ->
                    mat = if y == ew.bed_y, do: ew.bank_material, else: 0
                    put_edit_counted(a, {x, y, z}, mat)
                  end)
                else
                  acc
                end

              acc = clear_above_surface(acc, x, z, ew.bed_y, sy)

              %{
                acc
                | surface_y: Map.put(acc.surface_y, {x, z}, ew.bed_y),
                  channel_columns: Map.put(acc.channel_columns, {x, z}, ew.water_y)
              }

            d <= half_w + 1.0 ->
              sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
              bank_y = clamp(max(sy, ew.water_y), by0, by1 - 1)
              bot_y = clamp(min(sy, ew.bed_y), by0, bank_y)

              acc =
                Enum.reduce(bot_y..bank_y, acc, fn y, a ->
                  put_edit_counted(a, {x, y, z}, ew.bank_material)
                end)
                |> clear_above_surface(x, z, bank_y, sy)

              %{acc | surface_y: Map.put(acc.surface_y, {x, z}, bank_y)}

            true ->
              acc
          end
        end)
      end)
    end
  end

  # ---- Layer C：路网、独立桥梁边与城墙门洞 ----

  defp apply_networks(acc, %{nodes: nodes, road_edges: roads, linear_chains: chains}) do
    nodes_by_id = Map.new(nodes, &{&1.id, &1})

    acc =
      Enum.reduce(roads, acc, fn edge, acc ->
        if edge.kind == "bridge" do
          apply_bridge_edge(acc, edge, nodes_by_id)
        else
          apply_road_edge(acc, edge)
        end
      end)

    Enum.reduce(chains, acc, fn chain, acc ->
      apply_linear_chain(acc, chain, nodes_by_id)
    end)
  end

  defp apply_road_edge(acc, edge) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    half_w = edge.width_m * 0.5

    {px0, px1, pz0, pz1} =
      polyline_bbox_int(edge.control_points, half_w, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          if dist_to_polyline({x + 0.5, z + 0.5}, edge.control_points, false) <= half_w do
            sy = clamp(Map.get(acc.surface_y, {x, z}, by0), by0, by1 - 1)

            acc
            |> put_edit_counted({x, sy, z}, edge.paving_material)
            |> clear_and_reserve_headroom(x, sy, z, @road_headroom_m)
            |> clear_above_surface(x, z, sy + @road_headroom_m, sy)
          else
            acc
          end
        end)
      end)
    end
  end

  defp apply_bridge_edge(acc, edge, nodes_by_id) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    from_node = Map.fetch!(nodes_by_id, edge.from_node_id)
    to_node = Map.fetch!(nodes_by_id, edge.to_node_id)
    {fx, fz} = from_node.pos_xz
    {tx, tz} = to_node.pos_xz

    y_start =
      from_node.y_override || Map.get(acc.surface_y, {floor(fx), floor(fz)}, by0)

    y_end =
      to_node.y_override || Map.get(acc.surface_y, {floor(tx), floor(tz)}, by0)

    half_w = edge.width_m * 0.5
    total_len = max(polyline_length(edge.control_points), 1.0e-6)

    {px0, px1, pz0, pz1} =
      polyline_bbox_int(edge.control_points, half_w, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          {dist, along} = project_to_polyline({x + 0.5, z + 0.5}, edge.control_points)

          if dist <= half_w do
            t = clamp_float(along / total_len, 0.0, 1.0)
            deck_y = clamp(round(y_start + (y_end - y_start) * t), by0, by1 - 1)
            acc = put_edit_counted(acc, {x, deck_y, z}, edge.paving_material)
            acc = reserve_macro(acc, {x, deck_y, z})
            acc = clear_and_reserve_headroom(acc, x, deck_y, z, @road_headroom_m)

            acc =
              clear_above_surface(
                acc,
                x,
                z,
                deck_y + @road_headroom_m,
                Map.get(acc.surface_y, {x, z}, deck_y)
              )

            # 中心线上每隔 @bridge_pier_spacing_m 米或两端桥头向下落桥墩至地表
            if dist <= 0.75 and
                 (rem(round(along), @bridge_pier_spacing_m) == 0 or t <= 0.02 or t >= 0.98) do
              sy = Map.get(acc.surface_y, {x, z}, by0 - 1)

              if sy + 1 <= deck_y - 1 do
                Enum.reduce((sy + 1)..(deck_y - 1), acc, fn y, a ->
                  a
                  |> put_edit_counted({x, y, z}, @bridge_pier_material)
                  |> reserve_macro({x, y, z})
                end)
              else
                acc
              end
            else
              acc
            end
          else
            acc
          end
        end)
      end)
    end
  end

  defp apply_linear_chain(acc, %{kind: "wall"} = chain, nodes_by_id) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds

    openings =
      Enum.map(chain.gate_openings, fn op ->
        node = Map.fetch!(nodes_by_id, op.node_id)
        {node.pos_xz, op.width_m * 0.5}
      end)

    {px0, px1, pz0, pz1} =
      polyline_bbox_int(chain.points, @wall_half_width_m + 1.0, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      # 分层城墙算法：
      # 1. 先沿城墙中轴线构建 1 m 步长统一断面基面剖面（取横断面有效支撑高程，跨河渠自动线性桥接，平滑单格尖刺）；
      # 2. 横向全断面统一墙顶（马道 @wall_walkway_height_m + 护墙 + 交替垛口），杜绝台地边缘内外撕裂；
      # 3. 陆地列向下实心扎根至真实裸地 surface_y，跨渠列在水面以上留出过水拱洞（水门），绝不栽进河床；
      # 4. 向上彻底清树并联动清理被断干树的悬空残叶，绝不骑树、绕树或被树切出缺口。
      profile = build_wall_base_profile(acc, chain.points, chain.closed, by0, by1 - 1)

      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          pt = {x + 0.5, z + 0.5}
          {dist, along, signed_d} = project_to_polyline_signed(pt, chain.points, chain.closed)

          if dist <= @wall_half_width_m do
            sy = clamp(Map.get(acc.surface_y, {x, z}, by0), by0, by1 - 1)
            base_y = sample_wall_profile(profile, along, sy)

            in_gate? =
              Enum.any?(openings, fn {{gx, gz}, half_w} ->
                :math.sqrt((elem(pt, 0) - gx) ** 2 + (elem(pt, 1) - gz) ** 2) <= half_w
              end)

            if in_gate? do
              # 门洞显式留出可通行净空并登记占用，同时清尽上方树木树冠
              gate_floor = min(sy, base_y)

              acc
              |> clear_and_reserve_headroom(x, gate_floor, z, @road_headroom_m + 1)
              |> clear_above_surface(x, z, gate_floor + @road_headroom_m + 1, sy)
            else
              walkway_y = min(base_y + @wall_walkway_height_m, by1 - 1)
              # 3 m 墙（dist=1.0, 0.0, 1.0）两侧立护墙、中间留 1 m 马道；
              # 2 m 墙（dist=0.5, 0.5）外侧（signed_d >= 0）立护墙垛口、内侧留 1 m 马道。
              parapet? = dist >= 0.65 or (dist >= 0.35 and signed_d >= 0.0)
              parapet_y = min(walkway_y + 1, by1 - 1)
              merlon? = parapet? and rem(abs(x + z), 2) == 0 and parapet_y + 1 <= by1 - 1

              actual_top_y =
                cond do
                  merlon? -> parapet_y + 1
                  parapet? -> parapet_y
                  true -> walkway_y
                end

              case Map.fetch(acc.channel_columns, {x, z}) do
                {:ok, water_y} ->
                  # 跨河渠水门拱洞：水面以上留足净空过水，上方砌筑过河墙桥与马道
                  arch_clear_top = water_y + @wall_water_gate_clear_m
                  span_bot = arch_clear_top + 1

                  acc =
                    if sy + 1 <= min(arch_clear_top, by1 - 1) do
                      Enum.reduce((sy + 1)..min(arch_clear_top, by1 - 1), acc, fn y, a ->
                        a |> put_edit_counted({x, y, z}, 0) |> reserve_macro({x, y, z})
                      end)
                    else
                      acc
                    end

                  acc =
                    if span_bot <= actual_top_y do
                      write_wall_column(
                        acc,
                        x,
                        z,
                        span_bot,
                        walkway_y,
                        parapet?,
                        merlon?,
                        by1 - 1,
                        span_bot
                      )
                    else
                      acc
                    end

                  clear_above_surface(acc, x, z, max(actual_top_y, arch_clear_top), sy)

                :error ->
                  # 陆地列：向下实心扎根至真实裸地/台地（min(sy, base_y) 向下再入土 1 格防斜坡露底）
                  foot_bot = clamp(min(sy + 1, base_y), by0, walkway_y)
                  reserve_from = min(base_y + 1, walkway_y)

                  acc
                  |> write_wall_column(
                    x,
                    z,
                    foot_bot,
                    walkway_y,
                    parapet?,
                    merlon?,
                    by1 - 1,
                    reserve_from
                  )
                  |> clear_above_surface(x, z, actual_top_y, sy)
              end
            end
          else
            acc
          end
        end)
      end)
    end
  end

  defp apply_linear_chain(acc, %{kind: "pier"} = chain, _nodes_by_id) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    {px0, px1, pz0, pz1} = polyline_bbox_int(chain.points, 1.5, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          if dist_to_polyline({x + 0.5, z + 0.5}, chain.points, false) <= 1.25 do
            sy = clamp(Map.get(acc.surface_y, {x, z}, by0), by0, by1 - 1)
            deck_y = min(sy + 1, by1 - 1)

            acc
            |> put_edit_counted({x, deck_y, z}, @pier_deck_material)
            |> reserve_macro({x, deck_y, z})
          else
            acc
          end
        end)
      end)
    end
  end

  defp apply_linear_chain(acc, _other, _nodes_by_id), do: acc

  defp write_wall_column(acc, x, z, y_bot, walkway_y, parapet?, merlon?, max_y, reserve_from) do
    acc =
      if y_bot <= walkway_y - 1 do
        Enum.reduce(y_bot..(walkway_y - 1), acc, fn y, a ->
          a = put_edit_counted(a, {x, y, z}, @wall_body_material)
          if y >= reserve_from, do: reserve_macro(a, {x, y, z}), else: a
        end)
      else
        acc
      end

    acc =
      if walkway_y >= y_bot and walkway_y <= max_y do
        acc
        |> put_edit_counted({x, walkway_y, z}, @wall_trim_material)
        |> reserve_macro({x, walkway_y, z})
      else
        acc
      end

    acc =
      if parapet? and walkway_y + 1 <= max_y do
        acc
        |> put_edit_counted({x, walkway_y + 1, z}, @wall_body_material)
        |> reserve_macro({x, walkway_y + 1, z})
      else
        acc
      end

    if merlon? and walkway_y + 2 <= max_y do
      acc
      |> put_edit_counted({x, walkway_y + 2, z}, @wall_trim_material)
      |> reserve_macro({x, walkway_y + 2, z})
    else
      acc
    end
  end

  # 构建城墙中轴线 1 m 步长基面高程剖面：横断面取陆地最大有效支撑高程，跨渠线性桥接，再做 3 点中值滤波抑单格尖刺
  defp build_wall_base_profile(acc, pts, closed, by0, by1_inc) do
    segs =
      if closed,
        do: Enum.zip(pts, tl(pts) ++ [hd(pts)]),
        else: Enum.zip(pts, tl(pts))

    {total_len, seg_info} =
      Enum.reduce(segs, {0.0, []}, fn {{ax, az}, {bx, bz}}, {cum, list} ->
        dx = bx - ax
        dz = bz - az
        len = :math.sqrt(dx * dx + dz * dz)

        if len <= 1.0e-6 do
          {cum, list}
        else
          # 右手法线 (-dz/len, dx/len)
          {cum + len, [{cum, len, ax, az, dx / len, dz / len, -dz / len, dx / len} | list]}
        end
      end)

    seg_info = Enum.reverse(seg_info)
    n_samples = max(1, ceil(total_len))

    raw =
      for i <- 0..n_samples do
        s = min(i * 1.0, total_len)
        {px, pz, nx, nz} = sample_polyline_point_and_normal(seg_info, s, hd(pts))
        cx = floor(px)
        cz = floor(pz)

        if Map.has_key?(acc.channel_columns, {cx, cz}) do
          :channel
        else
          # 取横断面 [-1, 0, +1] 陆地列的最高有效支撑面，确保沿台地边修墙时顶面与台地齐平
          land_ys =
            for off <- [-1.0, 0.0, 1.0],
                sx = floor(px + nx * off),
                sz = floor(pz + nz * off),
                not Map.has_key?(acc.channel_columns, {sx, sz}),
                y = Map.get(acc.surface_y, {sx, sz}),
                is_integer(y) do
              clamp(y, by0, by1_inc)
            end

          case land_ys do
            [] -> :channel
            ys -> Enum.max(ys)
          end
        end
      end
      |> List.to_tuple()

    bridged = bridge_channel_gaps(raw, by0)
    smoothed = median3_profile(bridged)
    {total_len, n_samples, smoothed}
  end

  defp sample_polyline_point_and_normal([], _s, {ax, az}), do: {ax, az, 0.0, 1.0}

  defp sample_polyline_point_and_normal([{cum, len, ax, az, ux, uz, nx, nz} | rest], s, fallback) do
    if s <= cum + len or rest == [] do
      local = clamp_float(s - cum, 0.0, len)
      {ax + ux * local, az + uz * local, nx, nz}
    else
      sample_polyline_point_and_normal(rest, s, fallback)
    end
  end

  defp bridge_channel_gaps(raw, fallback_y) do
    n = tuple_size(raw)

    0..(n - 1)
    |> Enum.map(fn i ->
      case elem(raw, i) do
        y when is_integer(y) ->
          y

        :channel ->
          left = find_nearest_land(raw, i - 1, -1)
          right = find_nearest_land(raw, i + 1, 1)

          case {left, right} do
            {{li, ly}, {ri, ry}} ->
              t = (i - li) / max(ri - li, 1)
              round(ly + (ry - ly) * t)

            {{_li, ly}, nil} ->
              ly

            {nil, {_ri, ry}} ->
              ry

            {nil, nil} ->
              fallback_y
          end
      end
    end)
    |> List.to_tuple()
  end

  defp find_nearest_land(raw, idx, step) do
    n = tuple_size(raw)

    if idx < 0 or idx >= n do
      nil
    else
      case elem(raw, idx) do
        y when is_integer(y) -> {idx, y}
        :channel -> find_nearest_land(raw, idx + step, step)
      end
    end
  end

  defp median3_profile(tuple) do
    n = tuple_size(tuple)

    if n < 3 do
      tuple
    else
      0..(n - 1)
      |> Enum.map(fn i ->
        a = elem(tuple, max(0, i - 1))
        b = elem(tuple, i)
        c = elem(tuple, min(n - 1, i + 1))
        Enum.at(Enum.sort([a, b, c]), 1)
      end)
      |> List.to_tuple()
    end
  end

  defp sample_wall_profile({_total_len, n_samples, profile_tuple}, along, fallback_y) do
    if tuple_size(profile_tuple) == 0 do
      fallback_y
    else
      idx = clamp(round(along), 0, min(n_samples, tuple_size(profile_tuple) - 1))
      elem(profile_tuple, idx)
    end
  end

  # ---- Layer E：复用 VoxelRegion.Prefab 真实几何与地基策略 ----

  defp apply_placements(acc, placements, catalog) do
    Enum.reduce_while(placements, {:ok, acc}, fn pl, {:ok, acc} ->
      case resolve_placement(acc, pl, catalog) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:skip, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp resolve_placement(acc, pl, catalog) do
    {:ok, def_id} = Base.decode16(pl.prefab_id, case: :lower)

    with {:ok, compiled_def} <- fetch_definition(catalog, def_id, pl),
         :ok <- Prefabs.prefab_alignment(compiled_def, pl.anchor_micro) do
      # 严格复用 VoxelRegion.Prefab 唯一几何展开：宏格 + 微格所在宏格
      macro_cells =
        Prefab.macro_footprint(compiled_def, pl.anchor_micro, pl.orientation_24)
        |> Enum.map(&elem(&1, 0))

      micro_macros =
        Prefab.footprint(compiled_def, pl.anchor_micro, pl.orientation_24)
        |> Enum.map(fn {micro, _} -> elem(Prefab.macro_slot(micro), 0) end)

      footprint_macros = Enum.uniq(macro_cells ++ micro_macros) |> Enum.sort()

      cond do
        not Enum.all?(footprint_macros, &in_box?(&1, acc.bounds)) ->
          if pl.required do
            {:error, {:placement_out_of_bounds, pl.id}}
          else
            {:skip,
             %{
               acc
               | skipped_optional: [
                   %{id: pl.id, reason: :placement_out_of_bounds} | acc.skipped_optional
                 ]
             }}
          end

        true ->
          conflicts = Enum.filter(footprint_macros, &MapSet.member?(acc.reserved_macros, &1))

          if conflicts != [] do
            if pl.required do
              {:error, {:placement_conflict, pl.id, conflicts}}
            else
              {:skip,
               %{
                 acc
                 | skipped_optional: [
                     %{id: pl.id, reason: :placement_conflict} | acc.skipped_optional
                   ]
               }}
            end
          else
            acc = clear_placement_vegetation(acc, footprint_macros)
            acc = apply_plinth(acc, footprint_macros, pl.plinth_policy)
            reserved = Enum.reduce(footprint_macros, acc.reserved_macros, &MapSet.put(&2, &1))

            record = %{
              id: pl.id,
              definition_id: def_id,
              anchor_micro: pl.anchor_micro,
              orientation: pl.orientation_24,
              phase_id: pl.phase_id
            }

            {:ok, %{acc | reserved_macros: reserved, prefabs: [record | acc.prefabs]}}
          end
      end
    end
  end

  defp fetch_definition(catalog, def_id, pl) do
    case Map.fetch(catalog, def_id) do
      {:ok, compiled} -> {:ok, compiled}
      :error -> {:error, {:definition_not_found, pl.id, pl.prefab_id}}
    end
  end

  defp apply_plinth(acc, _footprint_macros, %{kind: "none"}), do: acc

  defp apply_plinth(acc, footprint_macros, %{
         kind: "auto_plinth",
         material: mat,
         max_depth_m: max_d
       }) do
    {{_, by0, _}, _} = acc.bounds

    # 每个 (x, z) 列取该建筑最底层的 min_y，向下填到地表之上（不超过 max_depth_m）
    bottom_by_xz =
      Enum.reduce(footprint_macros, %{}, fn {x, y, z}, m ->
        Map.update(m, {x, z}, y, &min(&1, y))
      end)

    Enum.reduce(bottom_by_xz, acc, fn {{x, z}, min_y}, acc ->
      sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
      top_fill = min_y - 1
      bot_fill = max(max(sy + 1, min_y - max_d), by0)

      cond do
        # 建筑自带地下基座/地窖（min_y <= sy）：切出对应基槽，避免与台地实心格冲突
        sy >= min_y ->
          {{_, _, _}, {_, by1, _}} = acc.bounds

          Enum.reduce(min_y..min(sy, by1 - 1), acc, fn y, a ->
            put_edit_counted(a, {x, y, z}, 0)
          end)

        # 建筑悬挑于坡地之上（min_y > sy）：向下补砌石质台座支撑至地表
        bot_fill <= top_fill ->
          Enum.reduce(bot_fill..top_fill, acc, fn y, a ->
            put_edit_counted(a, {x, y, z}, mat)
          end)

        true ->
          acc
      end
    end)
  end

  defp apply_plinth(acc, footprint_macros, %{kind: "cut_to_anchor"}) do
    {{_, by0, _}, {_, by1, _}} = acc.bounds

    bottom_by_xz =
      Enum.reduce(footprint_macros, %{}, fn {x, y, z}, m ->
        Map.update(m, {x, z}, y, &min(&1, y))
      end)

    Enum.reduce(bottom_by_xz, acc, fn {{x, z}, min_y}, acc ->
      sy = Map.get(acc.surface_y, {x, z}, by0 - 1)

      if sy >= min_y do
        Enum.reduce(min_y..min(sy, by1 - 1), acc, fn y, a ->
          put_edit_counted(a, {x, y, z}, 0)
        end)
      else
        acc
      end
    end)
  end

  # ---- 格编辑与几何辅助 ----

  defp clear_placement_vegetation(acc, footprint_macros) do
    # 清除建筑落位足迹内及上方残留的自然树干/树冠/花草（从裸地 sy 以上清至 raw_top，不动已保留结构或真实土壤）
    xs_zs =
      footprint_macros
      |> Enum.map(fn {x, _y, z} -> {x, z} end)
      |> Enum.uniq()

    Enum.reduce(xs_zs, acc, fn {x, z}, a ->
      sy = Map.get(a.surface_y, {x, z})
      if is_integer(sy), do: clear_above_surface(a, x, z, sy, sy), else: a
    end)
  end

  defp current_material(acc, coord) do
    Map.get(acc.edits, coord, Map.get(acc.orig_cells, coord, 0))
  end

  # 清理 (x, z) 列上 keep_top_y 以上的非保留格（主用于整地/修路/筑墙/落建筑时彻底清树，不留悬空树冠）；
  # 若本列原有野生树干被施工砍断，联动清理其周围 TREE_RADIUS=3 内的孤立悬空树叶（不误伤相邻保留树）。
  defp clear_above_surface(acc, x, z, keep_top_y, bare_base_y) do
    {{_, _by0, _}, {_, by1, _}} = acc.bounds
    raw_top = Map.get(acc.raw_top_y, {x, z}, keep_top_y)
    top_y = min(raw_top, by1 - 1)

    acc =
      if keep_top_y + 1 <= top_y do
        Enum.reduce((keep_top_y + 1)..top_y, acc, fn y, a ->
          coord = {x, y, z}

          if MapSet.member?(a.reserved_macros, coord) do
            a
          else
            if current_material(a, coord) != 0,
              do: put_edit_counted(a, coord, 0),
              else: a
          end
        end)
      else
        acc
      end

    acc = %{acc | raw_top_y: Map.put(acc.raw_top_y, {x, z}, min(keep_top_y, by1 - 1))}

    if MapSet.member?(acc.wild_trunk_columns, {x, z}) do
      remaining_trunks = MapSet.delete(acc.wild_trunk_columns, {x, z})
      acc = %{acc | wild_trunk_columns: remaining_trunks}
      clear_felled_tree_canopy(acc, x, z, bare_base_y)
    else
      acc
    end
  end

  defp clear_felled_tree_canopy(acc, tx, tz, base_y) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    nx0 = max(bx0, tx - @tree_canopy_radius_m)
    nx1 = min(bx1 - 1, tx + @tree_canopy_radius_m)
    nz0 = max(bz0, tz - @tree_canopy_radius_m)
    nz1 = min(bz1 - 1, tz + @tree_canopy_radius_m)
    ny0 = max(by0, base_y)
    ny1 = min(by1 - 1, base_y + @tree_canopy_max_height_m)

    if nx0 > nx1 or nz0 > nz1 or ny0 > ny1 do
      acc
    else
      Enum.reduce(nx0..nx1, acc, fn nx, a1 ->
        Enum.reduce(nz0..nz1, a1, fn nz, a2 ->
          if closer_surviving_trunk?(a2.wild_trunk_columns, nx, nz, tx, tz) do
            a2
          else
            Enum.reduce(ny0..ny1, a2, fn ny, a3 ->
              coord = {nx, ny, nz}

              if not MapSet.member?(a3.reserved_macros, coord) and
                   Materials.leaves?(current_material(a3, coord)) do
                put_edit_counted(a3, coord, 0)
              else
                a3
              end
            end)
          end
        end)
      end)
    end
  end

  defp closer_surviving_trunk?(trunks, nx, nz, felled_x, felled_z) do
    felled_d2 = (nx - felled_x) * (nx - felled_x) + (nz - felled_z) * (nz - felled_z)

    Enum.any?((nx - @tree_canopy_radius_m)..(nx + @tree_canopy_radius_m), fn cx ->
      Enum.any?((nz - @tree_canopy_radius_m)..(nz + @tree_canopy_radius_m), fn cz ->
        MapSet.member?(trunks, {cx, cz}) and
          (nx - cx) * (nx - cx) + (nz - cz) * (nz - cz) <= felled_d2
      end)
    end)
  end

  defp put_edit_counted(acc, coord, new_mat) do
    if in_box?(coord, acc.bounds) do
      prev_mat = Map.get(acc.edits, coord, Map.get(acc.orig_cells, coord, 0))

      {cut, fill} =
        cond do
          prev_mat == 0 and new_mat != 0 -> {acc.cut_cells, acc.fill_cells + 1}
          prev_mat != 0 and new_mat == 0 -> {acc.cut_cells + 1, acc.fill_cells}
          true -> {acc.cut_cells, acc.fill_cells}
        end

      %{acc | edits: Map.put(acc.edits, coord, new_mat), cut_cells: cut, fill_cells: fill}
    else
      acc
    end
  end

  defp reserve_macro(acc, coord) do
    if in_box?(coord, acc.bounds),
      do: %{acc | reserved_macros: MapSet.put(acc.reserved_macros, coord)},
      else: acc
  end

  defp clear_and_reserve_headroom(acc, x, base_y, z, height) do
    {{_, _, _}, {_, by1, _}} = acc.bounds
    top = min(base_y + height, by1 - 1)

    if base_y + 1 <= top do
      Enum.reduce((base_y + 1)..top, acc, fn y, a ->
        a |> put_edit_counted({x, y, z}, 0) |> reserve_macro({x, y, z})
      end)
    else
      acc
    end
  end

  defp in_box?({x, y, z}, {{x0, y0, z0}, {x1, y1, z1}}),
    do: x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1

  defp box_contains_box?({{ax0, ay0, az0}, {ax1, ay1, az1}}, {{bx0, by0, bz0}, {bx1, by1, bz1}}),
    do: ax0 <= bx0 and ay0 <= by0 and az0 <= bz0 and ax1 >= bx1 and ay1 >= by1 and az1 >= bz1

  defp clamp(v, lo, hi), do: max(lo, min(hi, v))
  defp clamp_float(v, lo, hi), do: max(lo, min(hi, v))

  defp poly_bbox_int(poly, bx0, bx1, bz0, bz1) do
    {min_x, max_x, min_z, max_z} =
      Enum.reduce(poly, {1.0e18, -1.0e18, 1.0e18, -1.0e18}, fn {x, z}, {nx, xx, nz, xz} ->
        {min(nx, x), max(xx, x), min(nz, z), max(xz, z)}
      end)

    {max(bx0, floor(min_x)), min(bx1, ceil(max_x)), max(bz0, floor(min_z)), min(bz1, ceil(max_z))}
  end

  defp polyline_bbox_int(pts, pad, bx0, bx1, bz0, bz1) do
    {min_x, max_x, min_z, max_z} =
      Enum.reduce(pts, {1.0e18, -1.0e18, 1.0e18, -1.0e18}, fn {x, z}, {nx, xx, nz, xz} ->
        {min(nx, x), max(xx, x), min(nz, z), max(xz, z)}
      end)

    {
      max(bx0, floor(min_x - pad)),
      min(bx1, ceil(max_x + pad)),
      max(bz0, floor(min_z - pad)),
      min(bz1, ceil(max_z + pad))
    }
  end

  # 射线法判定点是否在简单多边形内
  defp point_in_polygon?({px, pz}, poly) do
    edges = Enum.zip(poly, tl(poly) ++ [hd(poly)])

    Enum.reduce(edges, false, fn {{ax, az}, {bx, bz}}, inside ->
      crosses = az > pz != bz > pz

      if crosses do
        x_int = ax + (pz - az) * (bx - ax) / (bz - az)
        if px < x_int, do: not inside, else: inside
      else
        inside
      end
    end)
  end

  defp dist_to_polyline(pt, pts, closed) do
    segs =
      if closed,
        do: Enum.zip(pts, tl(pts) ++ [hd(pts)]),
        else: Enum.zip(pts, tl(pts))

    Enum.reduce(segs, 1.0e18, fn {a, b}, best ->
      min(best, point_to_segment_dist(pt, a, b))
    end)
  end

  defp polyline_length(pts) do
    Enum.zip(pts, tl(pts))
    |> Enum.reduce(0.0, fn {{ax, az}, {bx, bz}}, acc ->
      acc + :math.sqrt((bx - ax) ** 2 + (bz - az) ** 2)
    end)
  end

  defp project_to_polyline_signed({px, pz}, pts, closed) do
    segs =
      if closed,
        do: Enum.zip(pts, tl(pts) ++ [hd(pts)]),
        else: Enum.zip(pts, tl(pts))

    {best_dist, best_along, best_signed, _cum} =
      Enum.reduce(segs, {1.0e18, 0.0, 0.0, 0.0}, fn {{ax, az}, {bx, bz}}, {bd, ba, bs, cum} ->
        dx = bx - ax
        dz = bz - az
        len2 = dx * dx + dz * dz
        len = :math.sqrt(len2)

        t =
          if len2 <= 1.0e-9,
            do: 0.0,
            else: clamp_float(((px - ax) * dx + (pz - az) * dz) / len2, 0.0, 1.0)

        qx = ax + t * dx
        qz = az + t * dz
        d = :math.sqrt((px - qx) ** 2 + (pz - qz) ** 2)

        if d < bd do
          # 2D 叉积符号：在有向线段右侧（顺时针闭合围城的外侧）为正
          signed =
            if len <= 1.0e-9,
              do: 0.0,
              else: ((px - ax) * -dz + (pz - az) * dx) / len

          {d, cum + t * len, signed, cum + len}
        else
          {bd, ba, bs, cum + len}
        end
      end)

    {best_dist, best_along, best_signed}
  end

  defp project_to_polyline({px, pz}, pts) do
    segs = Enum.zip(pts, tl(pts))

    {best_dist, best_along, _cum} =
      Enum.reduce(segs, {1.0e18, 0.0, 0.0}, fn {{ax, az}, {bx, bz}}, {bd, ba, cum} ->
        dx = bx - ax
        dz = bz - az
        len2 = dx * dx + dz * dz
        len = :math.sqrt(len2)

        t =
          if len2 <= 1.0e-9,
            do: 0.0,
            else: clamp_float(((px - ax) * dx + (pz - az) * dz) / len2, 0.0, 1.0)

        qx = ax + t * dx
        qz = az + t * dz
        d = :math.sqrt((px - qx) ** 2 + (pz - qz) ** 2)

        if d < bd, do: {d, cum + t * len, cum + len}, else: {bd, ba, cum + len}
      end)

    {best_dist, best_along}
  end

  defp nearest_point_on_polygon({px, pz}, poly) do
    segs = Enum.zip(poly, tl(poly) ++ [hd(poly)])

    Enum.reduce(segs, {1.0e18, {px, pz}}, fn {{ax, az}, {bx, bz}}, {best_d, best_q} ->
      dx = bx - ax
      dz = bz - az
      len2 = dx * dx + dz * dz

      t =
        if len2 <= 1.0e-9,
          do: 0.0,
          else: clamp_float(((px - ax) * dx + (pz - az) * dz) / len2, 0.0, 1.0)

      qx = ax + t * dx
      qz = az + t * dz
      d = :math.sqrt((px - qx) ** 2 + (pz - qz) ** 2)
      if d < best_d, do: {d, {qx, qz}}, else: {best_d, best_q}
    end)
  end

  defp point_to_segment_dist({px, pz}, {ax, az}, {bx, bz}) do
    dx = bx - ax
    dz = bz - az
    len2 = dx * dx + dz * dz

    t =
      if len2 <= 1.0e-9,
        do: 0.0,
        else: clamp_float(((px - ax) * dx + (pz - az) * dz) / len2, 0.0, 1.0)

    qx = ax + t * dx
    qz = az + t * dz
    :math.sqrt((px - qx) ** 2 + (pz - qz) ** 2)
  end
end
