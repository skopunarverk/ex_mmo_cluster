defmodule VoxelRegion.World.Fine do
  @moduledoc """
  1/64 m 官方精细根（Decor 与 Solid）的空间准入、跨块/跨页覆盖、同类原子替换、冲突校验与只读投影。
  唯一在世记录仍在 `World.instances`，所有空间与阻挡集合均由在世记录派生。
  """
  require Logger
  alias MmoContracts.Voxel.Fine, as: Wire
  alias VoxelRegion.{Access, Attachments, Prefab, Spatial}

  alias VoxelRegion.World.{
    BodyAdmission,
    Canonical,
    Edits,
    Interactions,
    Observation,
    Pages,
    Prefabs,
    Production,
    Tools
  }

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

  @doc "派生内存索引空结构：由 `World.instances` 中的 Fine 记录派生，不持久化，不是第二真值。"
  def empty_index do
    %{
      by_id: %{},
      region_ids: %{},
      chunk_usage: %{},
      region_usage: %{},
      decor_micros: %{},
      solid_by_cell: %{},
      solid_micros: %{},
      solid_brick_meta: %{}
    }
  end

  @doc "将单条 Fine 记录同步进派生索引（同记录幂等短路；非 Fine 记录忽略）。"
  def index_put(idx, id, %{in_transit: true}), do: index_delete(idx, id)

  def index_put(idx, id, %{fine: _} = row) do
    case Map.get(idx.by_id, id) do
      %{row: ^row} ->
        idx

      _ ->
        idx = index_delete(idx, id)
        cells = Wire.cells(row)
        quads = elem(row.fine.quads, 0)
        chunk_counts = Enum.frequencies_by(cells, fn {p, _} -> Wire.bucket(p, @chunk) end)
        region_counts = Enum.frequencies_by(cells, fn {p, _} -> Wire.bucket(p, @region) end)
        core_regions = Map.keys(region_counts)
        solid = solid?(row)

        {decor_points, solid_macros, solid_points, decor_micros, solid_by_cell, solid_micros,
         solid_brick_meta} =
          if solid do
            brick_entries = live_brick_entries(row)

            {macro_slots, brick_meta, micros} =
              Enum.reduce(brick_entries, {%{}, idx.solid_brick_meta, []}, fn {micro, mat,
                                                                              brick_idx,
                                                                              mass_frac},
                                                                             {ms_acc, bm_acc,
                                                                              m_acc} ->
                {cell, slot} = Prefab.macro_slot(micro)

                ms_acc =
                  Map.update(ms_acc, cell, %{slot => {mat, id}}, &Map.put(&1, slot, {mat, id}))

                bm_acc = Map.put(bm_acc, micro, {mat, id, brick_idx, mass_frac})
                {ms_acc, bm_acc, [micro | m_acc]}
              end)

            macros = Map.keys(macro_slots)
            sbc = Map.merge(idx.solid_by_cell, macro_slots, fn _c, a, b -> Map.merge(a, b) end)
            sm = Enum.reduce(micros, idx.solid_micros, &Map.put(&2, &1, id))
            {[], macros, micros, idx.decor_micros, sbc, sm, brick_meta}
          else
            points = Enum.map(cells, &elem(&1, 0))
            dm = Enum.reduce(points, idx.decor_micros, &Map.put(&2, &1, id))
            {points, [], [], dm, idx.solid_by_cell, idx.solid_micros, idx.solid_brick_meta}
          end

        entry = %{
          row: row,
          core_regions: core_regions,
          chunk_counts: chunk_counts,
          region_counts: region_counts,
          quads: quads,
          solid?: solid,
          decor_points: decor_points,
          solid_macros: solid_macros,
          solid_micros: solid_points
        }

        %{
          by_id: Map.put(idx.by_id, id, entry),
          region_ids:
            Enum.reduce(core_regions, idx.region_ids, fn r, acc ->
              Map.update(acc, r, MapSet.new([id]), &MapSet.put(&1, id))
            end),
          chunk_usage: add_usage(idx.chunk_usage, chunk_counts, quads, 1),
          region_usage: add_usage(idx.region_usage, region_counts, quads, 1),
          decor_micros: decor_micros,
          solid_by_cell: solid_by_cell,
          solid_micros: solid_micros,
          solid_brick_meta: solid_brick_meta
        }
    end
  end

  def index_put(idx, _id, _row), do: idx

  @doc "从派生索引移除单条 Fine 记录（不存在时幂等无操作）。"
  def index_delete(idx, id) do
    case Map.pop(idx.by_id, id) do
      {nil, _} ->
        idx

      {entry, by_id} ->
        region_ids =
          Enum.reduce(entry.core_regions, idx.region_ids, fn r, acc ->
            case Map.get(acc, r) do
              nil ->
                acc

              set ->
                next = MapSet.delete(set, id)
                if MapSet.size(next) == 0, do: Map.delete(acc, r), else: Map.put(acc, r, next)
            end
          end)

        decor_micros =
          Enum.reduce(entry.decor_points, idx.decor_micros, fn p, acc ->
            if Map.get(acc, p) == id, do: Map.delete(acc, p), else: acc
          end)

        solid_by_cell =
          Enum.reduce(entry.solid_macros, idx.solid_by_cell, fn c, sbc ->
            case Map.get(sbc, c) do
              nil ->
                sbc

              slots ->
                next = Map.reject(slots, fn {_slot, {_mat, owner}} -> owner == id end)
                if map_size(next) == 0, do: Map.delete(sbc, c), else: Map.put(sbc, c, next)
            end
          end)

        solid_micros =
          Enum.reduce(entry.solid_micros, idx.solid_micros, fn p, acc ->
            if Map.get(acc, p) == id, do: Map.delete(acc, p), else: acc
          end)

        solid_brick_meta =
          Enum.reduce(entry.solid_micros, idx.solid_brick_meta, fn p, acc ->
            case Map.get(acc, p) do
              {_, ^id, _, _} -> Map.delete(acc, p)
              _ -> acc
            end
          end)

        %{
          by_id: by_id,
          region_ids: region_ids,
          chunk_usage: add_usage(idx.chunk_usage, entry.chunk_counts, entry.quads, -1),
          region_usage: add_usage(idx.region_usage, entry.region_counts, entry.quads, -1),
          decor_micros: decor_micros,
          solid_by_cell: solid_by_cell,
          solid_micros: solid_micros,
          solid_brick_meta: solid_brick_meta
        }
    end
  end

  defp add_usage(usage, counts, quads, sign) do
    Enum.reduce(counts, usage, fn {unit, slots}, acc ->
      {c, s, q} = Map.get(acc, unit, {0, 0, 0})
      nc = c + sign
      ns = s + sign * slots
      nq = q + sign * quads
      if nc <= 0, do: Map.delete(acc, unit), else: Map.put(acc, unit, {nc, ns, nq})
    end)
  end

  @doc "读取派生 Fine 索引（World 状态 O(1) 直取，缺 pages 的单测夹具按需派生）。"
  def index(%{pages: %{fine: idx}}), do: idx

  def index(state) do
    Enum.reduce(state.instances, empty_index(), fn {id, row}, acc -> index_put(acc, id, row) end)
  end

  @doc "将 Fine 实例写入 `World.instances` 并同步派生索引。"
  def put_instance(state, id, row), do: put_indexed(state, id, row)

  @doc "从 `World.instances` 移除 Fine 实例并同步派生索引。"
  def delete_instance(state, id), do: delete_indexed(state, id)

  @doc "复合树内 Fine64 子叶的目录授权、坐标边界、材质属性与精确整除校验。"
  def validate_tree_fine_rows(state, rows) do
    if not enabled?(state) do
      {:error, :fine_unsupported}
    else
      Enum.reduce_while(rows, :ok, fn row, :ok ->
        is_solid = solid?(row)

        with true <- Prefab.Fine.official?(row.definition_id) || {:error, :fine_unsupported},
             true <-
               (not is_solid or rem(row.units_per_micro, 512) == 0) || {:error, :fine_unsupported},
             :ok <-
               if(is_solid,
                 do:
                   Prefab.Fine.validate_solid_properties(
                     Map.keys(row.fine.counts),
                     state.properties
                   ),
                 else: :ok
               ),
             {:ok, _, _} <- footprint(row.fine, row.anchor, row.orientation),
             {:ok, _} <- quantities(row.fine, row.units_per_micro) do
          {:cont, :ok}
        else
          {:error, _} = e -> {:halt, e}
        end
      end)
    end
  end

  defp put_indexed(state, id, row) do
    instances = Map.put(state.instances, id, row)

    case state do
      %{pages: %{fine: idx} = pages} ->
        %{state | instances: instances, pages: %{pages | fine: index_put(idx, id, row)}}

      _ ->
        %{state | instances: instances}
    end
  end

  defp delete_indexed(state, id) do
    state = VoxelRegion.World.MovableParts.drop(state, [id])
    instances = Map.delete(state.instances, id)

    case state do
      %{pages: %{fine: idx} = pages} ->
        %{state | instances: instances, pages: %{pages | fine: index_delete(idx, id)}}

      _ ->
        %{state | instances: instances}
    end
  end

  @doc "返回与给定 L0 区域集合相交（任一足迹微格落入该区 core）的全部 Fine 实例身份（O(1) 查表）。"
  def ids(state, [region]) do
    state
    |> index()
    |> Map.fetch!(:region_ids)
    |> Map.get(region, MapSet.new())
    |> MapSet.to_list()
  end

  def ids(state, regions) do
    reg_ids = index(state).region_ids

    regions
    |> Enum.reduce(MapSet.new(), fn r, acc ->
      case Map.get(reg_ids, r) do
        nil -> acc
        set -> MapSet.union(acc, set)
      end
    end)
    |> MapSet.to_list()
  end

  @doc "检查某宏格是否被任一在世 Solid Fine 保留占位（O(1) 查表，用于反向写拦截与液体排空）。"
  def solid_reserved?(state, cell) do
    Map.has_key?(index(state).solid_by_cell, cell)
  end

  @doc "O(1) 返回全量 Solid 宏格碰撞槽索引（供 `collision_reader` 零分配按格查询）。"
  def solid_slots_map(state, _region), do: index(state).solid_by_cell

  @doc "一次性返回单个 region 内全部在世 Solid Fine 的宏格碰撞槽 `%{macro_cell => %{slot => {mat, id}}}`。"
  def solid_slots_in_region(state, region) do
    idx = index(state)

    Enum.reduce(Map.get(idx.region_ids, region, MapSet.new()), %{}, fn id, acc ->
      case Map.get(idx.by_id, id) do
        %{solid?: true, solid_macros: macros} ->
          Enum.reduce(macros, acc, fn c, inner ->
            case Map.fetch(idx.solid_by_cell, c) do
              {:ok, slots} -> Map.put(inner, c, slots)
              :error -> inner
            end
          end)

        _ ->
          acc
      end
    end)
  end

  @doc "返回给定宏格上所有在世 Solid Fine 的微格碰撞槽 `%{slot => {mat, id}}`（O(1) 查表）。"
  def solid_slots_at(state, cell) do
    Map.get(index(state).solid_by_cell, cell, %{})
  end

  @doc "O(1) 查询微格坐标上的在世 Solid Fine 活砖：`{:ok, mat_id, owner_id, brick_idx, mass_fraction}` 或 `:error`。"
  def solid_at(state, micro) do
    case Map.fetch(index(state).solid_brick_meta, micro) do
      {:ok, {mat, id, brick_idx, mass_frac}} -> {:ok, mat, id, brick_idx, mass_frac}
      :error -> :error
    end
  end

  @doc "按 `def_mask` 秩展开单件 Fine64 Solid 的全部存活砖 `{world_micro, rep_mat, brick_bit_idx, mass_fraction}`。"
  def live_brick_entries(%{anchor: a, orientation: o, fine: f} = row) do
    <<live_bits::little-512>> = Wire.live_mask(row)
    volumes = Map.get(f, :brick_volumes)
    def_bricks = Wire.bricks(f.mask)

    pairs =
      def_bricks
      |> Enum.zip(f.representatives)
      |> Enum.with_index()
      |> Enum.reduce([], fn {{{bx, by, bz} = p, mat}, rank}, acc ->
        bit_idx = bx + 8 * (by + 8 * bz)

        if Bitwise.band(live_bits, Bitwise.bsl(1, bit_idx)) != 0 do
          n_b = if is_list(volumes), do: Enum.at(volumes, rank, 512), else: 512
          [{p, {mat, bit_idx, n_b / 512.0}} | acc]
        else
          acc
        end
      end)
      |> Enum.reverse()

    MmoContracts.Voxel.Refined.footprint(pairs, a, o)
    |> Enum.map(fn {world_micro, {mat, bit_idx, mass_frac}} ->
      {world_micro, mat, bit_idx, mass_frac}
    end)
  end

  @doc "按砖位下标 `brick_bit_idx` 返回该砖的精确分材质精格计数 `%{mat_id => count}`。"
  def brick_counts(%{fine: f}, brick_bit_idx) do
    def_bricks = Wire.bricks(f.mask)

    rank =
      Enum.find_index(def_bricks, fn {bx, by, bz} ->
        bx + 8 * (by + 8 * bz) == brick_bit_idx
      end)

    case {rank, Map.get(f, :brick_counts)} do
      {r, list} when is_integer(r) and is_list(list) ->
        Enum.at(list, r, %{})

      {r, _} when is_integer(r) ->
        %{Enum.at(f.representatives, r) => 512}

      _ ->
        %{}
    end
  end

  @doc "返回单颗砖的精确整数材料单位（按 `u_per_micro` 与代表材质行上的燃烧剩余燃料统一折算全部可燃材质）。"
  def brick_units(state, row, owner_id, micro, brick_bit_idx) do
    u = Map.get(row, :units_per_micro, state.material_units_per_micro)

    if rem(u, 512) != 0 do
      {:error, :fine_unsupported}
    else
      per_fine = div(u, 512)
      f = row.fine
      def_bricks = Wire.bricks(f.mask)

      rank =
        Enum.find_index(def_bricks, fn {bx, by, bz} ->
          bx + 8 * (by + 8 * bz) == brick_bit_idx
        end)

      counts =
        case {rank, Map.get(f, :brick_counts)} do
          {r, list} when is_integer(r) and is_list(list) -> Enum.at(list, r, %{})
          {r, _} when is_integer(r) -> %{Enum.at(f.representatives, r) => 512}
          _ -> %{}
        end

      total_fine = Enum.sum(Map.values(counts))
      mass_frac = total_fine / 512.0
      {birth, _} = owner_id
      rep_mat = if is_integer(rank), do: Enum.at(f.representatives, rank, 0), else: 0

      dmg_target = %{
        micro: micro,
        granularity: 1,
        incarnation: birth,
        owner: owner_id,
        material: rep_mat,
        fine_brick: brick_bit_idx,
        mass_fraction: mass_frac
      }

      dmg_row = Map.get(state.damage, VoxelRegion.Damage.key(dmg_target))
      rep_spec = state.properties && Map.get(state.properties.materials, rep_mat)

      fuel_ratio =
        if dmg_row != nil and Map.has_key?(dmg_row, :remaining_fuel_j) and rep_spec != nil do
          vol = Canonical.combustion_volume(state, dmg_target)
          cap = VoxelRegion.Combustion.capacity_j(rep_spec, vol)
          if cap > 0, do: max(0.0, min(1.0, dmg_row.remaining_fuel_j / cap)), else: 0.0
        else
          nil
        end

      units =
        Map.new(counts, fn {m, n} ->
          raw_units = n * per_fine
          m_spec = state.properties && Map.get(state.properties.materials, m)

          recovered =
            if fuel_ratio != nil and m_spec != nil and VoxelRegion.Combustion.combustible?(m_spec) do
              floor(raw_units * fuel_ratio)
            else
              raw_units
            end

          {m, recovered}
        end)

      {:ok, units}
    end
  end

  @doc "按 `live_mask` 计算 Fine64 实例当前在世精格的原始精确整数材料量（不含燃料折算，供 Parcel 净差记账）。"
  def raw_live_quantities(state, row) do
    u = Map.get(row, :units_per_micro, state.material_units_per_micro)

    if rem(u, 512) != 0 do
      %{}
    else
      per_fine = div(u, 512)

      if solid?(row) do
        Enum.reduce(live_brick_entries(row), %{}, fn {_micro, _mat, brick_idx, _mass}, acc ->
          Enum.reduce(brick_counts(row, brick_idx), acc, fn {m, n}, inner ->
            Map.update(inner, m, n * per_fine, &(&1 + n * per_fine))
          end)
        end)
      else
        case quantities(row.fine, u) do
          {:ok, map} -> map
          _ -> %{}
        end
      end
    end
  end

  @doc "按 `live_mask` 计算在世 Fine64 实例当前剩余可回收的精确整数材料账（含燃烧剩余燃料折算）。"
  def live_quantities(state, key, row) do
    if solid?(row) and Wire.damaged?(row) do
      live_brick_entries(row)
      |> Enum.reduce_while({:ok, %{}}, fn {micro, _mat, brick_idx, _mass}, {:ok, acc} ->
        case brick_units(state, row, key, micro, brick_idx) do
          {:ok, map} ->
            merged = Enum.reduce(map, acc, fn {m, q}, a -> Map.update(a, m, q, &(&1 + q)) end)
            {:cont, {:ok, merged}}

          error ->
            {:halt, error}
        end
      end)
    else
      # 完好件（但可能有部分燃烧但未烧尽的砖）同样过燃烧折算
      if solid?(row) and state.thermal != nil do
        live_brick_entries(row)
        |> Enum.reduce_while({:ok, %{}}, fn {micro, _mat, brick_idx, _mass}, {:ok, acc} ->
          case brick_units(state, row, key, micro, brick_idx) do
            {:ok, map} ->
              merged = Enum.reduce(map, acc, fn {m, q}, a -> Map.update(a, m, q, &(&1 + q)) end)
              {:cont, {:ok, merged}}

            error ->
              {:halt, error}
          end
        end)
      else
        quantities(row.fine, row.units_per_micro)
      end
    end
  end

  @doc """
  批量移除一批 Fine64 Solid 活砖（`[%{owner: id, fine_brick: bit_idx, micro: micro}, ...]`）：
  - 更新 `fine_damaged_mask`；当 `live_mask == 0` 时墓碑删除整条实例记录；
  - 返回 `{next_state, affected_fine_keys, affected_solid_macros}`（含 `before ∪ after` 跨页收缩区域）。
  """
  def apply_brick_removals(state, []), do: {state, [], []}

  def apply_brick_removals(state, removals) do
    grouped = Enum.group_by(removals, & &1.owner)

    Enum.reduce(grouped, {state, [], []}, fn {id, list}, {s, keys_acc, macros_acc} ->
      case Map.fetch(s.instances, id) do
        {:ok, %{fine: f} = old_row} ->
          old_regions = core_regions(old_row)
          removed_macros = Prefabs.footprint_macros(Enum.map(list, &{&1.micro, 0}))
          <<def_bits::little-512>> = f.mask

          <<cur_dm::little-512>> =
            case Map.get(old_row, :fine_damaged_mask) do
              <<dm::binary-size(64)>> -> dm
              _ -> <<0::512>>
            end

          add_bits =
            Enum.reduce(list, 0, fn %{fine_brick: bit_idx}, bits ->
              Bitwise.bor(bits, Bitwise.bsl(1, bit_idx))
            end)

          next_dm = Bitwise.band(Bitwise.bor(cur_dm, add_bits), def_bits)
          next_live = Bitwise.band(def_bits, Bitwise.bnot(next_dm))

          {next_s, new_regions} =
            if next_live == 0 do
              s1 = delete_indexed(s, id)
              parent_id = Map.get(old_row, :parent_id, {0, 0})
              s2 = if parent_id != {0, 0}, do: Pages.touch(s1, parent_id), else: s1
              {s2, []}
            else
              updated = Map.put(old_row, :fine_damaged_mask, <<next_dm::little-512>>)
              {put_indexed(s, id, updated), core_regions(updated)}
            end

          next_s =
            Enum.reduce(removed_macros, Pages.touch(next_s, id), &Pages.wrote(&2, &1))

          reg_keys = Enum.uniq(old_regions ++ new_regions) |> Enum.map(&{0, &1})
          {next_s, reg_keys ++ keys_acc, removed_macros ++ macros_acc}

        _ ->
          {s, keys_acc, macros_acc}
      end
    end)
    |> then(fn {s, k, m} -> {s, Enum.uniq(k), Enum.uniq(m)} end)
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
    is_solid = Wire.flags(fine) == 0

    row = %{
      definition_id: id,
      anchor: anchor,
      orientation: o,
      parent_id: {0, 0},
      component_slot: 0,
      placed_by: if(source == :author, do: nil, else: source.cid),
      local_damage: is_solid,
      fine: fine,
      units_per_micro: state.material_units_per_micro
    }

    actor = if source == :author, do: nil, else: source

    with true <- (enabled?(state) and Prefab.Fine.official?(id)) || {:error, :fine_unsupported},
         true <-
           (not is_solid or rem(row.units_per_micro, 512) == 0) || {:error, :fine_unsupported},
         :ok <-
           if(is_solid,
             do: Prefab.Fine.validate_solid_properties(Map.keys(fine.counts), state.properties),
             else: :ok
           ),
         {:ok, cells, ms} <- footprint(fine, anchor, o),
         {:ok, state} <- admit(state, [row], MapSet.new(), actor),
         {:ok, bill} <- quantities(fine, row.units_per_micro) do
      key = {state.seq + 1, 0}
      next = put_indexed(state, key, row)
      deltas = Map.new(bill, fn {m, q} -> {m, -q} end)
      solid_cells = if solid?(row), do: ms, else: []
      commit(state, next, [{key, row}], key, cells, source, deltas, solid_cells)
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  @doc "按旧身份直接删除，日志将差集记为墓碑，存活裁剪在其后；受损件按 `live_mask` 剩余量及剩余燃料精确返料。"
  def remove(state, key, row, actor) do
    with true <- row.placed_by == actor.cid || {:error, :forbidden},
         {:ok, bill} <- live_quantities(state, key, row) do
      next = delete_indexed(state, key)
      cells = Wire.cells(row)
      solid_cells = if solid?(row), do: macros(row), else: []
      commit(state, next, [{key, row}], key, cells, actor, bill, solid_cells)
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  @doc "Phase 2/3 同类原子替换（`0x7C`）：继承原姿态，受损件显式拒 `:instance_damaged`。"
  def replace(state, old_key, old_row, %{id: id, summary: %{fine: fine}}, actor) do
    is_solid = Wire.flags(fine) == 0

    new_row = %{
      definition_id: id,
      anchor: old_row.anchor,
      orientation: old_row.orientation,
      parent_id: Map.get(old_row, :parent_id, {0, 0}),
      component_slot: Map.get(old_row, :component_slot, 0),
      placed_by: actor.cid,
      local_damage: is_solid,
      fine: fine,
      units_per_micro: state.material_units_per_micro
    }

    with true <- (enabled?(state) and Prefab.Fine.official?(id)) || {:error, :fine_unsupported},
         true <- not Wire.damaged?(old_row) || {:error, :instance_damaged},
         true <- Wire.flags(old_row) == Wire.flags(new_row) || {:error, :fine_unsupported},
         true <- old_row.placed_by == actor.cid || {:error, :forbidden},
         true <-
           (not is_solid or rem(new_row.units_per_micro, 512) == 0) || {:error, :fine_unsupported},
         :ok <-
           if(is_solid,
             do: Prefab.Fine.validate_solid_properties(Map.keys(fine.counts), state.properties),
             else: :ok
           ),
         {:ok, new_cells, new_macros} <- footprint(fine, new_row.anchor, new_row.orientation),
         {:ok, old_bill} <- live_quantities(state, old_key, old_row),
         {:ok, new_bill} <- quantities(fine, new_row.units_per_micro),
         {:ok, state} <- admit(state, [new_row], MapSet.new([old_key]), actor) do
      new_key = {state.seq + 1, 0}
      next = state |> delete_indexed(old_key) |> put_indexed(new_key, new_row)

      deltas =
        Enum.reduce(new_bill, old_bill, fn {m, q}, acc ->
          Map.update(acc, m, -q, &(&1 - q))
        end)

      old_macros = macros(old_row)
      solid_cells = if solid?(new_row), do: Enum.uniq(old_macros ++ new_macros), else: []

      commit(
        state,
        next,
        [{old_key, old_row}, {new_key, new_row}],
        new_key,
        new_cells,
        actor,
        deltas,
        solid_cells
      )
    else
      {:error, _} = e -> {:reply, e, state}
    end
  end

  defp commit(before, next, changes, feedback_key, cells, source, deltas, solid_cells) do
    sight_state =
      Enum.reduce(changes, before, fn {id, _row}, s ->
        if Map.has_key?(s.instances, id), do: delete_indexed(s, id), else: s
      end)

    with {:ok, next, principal, settlement} <-
           settle(before, next, sight_state, feedback_key, cells, source, deltas) do
      {next, keys} = view(next, changes)
      extra = settlement |> Map.put(:fine_keys, keys) |> Map.put(:fine_solid_cells, solid_cells)

      # 已知未落盘的存储错误对外收口为 :fine_commit_failed，同时在日志保留原始底因（决策稿 §3.2）。
      case Prefabs.prefab_reply(before, next, principal, [], extra) do
        {:reply, {:error, reason}, state}
        when reason not in [:protected_region, :protected_region_frozen] ->
          Logger.error(
            "fine_commit_failed instance=#{inspect(feedback_key)} reason=#{inspect(reason)}"
          )

          {:reply, {:error, :fine_commit_failed}, state}

        reply ->
          reply
      end
    else
      {:error, _} = e -> {:reply, e, before}
    end
  end

  defp settle(_, next, _, _, _, :author, _), do: {:ok, next, :operator, %{}}

  defp settle(before, next, sight_state, key, cells, actor, deltas) do
    mats = Map.keys(deltas)
    primary_mat = cells |> hd() |> elem(1)
    creative? = VoxelRegion.World.ProfileGate.creative_supply?(before)

    with true <-
           Enum.all?(mats, &(&1 in before.production_materials)) || {:error, :unknown_resource},
         {:ok, micro} <- visible(sight_state, actor.eye, cells),
         true <-
           (creative? or
              Enum.all?(deltas, fn {m, d} ->
                Production.balance_state(before, actor.cid, m).balance + d >= 0
              end)) || {:error, :insufficient_material} do
      {next, paid_balances} =
        if creative? do
          {next, %{}}
        else
          Enum.reduce(deltas, {next, %{}}, fn
            {_m, 0}, acc ->
              acc

            {m, d}, {s, balances} ->
              {s, %{material_balances: b}} = Production.settle_material(s, actor.cid, m, d)
              {s, Map.merge(balances, b)}
          end)
        end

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
      parent_id = Map.get(row, :parent_id, {0, 0})
      s = if parent_id != {0, 0}, do: Pages.touch(s, parent_id), else: s
      s = Enum.reduce(macros(row), Pages.touch(s, id), &Pages.wrote(&2, &1))
      row_keys = Enum.map(core_regions(row), &{0, &1})
      {s, row_keys ++ keys}
    end)
  end

  @doc "先扣旧后加新。基于派生 Fine 索引 O(1) 校验每个触及的完整三维 chunk 与 region 配额、1/8 m 砖级排他与胶囊准入。"
  def admit(state, incoming, removed, actor \\ nil) do
    idx = index(state)
    expanded = Enum.map(incoming, fn r -> {r, Wire.cells(r)} end)

    with :ok <- check_quotas_indexed(idx, expanded, removed),
         :ok <- check_fine_overlap_indexed(idx, expanded, removed),
         {:ok, state} <- check_solid_world_conflicts(state, expanded, removed),
         :ok <- check_solid_bodies(incoming, actor) do
      {:ok, state}
    end
  end

  # 决策稿 §5.2：每件对每个实际触及的完整三维 chunk / region 独立计量，不按 home 摊薄。
  # 被移除件只会减少占用，只需对 incoming 触及的 chunk / region 计算净差。
  defp check_quotas_indexed(idx, expanded, removed) do
    removed_entries =
      for id <- removed, {:ok, entry} <- [Map.fetch(idx.by_id, id)], do: entry

    if unit_quota_ok?(
         idx.chunk_usage,
         :chunk_counts,
         expanded,
         removed_entries,
         @chunk,
         256,
         4096,
         65536
       ) and
         unit_quota_ok?(
           idx.region_usage,
           :region_counts,
           expanded,
           removed_entries,
           @region,
           1024,
           32768,
           262_144
         ) do
      :ok
    else
      {:error, :density_exceeded}
    end
  end

  defp unit_quota_ok?(
         base_usage,
         count_field,
         expanded,
         removed_entries,
         size,
         max_count,
         max_slots,
         max_quads
       ) do
    incoming_deltas =
      Enum.reduce(expanded, %{}, fn {row, cells}, acc ->
        quads = elem(row.fine.quads, 0)

        cells
        |> Enum.frequencies_by(fn {p, _} -> Wire.bucket(p, size) end)
        |> Enum.reduce(acc, fn {unit, slots}, inner ->
          Map.update(inner, unit, {1, slots, quads}, fn {c, s, q} ->
            {c + 1, s + slots, q + quads}
          end)
        end)
      end)

    Enum.all?(incoming_deltas, fn {unit, {dc, ds, dq}} ->
      {bc, bs, bq} = Map.get(base_usage, unit, {0, 0, 0})

      {rc, rs, rq} =
        Enum.reduce(removed_entries, {0, 0, 0}, fn entry, {ac, as, aq} ->
          case Map.get(Map.fetch!(entry, count_field), unit) do
            nil -> {ac, as, aq}
            slots -> {ac + 1, as + slots, aq + entry.quads}
          end
        end)

      bc - rc + dc <= max_count and bs - rs + ds <= max_slots and bq - rq + dq <= max_quads
    end)
  end

  # Decor 与 Solid 允许同域；两 Decor 微格相交拒；两 Solid 按 1/8 m 活砖微格相交拒（同 1 m³ 宏格内不重叠活砖合法共处）。
  defp check_fine_overlap_indexed(idx, expanded, removed) do
    decor_points = for {r, cells} <- expanded, not solid?(r), {p, _} <- cells, do: p
    solid_points = for {r, cells} <- expanded, solid?(r), {p, _} <- cells, do: p

    decor_conflict? =
      length(decor_points) != MapSet.size(MapSet.new(decor_points)) or
        Enum.any?(decor_points, fn p ->
          case Map.get(idx.decor_micros, p) do
            nil -> false
            owner -> not MapSet.member?(removed, owner)
          end
        end)

    solid_conflict? =
      length(solid_points) != MapSet.size(MapSet.new(solid_points)) or
        Enum.any?(solid_points, fn p ->
          case Map.get(idx.solid_micros, p) do
            nil -> false
            owner -> not MapSet.member?(removed, owner)
          end
        end)

    if decor_conflict? or solid_conflict?, do: {:error, :occupied}, else: :ok
  end

  # 新 Solid 触及的宏格不得含整格实体、有限液体或附件；与普通 refined 微格按 1/8 m 槽位精确判重。
  defp check_solid_world_conflicts(state, expanded, _removed) do
    solid_slots_by_cell =
      for {r, cells} <- expanded, solid?(r), {p, _} <- cells, reduce: %{} do
        acc ->
          {cell, slot} = Prefab.macro_slot(p)
          Map.update(acc, cell, [slot], &[slot | &1])
      end

    solid_macros = Map.keys(solid_slots_by_cell)

    if solid_macros == [] do
      {:ok, state}
    else
      macro_set = MapSet.new(solid_macros)
      regions = solid_macros |> Enum.map(&Canonical.region_of/1) |> Enum.uniq()

      near_regions =
        for {rx, ry, rz} <- regions,
            dx <- -1..1,
            dy <- -1..1,
            dz <- -1..1,
            uniq: true,
            do: {rx + dx, ry + dy, rz + dz}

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
        Enum.reduce_while(solid_slots_by_cell, {:ok, state}, fn {cell, incoming_slots},
                                                                {:ok, s} ->
          cond do
            Map.has_key?(s.liquid_units, cell) or Map.has_key?(s.macro_owners, cell) ->
              {:halt, {:error, :occupied}}

            Map.has_key?(s.refined, cell) and
                Enum.any?(
                  incoming_slots,
                  &(VoxelRegion.RefinedSlots.fetch(s.refined[cell], &1) != :error)
                ) ->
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
