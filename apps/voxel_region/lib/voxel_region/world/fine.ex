defmodule VoxelRegion.World.Fine do
  @moduledoc """
  1/64 m 官方精细根（Decor 与 Solid）的空间准入、跨块/跨页覆盖、同类原子替换、冲突校验与只读投影。
  唯一在世记录仍在 `World.instances`，所有空间与阻挡集合均由在世记录派生。
  """
  require Logger
  alias MmoContracts.Voxel.Fine, as: Wire
  alias VoxelRegion.{Access, Attachments, Prefab, Spatial}
  alias VoxelRegion.World.{BodyAdmission, Canonical, Edits, Interactions, Observation, Pages, Prefabs, Production, Tools}
  @chunk Spatial.chunk_size() * Spatial.micro_resolution()
  @region Spatial.region_size() * Spatial.micro_resolution()

  @doc "世界级互斥保障冷页和后续换泊不覆盖已确认的实例。"
  def seam(state), do: if(enabled?(state), do: {:error, :fine_unsupported}, else: :ok)

  @doc "从本轮正式目录判定是否为 Fine 世界。"
  def enabled?(state), do: state.fine_source != nil

  @doc "是否为 Solid 阻挡精细件。"
  def solid?(item), do: Wire.solid?(item)

  @doc "该精细件涉及的全部宏格坐标（去重）。"
  def macros(row), do: Prefabs.footprint_macros(Wire.cells(row))

  @doc "该精细件涉及的全部 L0 区域（含锚点 home 及足迹覆盖区，去重）。"
  def regions(row) do
    home = Pages.instance_home(row)
    foot = Enum.map(macros(row), &Canonical.region_of/1)
    Enum.uniq([home | foot])
  end

  @doc "该精细件实际落在本区 core 内的全部微格。"
  def core_regions(row) do
    row |> Wire.cells() |> Enum.map(fn {p, _} -> Wire.bucket(p, @region) end) |> Enum.uniq()
  end

  @doc "返回与给定 L0 区域集合相交（任一足迹微格落入该区 core）的全部 Fine 实例身份。"
  def ids(%{pages: pages} = state, regions) do
    region_set = MapSet.new(regions)

    candidates =
      regions
      |> Enum.flat_map(fn r ->
        home_ids = Map.get(pages.home_instances, r, MapSet.new()) |> MapSet.to_list()
        ref_ids = Map.get(Map.get(pages, :fine_refs, %{}), r, MapSet.new()) |> MapSet.to_list()
        home_ids ++ ref_ids
      end)
      |> Enum.into(Map.get(state, :owners_touched, MapSet.new()) |> MapSet.to_list() |> MapSet.new())

    for id <- candidates,
        %{fine: _} = row <- [state.instances[id]],
        Enum.any?(core_regions(row), &MapSet.member?(region_set, &1)),
        do: id
  end

  def ids(state, regions) do
    region_set = MapSet.new(regions)

    for {id, %{fine: _} = row} <- state.instances,
        Enum.any?(core_regions(row), &MapSet.member?(region_set, &1)),
        do: id
  end

  @doc "检查某宏格是否被任一在世 Solid Fine 保留占位（用于反向写拦截与液体排空）。"
  def solid_reserved?(state, cell) do
    region = Canonical.region_of(cell)
    solid_slots_at(state, cell, [region]) != %{}
  end

  @doc "返回给定宏格上所有在世 Solid Fine 的微格碰撞槽 `%{slot => {mat, id}}`（不写入普通 `state.refined`）。"
  def solid_slots_at(state, cell), do: solid_slots_at(state, cell, [Canonical.region_of(cell)])

  defp solid_slots_at(state, cell, regions) do
    Enum.reduce(ids(state, regions), %{}, fn id, acc ->
      row = Map.fetch!(state.instances, id)

      if solid?(row) do
        Enum.reduce(Wire.cells(row), acc, fn {micro, mat}, inner ->
          case Prefab.macro_slot(micro) do
            {^cell, slot} -> Map.put(inner, slot, {mat, id})
            _ -> inner
          end
        end)
      else
        acc
      end
    end)
  end

  @doc "规范姿态与实际非空覆盖（Phase 2 放开跨 chunk 与跨页，仍校验全部坐标合法）。"
  def footprint(fine, anchor, o) when o in 0..23 do
    cells = Wire.cells(%{fine: fine, anchor: anchor, orientation: o})
    ms = Prefabs.footprint_macros(cells)

    if Enum.all?([elem(Prefab.macro_slot(anchor), 0) | ms], &Edits.valid_edit_coord?/1) do
      {:ok, cells, ms}
    else
      {:error, :invalid_coordinate}
    end
  end

  def footprint(_, _, _), do: {:error, :invalid_orientation}

  @doc "按精格体积逐正式材质精确结算（单材质兼容返回 `{:ok, m, q}`，多材质返回 `{:ok, %{m => q}}`）。"
  def quantities(%{counts: counts}, u) when is_integer(u) and u > 0 do
    Enum.reduce_while(counts, {:ok, %{}}, fn {m, n}, {:ok, acc} ->
      if is_integer(n) and n > 0 and rem(n * u, 512) == 0 do
        {:cont, {:ok, Map.put(acc, m, div(n * u, 512))}}
      else
        {:halt, {:error, :fine_unsupported}}
      end
    end)
  end

  def quantities(_, _), do: {:error, :fine_unsupported}

  @doc "单材质兼容快捷入口。"
  def quantity(fine, u) do
    with {:ok, map} <- quantities(fine, u),
         [{m, q}] <- Map.to_list(map) do
      {:ok, m, q}
    else
      {:error, _} = e -> e
      _ -> {:error, :fine_unsupported}
    end
  end

  @doc "正式玩家和显式作者入口共享放置准入。"
  def place(state, %{id: id, summary: %{fine: fine}}, anchor, o, source) do
    row = %{
      definition_id: id,
      anchor: anchor,
      orientation: o,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: if(source == :author, do: nil, else: source.cid),
      fine: fine,
      units_per_micro: state.material_units_per_micro
    }

    actor = if source == :author, do: nil, else: source

    with true <- enabled?(state) and Prefab.Fine.official?(id) || {:error, :fine_unsupported},
         {:ok, cells, ms} <- footprint(fine, anchor, o),
         {:ok, state} <- admit(state, [row], MapSet.new(), actor),
         {:ok, bill} <- quantities(fine, row.units_per_micro) do
      key = {state.seq + 1, 0}
      next = %{state | instances: Map.put(state.instances, key, row)}
      deltas = Map.new(bill, fn {m, q} -> {m, -q} end)
      solid_cells = if solid?(row), do: ms, else: []
      commit(state, next, [{key, row}], key, cells, source, deltas, solid_cells)
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  @doc "按旧身份直接删除，日志将差集记为墓碑，存活裁剪在其后。"
  def remove(state, key, row, actor) do
    with true <- row.placed_by == actor.cid || {:error, :forbidden},
         {:ok, bill} <- quantities(row.fine, row.units_per_micro) do
      next = %{state | instances: Map.delete(state.instances, key)}
      cells = Wire.cells(row)
      solid_cells = if solid?(row), do: macros(row), else: []
      commit(state, next, [{key, row}], key, cells, actor, bill, solid_cells)
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  @doc "Phase 2 同类原子替换（`0x7C`）：继承原姿态，单笔按净额扣还并同步更新碰撞与后像。"
  def replace(state, old_key, old_row, %{id: id, summary: %{fine: fine}}, actor) do
    new_row = %{
      definition_id: id,
      anchor: old_row.anchor,
      orientation: old_row.orientation,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: actor.cid,
      fine: fine,
      units_per_micro: state.material_units_per_micro
    }

    with true <- enabled?(state) and Prefab.Fine.official?(id) || {:error, :fine_unsupported},
         true <- Wire.flags(old_row) == Wire.flags(new_row) || {:error, :fine_unsupported},
         true <- old_row.placed_by == actor.cid || {:error, :forbidden},
         {:ok, new_cells, new_macros} <- footprint(fine, new_row.anchor, new_row.orientation),
         {:ok, old_bill} <- quantities(old_row.fine, old_row.units_per_micro),
         {:ok, new_bill} <- quantities(fine, new_row.units_per_micro),
         {:ok, state} <- admit(state, [new_row], MapSet.new([old_key]), actor) do
      new_key = {state.seq + 1, 0}

      next = %{
        state
        | instances: state.instances |> Map.delete(old_key) |> Map.put(new_key, new_row)
      }

      deltas =
        Enum.reduce(new_bill, old_bill, fn {m, q}, acc ->
          Map.update(acc, m, -q, &(&1 - q))
        end)

      old_macros = macros(old_row)
      solid_cells = if solid?(new_row), do: Enum.uniq(old_macros ++ new_macros), else: []
      commit(state, next, [{old_key, old_row}, {new_key, new_row}], new_key, new_cells, actor, deltas, solid_cells)
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  defp commit(before, next, changes, feedback_key, cells, source, deltas, solid_cells) do
    with {:ok, next, principal, settlement} <- settle(before, next, feedback_key, cells, source, deltas) do
      {next, keys} = view(next, changes)
      extra = settlement |> Map.put(:fine_keys, keys) |> Map.put(:fine_solid_cells, solid_cells)
      # 已知未落盘的存储错误对外收口为 :fine_commit_failed，同时在日志保留原始底因（决策稿 §3.2）。
      case Prefabs.prefab_reply(before, next, principal, [], extra) do
        {:reply, {:error, reason}, state}
        when reason not in [:protected_region, :protected_region_frozen] ->
          Logger.error("fine_commit_failed instance=#{inspect(feedback_key)} reason=#{inspect(reason)}")
          {:reply, {:error, :fine_commit_failed}, state}

        reply ->
          reply
      end
    else
      {:error, _} = e -> {:reply, e, before}
    end
  end

  defp settle(_, next, _, _, :author, _), do: {:ok, next, :operator, %{}}

  defp settle(before, next, key, cells, actor, deltas) do
    mats = Map.keys(deltas)
    primary_mat = cells |> hd() |> elem(1)

    with true <- Enum.all?(mats, &(&1 in before.production_materials)) || {:error, :unknown_resource},
         {:ok, micro} <- visible(before, actor.eye, cells),
         true <-
           Enum.all?(deltas, fn {m, d} ->
             Production.balance_state(before, actor.cid, m).balance + d >= 0
           end) || {:error, :insufficient_material} do
      {next, paid_balances} =
        Enum.reduce(deltas, {next, %{}}, fn
          {_m, 0}, acc ->
            acc

          {m, d}, {s, balances} ->
            {s, %{material_balances: b}} = Production.settle_material(s, actor.cid, m, d)
            {s, Map.merge(balances, b)}
        end)

      paid = if map_size(paid_balances) == 0, do: %{}, else: %{material_balances: paid_balances}
      target = %{micro: micro, material: primary_mat, owner: key, granularity: 1}
      kind = actor.operation_kind
      source_state = if kind == 1, do: before, else: next

      feedback = %{
        operation: Observation.operation(actor, actor.operation_request, kind, target),
        interaction: Interactions.capture(before, actor, kind, target, source_state)
      }

      {:ok, next, Access.character_principal(actor), Map.merge(paid, feedback)}
    end
  end

  defp visible(state, eye, cells) do
    range = state.properties.tools[1]["range_macro"]
    n = Spatial.micro_resolution()

    candidates =
      for {micro, _} <- cells,
          offset = for(i <- 0..2, do: (elem(micro, i) + 0.5) / n - elem(eye, i)),
          d = :math.sqrt(Enum.sum(Enum.map(offset, &(&1 * &1)))),
          d <= range,
          do: {d, micro, offset}

    Enum.find_value(Enum.sort(candidates), {:error, :out_of_reach}, fn {d, micro, offset} ->
      dir = if d == 0, do: {1.0, 0.0, 0.0}, else: List.to_tuple(Enum.map(offset, &(&1 / d)))
      {blocked, _} = Tools.body_occluded?(state, eye, dir, d)
      if not blocked, do: {:ok, micro}
    end)
  end

  @doc "从本次变更推导授权写集与全部相交区域的视图后像，普通物质与阻挡集独立。"
  def view(state, changes) do
    Enum.reduce(changes, {state, []}, fn {id, row}, {s, keys} ->
      s = Enum.reduce(macros(row), Pages.touch(s, id), &Pages.wrote(&2, &1))
      row_keys = Enum.map(core_regions(row), &{0, &1})
      {s, row_keys ++ keys}
    end)
  end

  @doc "先扣旧后加新。按每个实际覆盖的完整三维 chunk 与 region 独立验配额、同类冲突、Solid 宏格排他与胶囊准入。"
  def admit(state, incoming, removed, actor \\ nil) do
    touched_regions = incoming |> Enum.flat_map(&core_regions/1) |> Enum.uniq()
    existing = for id <- ids(state, touched_regions), not MapSet.member?(removed, id), do: state.instances[id]
    rows = incoming ++ existing

    with :ok <- check_quotas(rows),
         :ok <- check_fine_overlap(rows),
         {:ok, state} <- check_solid_world_conflicts(state, incoming, removed),
         :ok <- check_solid_bodies(incoming, actor) do
      {:ok, state}
    end
  end

  # 决策稿 §5.2：每件对每个实际触及的完整三维 chunk / region 独立计量，不按 home 摊薄。
  defp check_quotas(rows) do
    if unit_cost_ok?(rows, @chunk, 256, 4096, 65536) and
         unit_cost_ok?(rows, @region, 1024, 32768, 262144) do
      :ok
    else
      {:error, :density_exceeded}
    end
  end

  defp unit_cost_ok?(rows, size, max_count, max_slots, max_quads) do
    by_unit =
      Enum.reduce(rows, %{}, fn row, acc ->
        cells = Wire.cells(row)
        quads = elem(row.fine.quads, 0)

        cells
        |> Enum.group_by(fn {p, _} -> Wire.bucket(p, size) end)
        |> Enum.reduce(acc, fn {bucket, bucket_cells}, inner ->
          Map.update(
            inner,
            bucket,
            {1, length(bucket_cells), quads},
            fn {c, s, q} -> {c + 1, s + length(bucket_cells), q + quads} end
          )
        end)
      end)

    Enum.all?(by_unit, fn {_, {c, s, q}} -> c <= max_count and s <= max_slots and q <= max_quads end)
  end

  # 决策稿 §3.2：Decor 与 Solid 允许同域；两 Decor 微格相交拒；两 Solid 宏格相交拒。
  defp check_fine_overlap(rows) do
    decor_points = for r <- rows, not solid?(r), {p, _} <- Wire.cells(r), do: p
    solid_macros = for r <- rows, solid?(r), m <- macros(r), do: m

    cond do
      length(decor_points) != MapSet.size(MapSet.new(decor_points)) -> {:error, :occupied}
      length(solid_macros) != MapSet.size(MapSet.new(solid_macros)) -> {:error, :occupied}
      true -> :ok
    end
  end

  # 决策稿 §3.2：新 Solid 触及的任一宏格均不得含普通实体、普通微格、有限液体或附件（含附件邻接格）。
  defp check_solid_world_conflicts(state, incoming, _removed) do
    solid_macros = incoming |> Enum.filter(&solid?/1) |> Enum.flat_map(&macros/1) |> Enum.uniq()

    if solid_macros == [] do
      {:ok, state}
    else
      macro_set = MapSet.new(solid_macros)
      regions = solid_macros |> Enum.map(&Canonical.region_of/1) |> Enum.uniq()
      near_regions = for {rx, ry, rz} <- regions, dx <- -1..1, dy <- -1..1, dz <- -1..1, uniq: true, do: {rx + dx, ry + dy, rz + dz}

      attachment_conflict? =
        Enum.any?(near_regions, fn r ->
          Map.get(state.attachment_regions, r, %{})
          |> Map.keys()
          |> Enum.any?(fn slot ->
            Enum.any?(Attachments.macros([slot]), &MapSet.member?(macro_set, &1))
          end)
        end)

      if attachment_conflict? do
        {:error, :occupied}
      else
        Enum.reduce_while(solid_macros, {:ok, state}, fn cell, {:ok, s} ->
          cond do
            Map.has_key?(s.refined, cell) or Map.has_key?(s.liquid_units, cell) or
                Map.has_key?(s.macro_owners, cell) ->
              {:halt, {:error, :occupied}}

            true ->
              case Canonical.cell_value(s, 0, cell) do
                {:ok, {0, _}, s} -> {:cont, {:ok, s}}
                {:ok, {_, _}, _} -> {:halt, {:error, :occupied}}
                {:error, reason, _} -> {:halt, {:error, reason}}
              end
          end
        end)
      end
    end
  end

  defp check_solid_bodies(_incoming, nil), do: :ok

  defp check_solid_bodies(incoming, actor) do
    nodes =
      for r <- incoming, solid?(r) do
        {nil, r, Wire.cells(r)}
      end

    if nodes == [], do: :ok, else: BodyAdmission.check_prefab(actor, %{}, nodes)
  end
end
