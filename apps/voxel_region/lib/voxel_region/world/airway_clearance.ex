defmodule VoxelRegion.World.AirwayClearance do
  @moduledoc """
  分类：全局系统功能。主世界高空航道三维稀疏障碍拆除（浮空岛切片 F3）。

  浮空岛沿路径点落位新锚点时，主世界调用本模块以 `:operator` 权限一次性拆除落入新 3D 岛体包络内的主世界障碍：
  - **绝不扫描数十亿纯空气格**：只检查实际存在的稀疏状态（L0 `overlay` 非空气格、`refined` 细化槽、
    `macro_owners`、`attachments` 与 `liquid_units`）；
  - **整树拆除，不留悬空残片**：触及任一细化槽或宏格归属的 Prefab 实例，沿祖先找到根后整树清除；
  - **保留断桥与地面保护区**：仅拆除新 3D 包络内的障碍体素/实例/附件，不触碰旧锚点遗留的断桥，也不删除下方地面保护区；
  - **幂等防重**：回执记在 `state.material_supplies[{0, {:airway_clearance, key}}]` 并随事务持久化，重试返回原回执。
  """

  require Logger

  alias MmoContracts.FloatingIsland
  alias MmoContracts.Voxel.Refined
  alias VoxelRegion.Attachments
  alias VoxelRegion.World.{Edits, Log, Observation, Prefabs}

  @doc """
  执行一次幂等的航道三维稀疏障碍拆除，返回 GenServer reply 三元组。
  """
  @spec clear(map(), String.t(), FloatingIsland.t(), non_neg_integer(), keyword()) ::
          {:reply, {:ok, map()} | {:error, term()}, map()}
  def clear(state, key, island, step, opts \\ [])

  def clear(state, key, %FloatingIsland{} = island, step, opts)
      when is_binary(key) and byte_size(key) > 0 and is_integer(step) and step >= 0 and
             is_list(opts) do
    margin_m = Keyword.get(opts, :margin_m, 0)

    if is_integer(margin_m) and margin_m >= 0 do
      rkey = {0, {:airway_clearance, key}}

      case Map.fetch(state.material_supplies, rkey) do
        {:ok, receipt} ->
          {:reply, {:ok, receipt}, state}

        :error ->
          case VoxelRegion.World.Fine.seam(state) do
            :ok -> do_clear(state, rkey, key, island, step, margin_m)
            error -> {:reply, error, state}
          end
      end
    else
      {:reply, {:error, :invalid_margin}, state}
    end
  end

  def clear(state, _key, _island, _step, _opts),
    do: {:reply, {:error, :invalid_airway_clearance}, state}

  @doc """
  计算航道清障消息在驻留页表上的最小读取闭包种子（供 `World.Closure` 调用）。
  若该 key 已持有回执则无需装页；否则仅收集稀疏真值中命中的障碍宏格与受影响实例的祖页，绝不展开整片空域。
  """
  @spec closure_seeds(map(), String.t(), FloatingIsland.t(), non_neg_integer(), keyword()) ::
          :none | {[term()], [term()]}
  def closure_seeds(state, key, %FloatingIsland{} = island, step, opts \\ []) do
    margin_m = Keyword.get(opts, :margin_m, 0)

    cond do
      not (is_binary(key) and byte_size(key) > 0 and is_integer(step) and step >= 0 and
             is_integer(margin_m) and margin_m >= 0) ->
        :none

      Map.has_key?(state.material_supplies, {0, {:airway_clearance, key}}) ->
        :none

      true ->
        %{
          edits: edits,
          removed_owners: owners,
          liquid_changes: liquids,
          removed_attachments: aids
        } =
          collect_obstacles(state, island, step, margin_m)

        attachment_cells =
          if MapSet.size(aids) == 0 do
            []
          else
            state.attachments
            |> Enum.filter(fn {_slot, {aid, _}} -> MapSet.member?(aids, aid) end)
            |> Enum.map(&elem(&1, 0))
            |> Attachments.macros()
          end

        cells =
          (Enum.map(edits, &elem(&1, 0)) ++ Map.keys(liquids) ++ attachment_cells)
          |> Enum.uniq()

        owner_ids = MapSet.to_list(owners)

        if cells == [] and owner_ids == [] do
          :none
        else
          {Edits.edit_keys(cells), owner_ids}
        end
    end
  end

  defp do_clear(before, rkey, key, island, step, margin_m) do
    anchor = FloatingIsland.anchor_at_step(island, step)
    box = FloatingIsland.clearance_bounds(island, anchor, margin_m)

    %{
      edits: edits,
      removed_owners: removed_owners,
      removed_attachments: removed_attachments,
      liquid_changes: liquid_changes,
      source_cells: source_cells
    } = collect_obstacles(before, island, step, margin_m)

    receipt = %{
      seq: before.seq + 1,
      key: key,
      island_id: island.id,
      step: step,
      anchor: anchor,
      clearance_bounds: box,
      cleared_cells: length(edits),
      cleared_instances: MapSet.size(removed_owners),
      cleared_attachments: MapSet.size(removed_attachments),
      cleared_liquid_cells: map_size(liquid_changes)
    }

    has_changes? =
      edits != [] or MapSet.size(removed_owners) > 0 or MapSet.size(removed_attachments) > 0 or
        map_size(liquid_changes) > 0

    if has_changes? do
      prepared =
        before
        |> Edits.ensure_sources(source_cells)
        |> Map.update!(:material_supplies, &Map.put(&1, rkey, receipt))

      settlement = %{
        liquid_changes: liquid_changes,
        material_supplies: %{rkey => receipt}
      }

      case Edits.apply_batch(
             prepared,
             :operator,
             edits,
             false,
             settlement,
             removed_owners,
             removed_attachments
           ) do
        {:ok, next} ->
          Logger.info(
            "floating_island_airway_cleared island=#{island.id} step=#{step} anchor=#{inspect(anchor)} " <>
              "seq=#{next.seq} cells=#{receipt.cleared_cells} instances=#{receipt.cleared_instances} " <>
              "attachments=#{receipt.cleared_attachments} liquids=#{receipt.cleared_liquid_cells}"
          )

          {:reply, {:ok, receipt}, next}

        {:error, reason} ->
          Logger.warning(
            "floating_island_airway_clear_failed island=#{island.id} step=#{step} reason=#{inspect(reason)}"
          )

          {:reply, {:error, reason}, before}
      end
    else
      # 空航道：不写任何几何条目，仅持久化幂等清障回执，避免重试重复扫描。
      next = %{
        before
        | seq: before.seq + 1,
          material_supplies: Map.put(before.material_supplies, rkey, receipt)
      }

      txn = %{seq: next.seq, entries: [], coarse: [], material_supplies: %{rkey => receipt}}

      case Log.append_log(before, next, txn, :operator) do
        :ok ->
          next = Log.remember_entry(next, txn)
          Observation.fanout(next, txn)
          next = Observation.fanout_canonical(next, txn, [], [], before)

          Logger.info(
            "floating_island_airway_cleared island=#{island.id} step=#{step} anchor=#{inspect(anchor)} " <>
              "seq=#{next.seq} cells=0 instances=0 attachments=0 liquids=0"
          )

          {:reply, {:ok, receipt}, next}

        {:error, reason} ->
          {:reply, {:error, reason}, before}
      end
    end
  end

  defp collect_obstacles(state, island, step, margin_m) do
    anchor = FloatingIsland.anchor_at_step(island, step)
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = FloatingIsland.clearance_bounds(island, anchor, margin_m)

    hit? = fn {x, y, z} = cell ->
      x >= bx0 and x < bx1 and y >= by0 and y < by1 and z >= bz0 and z < bz1 and
        VoxelRegion.ShardBounds.owns_cell?(state.shard_bounds, cell) and
        FloatingIsland.obstructs_at?(island, cell, anchor, margin_m)
    end

    # 1. 命中的细化槽与宏格归属 -> 找根后整树移除
    refined_owners =
      for {cell, slots} <- state.refined,
          hit?.(cell),
          {_slot, {_m, owner}} <- slots,
          do: owner

    macro_hit_owners =
      for {cell, owner} <- state.macro_owners,
          hit?.(cell),
          do: owner

    seed_owners = Enum.uniq(refined_owners ++ macro_hit_owners)

    roots =
      for id <- Refined.ancestors(state.instances, seed_owners),
          Map.get(state.instances[id], :parent_id, {0, 0}) == {0, 0},
          do: id

    removed_owners =
      Enum.reduce(roots, MapSet.new(), fn root, acc ->
        MapSet.union(acc, Prefabs.subtree_ids(state, root))
      end)

    # 整棵被拆树占用的细化宏格集合（由 apply_batch 的 clear_subtree 自动清出，不再作为宏格 edit 重复写入）
    subtree_refined_cells =
      for {cell, slots} <- state.refined,
          Enum.any?(slots, fn {_slot, {_m, owner}} -> MapSet.member?(removed_owners, owner) end),
          into: MapSet.new(),
          do: cell

    # 整棵被拆树占用的宏格归属集合（需同步置空为空气）
    subtree_macro_cells =
      for {cell, owner} <- state.macro_owners,
          MapSet.member?(removed_owners, owner),
          into: MapSet.new(),
          do: cell

    # 2. 稀疏 L0 overlay 中命中的非空气宏格
    overlay_hit_cells =
      for {{0, cell}, {m, _skins}} <- state.overlay,
          m != 0 and hit?.(cell),
          into: MapSet.new(),
          do: cell

    # 3. 命中的有限液体/散体
    liquid_changes =
      for {cell, q} <- state.liquid_units,
          q > 0 and hit?.(cell),
          into: %{},
          do: {cell, 0}

    # 4. 附件：归属被拆实例树的全部附件 + 独立无主附件中足迹落入航道的附件
    owned_aids =
      for {aid, {owner, _slot}} <- state.attachment_owners,
          MapSet.member?(removed_owners, owner),
          into: MapSet.new(),
          do: aid

    loose_aids =
      for {slot, {aid, _m}} <- state.attachments,
          not Map.has_key?(state.attachment_owners, aid),
          Enum.any?(Attachments.macros([slot]), hit?),
          into: MapSet.new(),
          do: aid

    removed_attachments = MapSet.union(owned_aids, loose_aids)

    macro_clear_cells =
      overlay_hit_cells
      |> MapSet.union(subtree_macro_cells)
      |> MapSet.union(MapSet.new(Map.keys(liquid_changes)))
      |> MapSet.difference(subtree_refined_cells)
      |> MapSet.to_list()
      |> Enum.sort()

    edits = Enum.map(macro_clear_cells, &{&1, 0})

    attachment_cells =
      for {slot, {aid, _}} <- state.attachments,
          MapSet.member?(removed_attachments, aid),
          cell <- Attachments.macros([slot]),
          do: cell

    source_cells =
      (macro_clear_cells ++ MapSet.to_list(subtree_refined_cells) ++ attachment_cells)
      |> Enum.uniq()

    %{
      edits: edits,
      removed_owners: removed_owners,
      removed_attachments: removed_attachments,
      liquid_changes: liquid_changes,
      source_cells: source_cells
    }
  end
end
