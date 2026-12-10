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
  alias VoxelRegion.Prefab
  alias VoxelRegion.World.Prefabs

  @wall_height_m 4
  @wall_material 11
  @road_headroom_m 3
  @bridge_pier_spacing_m 8
  @bridge_pier_material 11
  @pier_deck_material 19

  @type site :: %{
          seq: non_neg_integer(),
          box: CityPlan.box3i(),
          cells: %{required({integer(), integer(), integer()}) => non_neg_integer()},
          surface_y: %{required({integer(), integer()}) => integer()},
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

  @doc "从 `World.parcel_export/2` 的冻结切点构造编译器场地输入。"
  @spec site_from_parcel(map()) :: site()
  def site_from_parcel(%{box: {{x0, y0, z0}, {x1, y1, z1}} = box, cells: raw_cells} = parcel) do
    cells =
      Map.new(raw_cells, fn
        {coord, {mat, _skins}} -> {coord, mat}
        {coord, mat} when is_integer(mat) -> {coord, mat}
      end)

    surface_y =
      for x <- x0..(x1 - 1), z <- z0..(z1 - 1), into: %{} do
        top =
          Enum.reduce((y1 - 1)..y0//-1, nil, fn y, acc ->
            if acc != nil do
              acc
            else
              if Map.get(cells, {x, y, z}, 0) != 0, do: y, else: nil
            end
          end)

        {{x, z}, top || y0 - 1}
      end

    # 已有实例占用的宏格（导出切点若含实例则登记为已有占用，避免新建落位静默覆盖已有实例）
    existing_macro_owners = Map.get(parcel, :macro_owners, %{}) |> Map.keys()
    existing_refined = Map.get(parcel, :refined, %{}) |> Map.keys()
    occupied_macros = MapSet.new(existing_macro_owners ++ existing_refined)

    %{
      seq: Map.get(parcel, :seq, 0),
      box: box,
      cells: cells,
      surface_y: surface_y,
      occupied_macros: occupied_macros
    }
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

        {:ok,
         %{
           plan_id: plan.plan_id,
           source_seq: site.seq,
           bounds_macro_xyz: plan.bounds_macro_xyz,
           edits: final_edits,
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
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = acc.bounds
    {px0, px1, pz0, pz1} = poly_bbox_int(ew.polygon_xz, bx0, bx1 - 1, bz0, bz1 - 1)
    target_y = ew.target_y

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          # 按格心 (x + 0.5, z + 0.5) 判定是否在多边形内（与手算边界一致）
          if point_in_polygon?({x + 0.5, z + 0.5}, ew.polygon_xz) do
            sy = Map.get(acc.surface_y, {x, z}, by0 - 1)

            acc =
              cond do
                sy < target_y ->
                  # 填方：sy+1 .. target_y-1 填料，target_y 面料
                  acc =
                    if sy + 1 <= target_y - 1 do
                      Enum.reduce((sy + 1)..(target_y - 1), acc, fn y, a ->
                        put_edit_counted(a, {x, y, z}, ew.fill_material)
                      end)
                    else
                      acc
                    end

                  put_edit_counted(acc, {x, target_y, z}, ew.surface_material)

                sy > target_y ->
                  # 挖方：target_y+1 .. min(sy, by1-1) 置空气 0，表层 target_y 换面料
                  top_cut = min(sy, by1 - 1)

                  acc =
                    Enum.reduce((target_y + 1)..top_cut, acc, fn y, a ->
                      put_edit_counted(a, {x, y, z}, 0)
                    end)

                  put_edit_counted(acc, {x, target_y, z}, ew.surface_material)

                true ->
                  # sy == target_y：仅置换表面材质，不产生净增填方或挖方
                  put_edit_counted(acc, {x, target_y, z}, ew.surface_material)
              end

            %{acc | surface_y: Map.put(acc.surface_y, {x, z}, clamp(target_y, by0 - 1, by1 - 1))}
          else
            acc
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
              top = min(max(sy, ew.water_y), by1 - 1)

              acc =
                if ew.bed_y <= top do
                  Enum.reduce(ew.bed_y..top, acc, fn y, a ->
                    mat = if y == ew.bed_y, do: ew.bank_material, else: 0
                    put_edit_counted(a, {x, y, z}, mat)
                  end)
                else
                  acc
                end

              %{acc | surface_y: Map.put(acc.surface_y, {x, z}, ew.bed_y)}

            d <= half_w + 1.0 ->
              sy = Map.get(acc.surface_y, {x, z}, by0 - 1)
              y = clamp(max(sy, ew.water_y), by0, by1 - 1)
              put_edit_counted(acc, {x, y, z}, ew.bank_material)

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
            acc = put_edit_counted(acc, {x, sy, z}, edge.paving_material)
            clear_and_reserve_headroom(acc, x, sy, z, @road_headroom_m)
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
      polyline_bbox_int(chain.points, 1.0, bx0, bx1 - 1, bz0, bz1 - 1)

    if px0 > px1 or pz0 > pz1 do
      acc
    else
      Enum.reduce(px0..px1, acc, fn x, acc ->
        Enum.reduce(pz0..pz1, acc, fn z, acc ->
          pt = {x + 0.5, z + 0.5}

          if dist_to_polyline(pt, chain.points, chain.closed) <= 0.65 do
            sy = clamp(Map.get(acc.surface_y, {x, z}, by0), by0, by1 - 1)

            in_gate? =
              Enum.any?(openings, fn {{gx, gz}, half_w} ->
                :math.sqrt((elem(pt, 0) - gx) ** 2 + (elem(pt, 1) - gz) ** 2) <= half_w
              end)

            if in_gate? do
              # 门洞显式留出可通行净空并登记占用，禁止建筑落位堵门
              clear_and_reserve_headroom(acc, x, sy, z, @road_headroom_m)
            else
              top_y = min(sy + @wall_height_m, by1 - 1)

              if sy + 1 <= top_y do
                Enum.reduce((sy + 1)..top_y, acc, fn y, a ->
                  a
                  |> put_edit_counted({x, y, z}, @wall_material)
                  |> reserve_macro({x, y, z})
                end)
              else
                acc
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

      if bot_fill <= top_fill do
        Enum.reduce(bot_fill..top_fill, acc, fn y, a ->
          put_edit_counted(a, {x, y, z}, mat)
        end)
      else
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
