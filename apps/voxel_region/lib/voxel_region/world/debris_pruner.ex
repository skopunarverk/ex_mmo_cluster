defmodule VoxelRegion.World.DebrisPruner do
  @moduledoc """
  Phase 3 有界微渣清理（Bounded Debris Pruning，`K_max = 16` 颗 `1/8 m` 微格）。

  仅在主破坏实际移除 `granularity: 1` 微格或 Fine64 Solid 活砖后运行于候选状态上，严格遵守四条早停保护不变量：
  (a) 触及实占非液体、非花草 `1 m` 宏格即判为锚定；
  (b) 连通分量大小达到 `K_max + 1`（17 颗微格）即早停保留——四柱吊脚楼二层、桥梁、浮空岛绝不凭空消失；
  (c) 触及未驻留页或 `decoded` 缺失边界即早停保留（禁止把缺失当空气）；
  (d) 触及无权格、`:system` 跨保护区主体、整件/机构（`local_damage == false`）、附着附件或挂载固定结构即早停保留。
  """
  alias VoxelRegion.{Access, Attachments, Prefab, Protection, RefinedSlots}
  alias VoxelRegion.World.{Canonical, Edits, Fine, Pages, Structures}

  @max_debris_cells 16
  @dirs [{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}]

  @doc "最大允许清理的孤立微渣颗数上限（超过即视作大结构，绝不误删）。"
  def max_debris_cells, do: @max_debris_cells

  @doc """
  先在内存候选态应用主破坏移除的 `removed_micros`（微格坐标或含 `:micro` 映射）与 `fine_removed_bricks`，
  再执行有界微渣清理（供工具、投射物、热燃烧与爆破四条路径共用，避免重复构造候选态）。
  """
  def prune_after_removals(state, principal, removed_micros, fine_removed_bricks, opts \\ [])
  def prune_after_removals(_state, _principal, [], [], _opts), do: {[], []}

  def prune_after_removals(state, principal, removed_micros, fine_removed_bricks, opts) do
    micro_coords =
      Enum.map(removed_micros, fn
        %{micro: micro} -> micro
        micro when is_tuple(micro) -> micro
      end)

    cand =
      Enum.reduce(micro_coords, state, fn micro, s ->
        {cell, slot} = Prefab.macro_slot(micro)

        case Map.fetch(s.refined, cell) do
          {:ok, refined} ->
            slots = RefinedSlots.to_map(refined) |> Map.delete(slot)
            Canonical.put_refined(s, cell, slots)

          :error ->
            s
        end
      end)

    {cand, _, _} =
      if fine_removed_bricks == [] do
        {cand, [], []}
      else
        Fine.apply_brick_removals(cand, fine_removed_bricks)
      end

    all_coords = micro_coords ++ Enum.map(fine_removed_bricks, & &1.micro)
    prune(cand, principal, all_coords, opts)
  end

  @doc """
  对刚刚移除了 `removed_micros`（微格坐标列表）之后的候选世界状态 `state` 执行有界微渣剪枝。
  返回 `{pruned_refined_entries, pruned_fine_entries}`，每项携带精确归属与材质供调用方分源结算。
  """
  def prune(state, principal, removed_micros, opts \\ [])
  def prune(_state, _principal, [], _opts), do: {[], []}

  def prune(state, principal, removed_micros, opts) do
    k_max = Keyword.get(opts, :max_cells, @max_debris_cells)
    attached_micros = attached_micro_set(state)
    mounted_macros = mounted_macro_set(state)

    # 先对已移除坐标排序，确保跨保护区边界同时移除多格时 seed_macro 选择完全确定
    seeds =
      removed_micros
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reduce(%{}, fn micro, acc ->
        seed_macro = elem(Prefab.macro_slot(micro), 0)

        Enum.reduce(@dirs, acc, fn {dx, dy, dz}, inner ->
          {x, y, z} = micro
          nb = {x + dx, y + dy, z + dz}
          if Map.has_key?(inner, nb), do: inner, else: Map.put(inner, nb, seed_macro)
        end)
      end)
      |> Enum.sort_by(&elem(&1, 0))

    {_, _, pruned_refined, pruned_fine} =
      Enum.reduce(seeds, {MapSet.new(), MapSet.new(), [], []}, fn {seed, seed_macro}, {visited, anchored, pr_ref, pr_fine} ->
        if MapSet.member?(visited, seed) or MapSet.member?(anchored, seed) do
          {visited, anchored, pr_ref, pr_fine}
        else
          case inspect_micro(state, principal, seed, seed_macro, attached_micros, mounted_macros) do
            {:prunable, info} ->
              case bfs_component(state, principal, seed, info, seed_macro, k_max, anchored, attached_micros, mounted_macros) do
                {:anchored, comp_set} ->
                  {visited, MapSet.union(anchored, comp_set), pr_ref, pr_fine}

                {:prunable, comp_infos} ->
                  comp_coords = Enum.map(comp_infos, & &1.micro)
                  next_visited = Enum.into(comp_coords, visited)

                  {next_ref, next_fine} =
                    Enum.reduce(comp_infos, {pr_ref, pr_fine}, fn item, {r_acc, f_acc} ->
                      if item.fine?, do: {r_acc, [item | f_acc]}, else: {[item | r_acc], f_acc}
                    end)

                  {next_visited, anchored, next_ref, next_fine}
              end

            _ ->
              {visited, anchored, pr_ref, pr_fine}
          end
        end
      end)

    {Enum.reverse(pruned_refined), Enum.reverse(pruned_fine)}
  end

  defp bfs_component(state, principal, seed, seed_info, seed_macro, k_max, global_anchored, attached_micros, mounted_macros) do
    queue = :queue.in(seed, :queue.new())
    seen = %{seed => seed_info}
    do_bfs(queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros)
  end

  defp do_bfs(queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:prunable, seen |> Map.values() |> Enum.sort_by(& &1.micro)}

      {{:value, {x, y, z}}, rest_q} ->
        expand_neighbors(@dirs, {x, y, z}, rest_q, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros)
    end
  end

  defp expand_neighbors([], _cur, queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros) do
    do_bfs(queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros)
  end

  defp expand_neighbors([{dx, dy, dz} | more], {x, y, z} = cur, queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros) do
    nb = {x + dx, y + dy, z + dz}

    cond do
      Map.has_key?(seen, nb) ->
        expand_neighbors(more, cur, queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros)

      MapSet.member?(global_anchored, nb) ->
        {:anchored, MapSet.new(Map.keys(seen))}

      true ->
        case inspect_micro(state, principal, nb, seed_macro, attached_micros, mounted_macros) do
          :air ->
            expand_neighbors(more, cur, queue, seen, state, principal, seed_macro, k_max, global_anchored, attached_micros, mounted_macros)

          :anchored ->
            {:anchored, MapSet.new(Map.keys(seen))}

          {:prunable, info} ->
            if map_size(seen) >= k_max do
              # 已达 K_max + 1（第 17 颗）：大结构早停保护！
              {:anchored, MapSet.new([nb | Map.keys(seen)])}
            else
              expand_neighbors(
                more,
                cur,
                :queue.in(nb, queue),
                Map.put(seen, nb, info),
                state,
                principal,
                seed_macro,
                k_max,
                global_anchored,
                attached_micros,
                mounted_macros
              )
            end
        end
    end
  end

  # 返回 :air | :anchored | {:prunable, info}
  defp inspect_micro(state, principal, micro, seed_macro, attached_micros, mounted_macros) do
    {cell, slot} = Prefab.macro_slot(micro)

    cond do
      not Edits.valid_edit_coord?(cell) ->
        :anchored

      not page_loaded?(state, cell) ->
        :anchored

      true ->
        with {:ok, slots} <- Map.fetch(state.refined, cell),
             {:ok, {mat_id, owner}} <- RefinedSlots.fetch(slots, slot) do
          if can_prune_cell?(state, principal, micro, cell, seed_macro, owner, false, attached_micros, mounted_macros) do
            {:prunable, %{micro: micro, owner: owner, material: mat_id, fine?: false}}
          else
            :anchored
          end
        else
          _ ->
            case Fine.solid_at(state, micro) do
              {:ok, mat_id, owner, brick_idx, _mass_frac} ->
                if can_prune_cell?(state, principal, micro, cell, seed_macro, owner, true, attached_micros, mounted_macros) do
                  {:prunable, %{micro: micro, owner: owner, material: mat_id, fine?: true, fine_brick: brick_idx}}
                else
                  :anchored
                end

              :error ->
                if is_map_key(state.refined, cell) or Fine.solid_reserved?(state, cell),
                  do: :air,
                  else: inspect_macro_cell(state, cell)
            end
        end
    end
  end

  defp inspect_macro_cell(state, cell) do
    case Canonical.cell_value(state, 0, cell) do
      {:ok, {0, _}, _} ->
        :air

      {:ok, {mat, _}, _} ->
        if MmoContracts.VoxelMaterialCatalog.blocks_movement?(mat) and not VoxelRegion.Phase.liquid?(mat),
          do: :anchored,
          else: :air

      # 基底读缺失 / 未解码：绝不视同空气（铁律 3）
      {:error, _, _} ->
        :anchored
    end
  end

  defp page_loaded?(state, cell) do
    region = Canonical.region_of(cell)
    Pages.resident?(state, {0, region}) and Map.get(state.decoded, {0, region}) != :missing
  end

  defp can_prune_cell?(state, principal, micro, cell, seed_macro, owner, fine?, attached_micros, mounted_macros) do
    structural? = fine? or Canonical.local_damage_owner?(state, owner)
    unattached? = not MapSet.member?(attached_micros, micro) and not MapSet.member?(mounted_macros, cell)

    authorized? =
      case principal do
        :system ->
          Protection.same_holder?(state.protection, seed_macro, cell) and Edits.guard_damage(state, cell, :system) == :ok

        other ->
          Access.writable?(other, state.protection, [cell]) and Edits.guard_damage(state, cell, other) == :ok
      end

    structural? and unattached? and authorized?
  end

  defp attached_micro_set(%{attachments: attachments}) when map_size(attachments) == 0, do: MapSet.new()

  defp attached_micro_set(%{attachments: attachments}) do
    # 面附件依托 anchor 与 -1 侧双格、棱附件依托 4 邻微格，全部展开保护。
    Enum.reduce(attachments, MapSet.new(), fn {slot, _}, acc ->
      Enum.into(Attachments.neighbors(slot), acc)
    end)
  end

  defp attached_micro_set(_), do: MapSet.new()

  defp mounted_macro_set(state) do
    # 生产真值在 `World.Structures.all(state)`（`state.thermal.structures`）；同时保留兼容测试简化夹具的挂载提取。
    from_thermal =
      for {_id, %{body: %{contact: %{mounted: true, cell: cell}}}} <- Structures.all(state),
          is_tuple(cell),
          into: MapSet.new(),
          do: cell

    from_thermal
  end
end
