defmodule VoxelRegion.World.Parcel do
  alias VoxelRegion.RefinedSlots

  @moduledoc """
  全局系统功能：地块导出与维护安装（Voxim `Docs/Playtest/terrain-transplant-design.md`）。

  - **导出** `export/2`：在同一个 seq 上读源世界半开宏格盒 `[lo, hi)` 的完整 L0 真值——每格 `{material, skins}`
    （空气也是内容）、细化槽、宏格归属、有限数量、实例树、附件（实例带的与玩家直接挂的无主附件）、相关属性行，
    以及实例用到的定义字节。盒内每棵实例树与每个附件必须完整落在盒内，否则拒绝，不切半座建筑。
  - **安装** `install/4`：一笔正常 World 提交（`Prefabs.prefab_reply`：后像、粗层、结构、碰撞、日志、广播），
    把目标盒 `[lo+Δ, hi+Δ)` 整体换成地块内容，盒外不变；与当前有效值相同的格不写 overlay。Δ 为整米；实例与附件取目标世界的新身份，锚点平移 8Δ 微格，
    放置者归作者（nil）。有限数量、HP 与部件状态随地块带入；温度与相态焓按目标环境温度重设（作者初态，
    计入 phase_authored 账）。维护安装拒绝触及保护区；仓库重摆只接受持有人完整覆盖的活跃区。目标原有实例／附件伸出盒外时整笔拒绝。
    静态关节随父子身份重映射并保留门禁，不授予旧放置者目标地块权属；在途或扫掠相交时拒绝。
    同 key 只装一次：回执记在 `material_supplies[{0, {:parcel, key}}]`，随事务进日志与检查点，重试返回原回执。
    缺失的定义只写进世界 prefabs 目录的 `.vxpd`（重启可加载），不进玩家发布列表。

  维护安装只经 release rpc 调用；在线重摆由 PlotProtection 提供持有人，客户端不得指定安装选项。
  """
  import VoxelRegion.World.Canonical
  alias VoxelRegion.{Attachments, Damage, Phase, Protection}
  alias VoxelRegion.World.{Edits, Prefabs, Fine}

  @micro VoxelRegion.Spatial.micro_resolution()
  @region VoxelRegion.Spatial.region_size()

  @doc "源世界盒内地块；返回 `{{:ok, parcel} | {:error, reason}, state}`（state 只多了解码缓存）。"
  def export(state, {lo, hi} = box) do
    cells = box_cells(box)
    state = Edits.ensure_sources(state, cells)

    {values, state} =
      Enum.map_reduce(cells, state, fn cell, s ->
        {:ok, value, s} = cell_value(s, 0, cell)
        {{cell, value}, s}
      end)

    inside? = &inside?(&1, box)

    refined =
      for cell <- refined_in_regions(state, regions(box)),
          inside?.(cell),
          into: %{},
          do: {cell, state.refined[cell]}

    macro_owners = Map.filter(state.macro_owners, fn {cell, _} -> inside?.(cell) end)

    with {:ok, ids} <- trees(state, refined, macro_owners, box, :instance_crosses_boundary) do
      owned =
        for {aid, {owner, _}} <- state.attachment_owners,
            MapSet.member?(ids, owner),
            into: MapSet.new(),
            do: aid

      # 玩家直接挂在格面上的附件没有主人：碰到盒内就随地块走（跨出盒界照样拒绝）。
      owned =
        for {slot, {aid, _}} <- state.attachments,
            not Map.has_key?(state.attachment_owners, aid),
            Enum.any?(Attachments.macros([slot]), inside?),
            into: owned,
            do: aid

      attachments =
        Map.filter(state.attachments, fn {_, {aid, _}} -> MapSet.member?(owned, aid) end)

      foreign =
        for {slot, {aid, _}} <- state.attachments,
            not MapSet.member?(owned, aid),
            Enum.any?(Attachments.macros([slot]), inside?),
            do: aid

      cond do
        not Enum.all?(Attachments.macros(Map.keys(attachments)), inside?) ->
          {{:error, :attachment_crosses_boundary}, state}

        foreign != [] ->
          {{:error, {:foreign_attachment, Enum.min(foreign)}}, state}

        true ->
          instances = Map.take(state.instances, MapSet.to_list(ids))

          rows =
            for row <- Map.values(state.damage), exported_row?(row, inside?, ids, owned), do: row

          {:ok, definitions} =
            VoxelRegion.Prefab.Catalog.closure(
              state.prefabs,
              Enum.uniq(for {_, i} <- instances, do: i.definition_id)
            )

          parts =
            Map.filter(state.movable_parts, fn {{parent, _}, _} -> MapSet.member?(ids, parent) end)

          format =
            if Enum.any?(instances, fn {_, r} -> Map.has_key?(r, :fine) end), do: 2, else: 1

          {{:ok,
            %{
              format: format,
              cv: state.cv,
              seq: state.seq,
              units_per_micro: state.material_units_per_micro,
              box: {lo, hi},
              cells: Map.new(values),
              refined:
                Map.new(refined, fn {cell, slots} -> {cell, RefinedSlots.to_map(slots)} end),
              macro_owners: macro_owners,
              liquid_units: Map.filter(state.liquid_units, fn {cell, _} -> inside?.(cell) end),
              instances: instances,
              attachments: attachments,
              movable_parts: parts,
              attachment_owners: Map.take(state.attachment_owners, MapSet.to_list(owned)),
              property_rows: rows,
              definitions: %{}
            }, definitions}, state}
      end
    else
      {:error, _} = error -> {error, state}
    end
  end

  # 瞬态热拍与流水字段：`parcel_install` 会按目标环境重设温度并重签 seq，不应使连续 500ms 热力稳态抖动阻断地块 CAS
  @transient_property_keys [:seq, :request_id, :temperature_kelvin, :phase_energy_j]
  @baseline_property_keys MapSet.new([
                            :digest,
                            :owner,
                            :incarnation,
                            :micro,
                            :granularity,
                            :material,
                            :hp,
                            :max_hp,
                            :defense,
                            :flags
                          ])

  @doc """
  剥离瞬态热拍漂移与流水号后的规范属性行列表（供指纹 CAS 与沙盒刷新差分共用 SSOT）。
  纯热力内核自动落盘的无损默认行（`flags == 0`、`hp == max_hp` 且不含电路/燃烧等扩展键）视为与无行等价，
  避免含水地块因 500ms 浮点热拍持续写入稳态行导致 CAS 死循环。
  """
  def canonical_property_rows(rows) when is_list(rows) do
    rows
    |> Enum.map(&Map.drop(&1, @transient_property_keys))
    |> Enum.reject(&pure_default_thermal_row?/1)
    |> Enum.sort()
  end

  def canonical_property_rows(_), do: []

  defp pure_default_thermal_row?(row) when is_map(row) do
    Map.get(row, :flags, 0) == 0 and
      Map.get(row, :hp) == Map.get(row, :max_hp) and
      Enum.all?(Map.keys(row), &MapSet.member?(@baseline_property_keys, &1))
  end

  defp pure_default_thermal_row?(_), do: false

  @doc """
  计算有界地块盒完整可发布内容的强摘要（SHA-256，32 字节），覆盖 `cells`（含 `skins`）、
  `refined`、`macro_owners`、`liquid_units`、`instances`、`attachments`、`attachment_owners`
  与规范化 `property_rows`（保留血量/标记/电路等持久属性，剥离瞬态热拍浮点抖动与流水号）。
  沙盒刷新判重与活世界安装 CAS 共用此单一定义，盒外世界活动不影响指纹。
  """
  def fingerprint(parcel) when is_map(parcel) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(
        {
          Map.get(parcel, :box),
          Map.get(parcel, :cells, %{}),
          Map.get(parcel, :refined, %{}),
          Map.get(parcel, :macro_owners, %{}),
          Map.get(parcel, :liquid_units, %{}),
          Map.get(parcel, :instances, %{}),
          Map.get(parcel, :attachments, %{}),
          Map.get(parcel, :attachment_owners, %{}),
          canonical_property_rows(Map.get(parcel, :property_rows, []))
        }
        |> with_movable_fingerprint(Map.get(parcel, :movable_parts, %{})),
        [:deterministic]
      )
    )
  end

  # 不含关节的既有地块保持原 CAS 身份。
  defp with_movable_fingerprint(base, parts) when map_size(parts) == 0, do: base
  defp with_movable_fingerprint(base, parts), do: Tuple.insert_at(base, tuple_size(base), parts)

  @doc "World 调用：同 key 防重后安装；可选 `opts[:expected_base_fingerprint]` 原子校验目标盒基线（CAS），`opts[:return_post_state]` 原子返回安装后快照与实例映射。"
  def install(state, key, parcel, {_, _, _} = delta, definitions, opts \\ [])
      when is_binary(key) and byte_size(key) > 0 do
    rkey = {0, {:parcel, key}}

    case Map.fetch(state.material_supplies, rkey) do
      {:ok, receipt} ->
        reply =
          if Keyword.get(opts, :return_post_state, false),
            do: Map.put(receipt, :replayed, true),
            else: receipt

        {:reply, {:ok, reply}, state}

      :error ->
        install_new(state, rkey, parcel, delta, definitions, opts)
    end
  end

  @doc "准备入口复用既有回执owner；重试不能被已无关的定义读取阻断。"
  def preparation(state, key) when is_binary(key) and byte_size(key) > 0 do
    case Map.fetch(state.material_supplies, {0, {:parcel, key}}) do
      {:ok, receipt} -> {:done, {:ok, receipt}}
      :error -> :ready
    end
  end

  def preparation(_state, _key), do: {:done, {:error, :invalid_parcel_key}}

  defp install_new(%{properties: nil} = state, _, _, _, _, _) do
    {:reply, {:error, :property_catalog_unavailable}, state}
  end

  defp install_new(state, rkey, parcel, delta, definitions, opts) do
    {lo, hi} = parcel.box
    target = {shift(lo, delta), shift(hi, delta)}
    {{x0, _, z0} = tlo, {x1, y1, z1}} = target
    cells = box_cells(target)
    unknown = parcel |> materials() |> Enum.reject(&Map.has_key?(state.properties.materials, &1))

    with true <-
           parcel.units_per_micro == state.material_units_per_micro || {:error, :units_mismatch},
         true <- unknown == [] || {:error, {:unknown_materials, unknown}},
         true <-
           (Edits.valid_edit_coord?(tlo) and Edits.valid_edit_coord?({x1 - 1, y1 - 1, z1 - 1})) ||
             {:error, :invalid_coordinate},
         :ok <-
           authorize_target(state.protection, {x0, z0}, {x1 - 1, z1 - 1}, opts[:vault_holder]),
         state = Edits.ensure_sources(state, cells) |> warm(target),
         {:ok, state} <-
           verify_expected_base(state, target, Keyword.get(opts, :expected_base_fingerprint)),
         {:ok, removed} <- target_trees(state, target),
         {:ok, old_fine, _new_fine} <- fine_install(state, parcel, removed, delta, target),
         {:ok, parts} <-
           VoxelRegion.World.MovableParts.parcel_parts(parcel, state.prefabs, definitions) do
      before = state
      seq = before.seq + 1
      next = Prefabs.clear_subtree(state, removed)

      {next, changed_macro} =
        Enum.reduce(cells, {next, []}, fn cell, {s, acc} ->
          had_owner = Map.has_key?(s.macro_owners, cell)
          had_liquid = Map.has_key?(s.liquid_units, cell)

          s = %{
            (s
             |> put_macro_owner(cell, nil)
             |> put_liquid(%{cell => 0}))
            | placed_by: chunk_delete(s.placed_by, cell)
          }

          value = Map.fetch!(parcel.cells, shift(cell, neg(delta)))

          # 与当前有效值（含生成底图）相同的格不另写 overlay：整园迁入时高处两边同为空气、深处同为岩石，
          # 每格一条会让目标世界白添约千万条 overlay。
          case cell_value(s, 0, cell) do
            {:ok, ^value, s} ->
              {s, if(had_owner or had_liquid, do: [cell | acc], else: acc)}

            {:ok, _, s} ->
              {Edits.put_overlay(s, 0, cell, value), [cell | acc]}
          end
        end)

      ids =
        parcel.instances
        |> Map.keys()
        |> Enum.sort()
        |> Enum.with_index()
        |> Map.new(fn {id, n} -> {id, {seq, n}} end)

      base = max(next.attachment_serial, before.seq)

      aids =
        for({_, {aid, _}} <- parcel.attachments, do: aid)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.with_index(1)
        |> Map.new(fn {id, n} -> {id, base + n} end)

      micro = map3(delta, &(&1 * @micro))

      next =
        Enum.reduce(parcel.refined, next, fn {cell, slots}, s ->
          put_refined(
            s,
            shift(cell, delta),
            Map.new(slots, fn {slot, {m, owner}} -> {slot, {m, ids[owner]}} end)
          )
        end)

      next =
        put_attachments(
          next,
          Map.new(parcel.attachments, fn {{kind, axis, p}, {aid, m}} ->
            {{kind, axis, shift(p, micro)}, {aids[aid], m}}
          end)
        )

      next =
        Enum.reduce(parcel.macro_owners, next, fn {cell, owner}, s ->
          put_macro_owner(s, shift(cell, delta), ids[owner])
        end)

      next =
        put_liquid(
          next,
          Map.new(parcel.liquid_units, fn {cell, q} -> {shift(cell, delta), q} end)
        )

      installed_instances =
        Map.new(parcel.instances, fn {id, i} ->
          {ids[id],
           %{i | anchor: shift(i.anchor, micro), parent_id: Map.get(ids, i.parent_id, {0, 0})}
           |> Map.put(:placed_by, nil)}
        end)

      installed_fine =
        Map.filter(installed_instances, fn {_, row} -> Map.has_key?(row, :fine) end)

      with {:ok, next} <-
             if(map_size(installed_fine) == 0,
               do: {:ok, next},
               else: Fine.admit(next, Map.values(installed_fine), MapSet.new())
             ),
           {:ok, next} <-
             publish_definitions(
               next,
               Map.drop(parcel.definitions, Map.keys(before.prefabs)),
               definitions
             ) do
        next = %{
          next
          | instances: Map.merge(next.instances, installed_instances),
            movable_parts:
              Map.merge(
                next.movable_parts,
                Map.new(parts, fn {{parent, slot}, part} ->
                  {{Map.fetch!(ids, parent), slot},
                   %{part | leaf_id: Map.fetch!(ids, part.leaf_id)}}
                end)
              ),
            attachment_owners:
              Map.merge(
                next.attachment_owners,
                Map.new(parcel.attachment_owners, fn {aid, {owner, slot}} ->
                  {aids[aid], {ids[owner], slot}}
                end)
              ),
            attachment_serial: base + map_size(aids)
        }

        next =
          Enum.reduce(installed_fine, next, fn {id, row}, s ->
            Fine.put_instance(s, id, row)
          end)

        # 带数量记录的相态宏格：数量随地块，焓按目标环境温度重设（与作者填相同的初态与 phase_authored 账）；
        # 无记录的天然相态地形仍是默认满格、环境温度，不新建记录。
        phase =
          for {cell, q} <- parcel.liquid_units,
              {m, _} = parcel.cells[cell],
              phase_material?(next, m),
              into: %{},
              do: {shift(cell, delta), {m, q}}

        capacity = liquid_capacity(next)

        values =
          Map.new(phase, fn {cell, {m, q}} ->
            {cell,
             Phase.quantize(
               {Phase.energy(
                  %{material: m},
                  q / capacity,
                  next.properties.materials[m],
                  ambient_at(next, cell)
                ), q}
             )}
          end)

        thermal = VoxelRegion.World.Phases.authored(next.thermal, values)
        next = %{next | thermal: thermal}

        rows =
          for row <- parcel.property_rows,
              not (row.granularity == 0 and Map.has_key?(phase, shift(Damage.macro(row), delta))),
              do: carried_row(before, next, row, delta, ids, aids)

        receipt = %{
          seq: seq,
          source: %{cv: parcel.cv, seq: parcel.seq, box: parcel.box},
          delta: delta,
          box: target,
          cells: length(cells),
          instances: map_size(ids),
          removed_instances: MapSet.size(removed),
          attachments: map_size(aids),
          liquid_cells: map_size(parcel.liquid_units),
          units: units_delta(units(before, cells, target), units(next, cells, target))
        }

        receipt =
          case Keyword.get(opts, :source_tag) do
            nil -> receipt
            tag -> Map.put(receipt, :source_tag, tag)
          end

        next = %{
          next
          | damage: Map.merge(next.damage, Map.new(rows, &{Damage.key(&1), &1})),
            material_supplies: Map.put(next.material_supplies, rkey, receipt)
        }

        incoming = Map.to_list(installed_fine)
        {next, fine_keys} = Fine.view(next, Map.to_list(old_fine) ++ incoming)

        fine_solid_cells =
          (Map.values(old_fine) ++ Map.values(installed_fine))
          |> Enum.filter(&Fine.solid?/1)
          |> Enum.flat_map(&Fine.macros/1)
          |> Enum.uniq()

        dirty_cells =
          Enum.uniq(
            changed_macro ++
              Prefabs.subtree_cells(before, removed) ++
              Enum.map(Map.keys(parcel.refined), &shift(&1, delta)) ++
              Enum.map(Map.keys(parcel.macro_owners), &shift(&1, delta)) ++
              Enum.map(Map.keys(parcel.liquid_units), &shift(&1, delta)) ++
              Attachments.macros(
                Enum.map(Map.keys(parcel.attachments), fn {k, a, p} -> {k, a, shift(p, micro)} end)
              ) ++
              fine_solid_cells
          )

        case Prefabs.prefab_reply(before, next, :operator, dirty_cells, %{
               fine_keys: fine_keys,
               fine_solid_cells: fine_solid_cells,
               material_supplies: %{rkey => receipt},
               parcel_phase_values: values,
               property_states: rows
             }) do
          {:reply, {:ok, ^seq}, next} ->
            if Keyword.get(opts, :return_post_state, false) do
              # 与本次安装在同一个 World 串行回合内原子导出目标盒结果与实例映射，消除安装后另起读回的并发窗口
              case export(next, target) do
                {{:ok, post_parcel, _defs}, next2} ->
                  enriched =
                    Map.merge(receipt, %{
                      replayed: false,
                      post_parcel: post_parcel,
                      instance_id_map: ids
                    })

                  {:reply, {:ok, enriched}, next2}

                {{:error, reason}, _} ->
                  {:reply, {:error, {:post_install_export_failed_after_commit, receipt, reason}},
                   next}
              end
            else
              {:reply, {:ok, receipt}, next}
            end

          {:reply, {:error, reason}, _} ->
            {:reply, {:error, reason}, before}
        end
      else
        {:error, reason} -> {:reply, {:error, reason}, before}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp authorize_target(protection, min, max, nil) do
    if Protection.overlaps?(protection, min, max), do: {:error, :protected}, else: :ok
  end

  # 在同一个提交回合内检查整个闭区间，不能只检查四角或允许中间有无主空隙。
  defp authorize_target(protection, {x0, z0}, {x1, z1}, {kind, _} = holder)
       when kind in [:character, :guild] do
    covered =
      Enum.all?(x0..x1, fn x ->
        Enum.all?(z0..z1, fn z ->
          case Protection.region_at(protection, {x, 0, z}) do
            {_, %{holder: ^holder} = region} -> Map.get(region, :lifecycle, :active) == :active
            _ -> false
          end
        end)
      end)

    if covered, do: :ok, else: {:error, :unit_not_owned}
  end

  # 目标盒原子 CAS 校验：只比较目标盒内完整可发布内容指纹，盒外世界变化不触发误冲突。
  defp verify_expected_base(state, _target, nil), do: {:ok, state}

  defp verify_expected_base(state, target, expected_fp) when is_binary(expected_fp) do
    case export(state, target) do
      {{:ok, current_parcel, _defs}, next_state} ->
        actual_fp = fingerprint(current_parcel)

        if actual_fp == expected_fp do
          {:ok, next_state}
        else
          {:error,
           {:stale_live_parcel,
            %{
              expected: Base.encode16(expected_fp, case: :lower),
              actual: Base.encode16(actual_fp, case: :lower),
              current_seq: next_state.seq
            }}}
        end

      {{:error, reason}, _next_state} ->
        {:error, {:stale_live_parcel_check_failed, reason}}
    end
  end

  defp verify_expected_base(_state, _target, _invalid),
    do: {:error, :invalid_expected_base_fingerprint}

  # 盒内实例（细化槽与宏格归属的部件及其祖先）整棵树必须在盒内；返回这些树的全部实例身份。
  defp trees(state, refined, macro_owners, box, error) do
    cond do
      VoxelRegion.World.MovableParts.intersects?(state, box) ->
        {:error, :movable_in_transit}

      VoxelRegion.World.Mechanisms.intersects?(state, box) ->
        {:error, :dynamic_mechanism_unsupported}

      true ->
        static_trees(state, refined, macro_owners, &inside?(&1, box), error)
    end
  end

  # 授权、配额和内容校验都先于写定义、替换目标与安装回执。
  defp fine_install(state, p, removed, delta, target) do
    old = for id <- removed, %{fine: _} = row <- [state.instances[id]], into: %{}, do: {id, row}

    fine =
      Map.filter(p.instances, fn {_, row} ->
        Map.has_key?(row, :fine) or VoxelRegion.Prefab.Fine.official?(row.definition_id)
      end)

    fine_defs = Map.keys(p.definitions) |> Enum.filter(&VoxelRegion.Prefab.Fine.official?/1)

    cond do
      Enum.any?(old, fn {_, row} -> row.placed_by != nil end) ->
        {:error, :fine_unsupported}

      map_size(fine) == 0 and p.format == 1 and fine_defs == [] ->
        {:ok, old, %{}}

      p.format != 2 or map_size(fine) == 0 or
        not Fine.enabled?(state) or state.source == VoxelRegion.FloatingIslandStore ->
        {:error, :fine_unsupported}

      true ->
        offset = map3(delta, &(&1 * @micro))

        ordinary_slots =
          for {_oid, inst} <- p.instances,
              not Map.has_key?(inst, :fine),
              parent = Map.get(inst, :parent_id, {0, 0}),
              parent != {0, 0},
              into: MapSet.new(),
              do: {parent, Map.get(inst, :component_slot, 0)}

        shifted =
          Enum.reduce_while(Enum.sort(fine), {:ok, %{}, ordinary_slots}, fn
            {id,
             %{
               definition_id: def_id,
               placed_by: nil,
               fine: row_fine,
               units_per_micro: units,
               parent_id: p_id,
               component_slot: slot,
               anchor: {x, y, z},
               orientation: o
             } = i},
            {:ok, acc, used_slots}
            when units == state.material_units_per_micro and is_integer(x) and is_integer(y) and
                   is_integer(z) and is_integer(slot) and slot >= 0 ->
              parent_ok? =
                if p_id == {0, 0} do
                  slot == 0
                else
                  p_id < id and match?(%{}, p.instances[p_id]) and
                    not Map.has_key?(p.instances[p_id], :fine) and
                    not MapSet.member?(used_slots, {p_id, slot})
                end

              with true <- parent_ok? || {:error, :fine_unsupported},
                   true <-
                     (VoxelRegion.Prefab.Fine.official?(def_id) and
                        Map.has_key?(p.definitions, def_id) and
                        Map.has_key?(state.prefabs, def_id)) ||
                       {:error, :fine_unsupported},
                   expected = state.prefabs[def_id].summary.fine,
                   true <- row_fine == expected || {:error, :fine_unsupported},
                   true <-
                     valid_fine_damaged_mask?(expected, Map.get(i, :fine_damaged_mask)) ||
                       {:error, :fine_unsupported},
                   a = shift(i.anchor, offset),
                   shifted_row = %{i | anchor: a},
                   {:ok, _, _} <- Fine.footprint(expected, a, o),
                   cells = Fine.macros(shifted_row),
                   true <-
                     cells != [] and
                       Enum.all?(
                         [elem(VoxelRegion.Prefab.macro_slot(a), 0) | cells],
                         &inside?(&1, target)
                       ) do
                next_slots =
                  if p_id == {0, 0}, do: used_slots, else: MapSet.put(used_slots, {p_id, slot})

                {:cont, {:ok, Map.put(acc, id, shifted_row), next_slots}}
              else
                false -> {:halt, {:error, {:instance_crosses_boundary, id}}}
                error -> {:halt, error}
              end

            _, _ ->
              {:halt, {:error, :fine_unsupported}}
          end)

        with {:ok, rows, _} <- shifted, do: {:ok, old, rows}
    end
  end

  defp valid_fine_damaged_mask?(_expected, nil), do: true

  defp valid_fine_damaged_mask?(
         %{flags: 0, mask: <<def_int::little-512>>},
         <<dm_int::little-512>>
       ) do
    import Bitwise
    dm_int != 0 and band(dm_int, bnot(def_int)) == 0 and bxor(def_int, dm_int) != 0
  end

  defp valid_fine_damaged_mask?(_, _), do: false

  defp static_trees(state, refined, macro_owners, inside?, error) do
    owners =
      for({_, slots} <- refined, {_, {_, owner}} <- slots, do: owner) ++ Map.values(macro_owners)

    decorations =
      for {id, %{fine: _} = r} <- state.instances, Enum.any?(Fine.macros(r), inside?), do: id

    roots =
      for id <-
            MmoContracts.Voxel.Refined.ancestors(
              state.instances,
              Enum.uniq(decorations ++ owners)
            ),
          Map.get(state.instances[id], :parent_id, {0, 0}) == {0, 0},
          do: id

    Enum.reduce_while(Enum.sort(roots), {:ok, MapSet.new()}, fn root, {:ok, acc} ->
      tree = Prefabs.subtree_ids(state, root)

      cond do
        Enum.any?(state.movable_active, fn {parent, _} -> MapSet.member?(tree, parent) end) ->
          {:halt, {:error, :movable_in_transit}}

        Enum.any?(tree, &Map.has_key?(state.mechanisms, &1)) ->
          {:halt, {:error, :dynamic_mechanism_unsupported}}

        Map.has_key?(state.instances[root], :fine) ->
          row = state.instances[root]

          if Enum.all?(
               [elem(VoxelRegion.Prefab.macro_slot(row.anchor), 0) | Fine.macros(row)],
               inside?
             ), do: {:cont, {:ok, MapSet.put(acc, root)}}, else: {:halt, {:error, {error, root}}}

        Enum.all?(Prefabs.subtree_cells(state, tree), inside?) and
            Enum.all?(tree, fn id ->
              case Map.get(state.instances, id) do
                %{fine: _, anchor: a} -> inside?.(elem(VoxelRegion.Prefab.macro_slot(a), 0))
                _ -> true
              end
            end) ->
          {:cont, {:ok, MapSet.union(acc, tree)}}

        true ->
          {:halt, {:error, {error, root}}}
      end
    end)
  end

  # 目标盒里要被替换的原有实例：整树在盒内才可清；盒外实例的附件不得伸进盒内。
  defp target_trees(state, box) do
    inside? = &inside?(&1, box)

    refined =
      for cell <- refined_in_regions(state, regions(box)),
          inside?.(cell),
          into: %{},
          do: {cell, state.refined[cell]}

    with {:ok, ids} <-
           trees(
             state,
             refined,
             Map.filter(state.macro_owners, fn {cell, _} -> inside?.(cell) end),
             box,
             :target_instance_crosses_boundary
           ) do
      # 先按盒筛：独立附件（玩家所挂）没有主人记录；盒内的这类附件不随任何被清的树移除，按越界拒绝。
      kept =
        for {slot, {aid, _}} <- state.attachments,
            Enum.any?(Attachments.macros([slot]), inside?),
            not removed_with_tree?(state.attachment_owners[aid], ids),
            do: aid

      if kept == [],
        do: {:ok, ids},
        else: {:error, {:target_attachment_crosses_boundary, Enum.min(kept)}}
    end
  end

  defp removed_with_tree?({owner, _slot}, ids), do: MapSet.member?(ids, owner)
  defp removed_with_tree?(nil, _ids), do: false

  defp exported_row?(%{granularity: g} = row, inside?, _ids, _owned) when g in [0, 1],
    do: inside?.(Damage.macro(row))

  defp exported_row?(%{granularity: 2, owner: owner}, _inside?, ids, _owned),
    do: MapSet.member?(ids, owner)

  defp exported_row?(%{incarnation: aid}, _inside?, _ids, owned), do: MapSet.member?(owned, aid)

  # 属性行换到目标身份：坐标平移，部件／附件身份映射，宏格身份取本笔之后的世代；温度按目标环境重设。
  defp carried_row(before, next, row, delta, ids, aids) do
    cell = shift(Damage.macro(row), delta)
    seq = before.seq + 1

    {owner, incarnation} =
      case row.granularity do
        0 ->
          changed =
            elem(cell_value(before, 0, cell), 1) != elem(cell_value(next, 0, cell), 1) or
              Map.get(before.macro_owners, cell) != Map.get(next.macro_owners, cell)

          {Map.get(next.macro_owners, cell, {0, 0}),
           if(changed, do: seq, else: VoxelRegion.EpochChunk.get(next.epochs, cell, 0))}

        g when g in [1, 2] ->
          {ids[row.owner], elem(ids[row.owner], 0)}

        _ ->
          {aid, type} = row.owner
          {{aids[aid], type}, aids[aid]}
      end

    row = %{
      row
      | micro: shift(row.micro, map3(delta, &(&1 * @micro))),
        owner: owner,
        incarnation: incarnation,
        seq: seq,
        request_id: 0,
        digest: next.properties.digest
    }

    if Map.has_key?(row, :temperature_kelvin),
      do: %{row | temperature_kelvin: ambient_at(next, cell)},
      else: row
  end

  # 原字节已经由本次准备的Prefab owner验证；只持久化缺失定义并接纳轻描述，不在World里再解码编译。
  defp publish_definitions(state, incoming, prepared) do
    Enum.reduce_while(incoming, {:ok, state}, fn {id, bytes}, {:ok, current} ->
      target = Path.join(current.prefab_dir, Base.encode16(id, case: :lower) <> ".vxpd")

      case Prefabs.write_new_prefab(target, bytes) do
        :ok ->
          row = %{Map.fetch!(prepared, id) | source: target}
          {:cont, {:ok, %{current | prefabs: Map.put(current.prefabs, id, row)}}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp materials(parcel) do
    (for({_, {m, _}} <- parcel.cells, do: m) ++
       for({_, slots} <- parcel.refined, {_, {m, _}} <- slots, do: m) ++
       for({_, {_, m}} <- parcel.attachments, do: m))
    |> Enum.uniq()
    |> Enum.reject(&(&1 == 0))
  end

  # 盒内材料量（宏格按有限数量、细化槽、附件槽）；回执记安装前后的净差，供作者安装记账。
  # 盒内 L0 区域先解码进缓存：之后 `before`／`next` 都带着它，回执的材料差额与属性行逐格读当前值时不再每格现场生成并解码整个区域
  # （320 万格的如园分批安装曾因此卡在 GeneratedStore.read 上）。
  defp warm(state, box) do
    Enum.reduce(regions(box), state, fn region, s ->
      case decoded(s, 0, region) do
        {:ok, _, s} -> s
        {:error, _, s} -> s
      end
    end)
  end

  defp units(state, cells, box) do
    capacity = liquid_capacity(state)

    acc =
      Enum.reduce(cells, %{}, fn cell, acc ->
        acc =
          case cell_value(state, 0, cell) do
            {:ok, {0, _}, _} ->
              acc

            {:ok, {m, _}, _} ->
              Map.update(
                acc,
                m,
                Map.get(state.liquid_units, cell, capacity),
                &(&1 + Map.get(state.liquid_units, cell, capacity))
              )
          end

        Enum.reduce(Map.get(state.refined, cell, RefinedSlots.empty()), acc, fn {_, {m, _}},
                                                                                acc ->
          Map.update(
            acc,
            m,
            state.material_units_per_micro,
            &(&1 + state.material_units_per_micro)
          )
        end)
      end)

    acc =
      Enum.reduce(state.attachments, acc, fn {{_, _, p} = slot, {_, m}}, acc ->
        if inside?(map3(p, &Integer.floor_div(&1, @micro)), box) do
          n = Attachments.units([slot], state.properties)
          Map.update(acc, m, n, &(&1 + n))
        else
          acc
        end
      end)

    Enum.reduce(state.instances, acc, fn
      {_id, %{fine: _, anchor: a} = row}, acc ->
        if inside?(map3(a, &Integer.floor_div(&1, @micro)), box) do
          Enum.reduce(Fine.raw_live_quantities(state, row), acc, fn {m, n}, inner ->
            if n > 0, do: Map.update(inner, m, n, &(&1 + n)), else: inner
          end)
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp units_delta(old, new),
    do:
      Map.merge(Map.new(old, fn {m, n} -> {m, -n} end), new, fn _, a, b -> a + b end)
      |> Map.reject(fn {_, n} -> n == 0 end)

  defp box_cells({{x0, y0, z0}, {x1, y1, z1}}),
    do: for(x <- x0..(x1 - 1)//1, y <- y0..(y1 - 1)//1, z <- z0..(z1 - 1)//1, do: {x, y, z})

  defp regions({{x0, y0, z0}, {x1, y1, z1}}),
    do:
      for(
        x <- floor_div(x0, @region)..floor_div(x1 - 1, @region)//1,
        y <- floor_div(y0, @region)..floor_div(y1 - 1, @region)//1,
        z <- floor_div(z0, @region)..floor_div(z1 - 1, @region)//1,
        do: {x, y, z}
      )

  defp inside?({x, y, z}, {{x0, y0, z0}, {x1, y1, z1}}),
    do: x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1

  defp shift({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}
  defp neg(p), do: map3(p, &(-&1))
  defp map3({x, y, z}, f), do: {f.(x), f.(y), f.(z)}
end
