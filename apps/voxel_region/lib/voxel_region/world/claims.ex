defmodule VoxelRegion.World.Claims do
  @moduledoc """
  全局系统功能：受保护区域：意图许可的受影响格、玩家认领与提交。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  alias MmoContracts.OrgPermissions
  alias MmoContracts.Sovereignty, as: SovereigntyContract
  alias VoxelRegion.Access
  alias VoxelRegion.Attachments
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.Protection
  alias VoxelRegion.RefinedSlots
  alias VoxelRegion.World.Thermal
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.{Edits, Liquids, Log, Observation, Prefabs}

  # ---- 受保护区域：意图许可的受影响格、玩家认领适配、提交

  # 工具意图作用的全部宏格：宏格本身、叶子构件的全部占用格、附件整件的足迹。
  def target_cells(state, %{granularity: 3} = t),
    do: Attachments.macros(attachment_slots(state, t.incarnation))

  def target_cells(state, %{granularity: 2} = t),
    do: micro_owner_cells(state, MapSet.new([t.owner]))

  def target_cells(_state, t), do: [Damage.macro(t)]

  # 附件放置的足迹必须落在同一持有者内（玩法规则：不跨区域边界）；拆除只看现有整件足迹。能否写这些格由 Access 判定。
  def attachment_protection(state, actor, r) do
    cells =
      if r.action == 0,
        do: Attachments.macros(Attachments.footprint(r.kind, r.axis, r.anchor, r.size)),
        else: Attachments.macros(attachment_slots(state, r.id))

    single =
      r.action != 0 or Protection.empty?(state.protection) or
        length(Enum.uniq_by(cells, &Protection.holder(state.protection, &1))) <= 1

    if single,
      do:
        VoxelRegion.Access.authorize_cells(
          VoxelRegion.Access.character_principal(actor),
          state.protection,
          cells,
          :character_intent
        ),
      else: {:error, :protected_region}
  end

  # 玩家适配（认领工具）：第一次点地面记第一角；第二次点记对角并建区域（再点第一角同一格 = 取消）；
  # 无待定角时点自己区域内的格 = 释放该区域。每次点击都经工具射线的射程与遮挡裁决。
  # 上限（数量、面积）来自工具目录行；拒绝：:region_too_large / :region_limit / :region_overlap / :region_occupied。
  def claim_region(_before, state, actor, request, target, tool) do
    holder = {:character, actor.cid}
    cell = Damage.macro(target)
    pending = Map.get(state.claim_corners, actor.player)
    p = state.protection
    corners = Map.delete(state.claim_corners, actor.player)

    cond do
      request.action != 1 ->
        {:reply, {:error, :invalid_protection_operation}, state}

      pending == cell ->
        {:reply, {:ok, state.seq}, %{state | claim_corners: corners}}

      pending != nil ->
        {x0, _, z0} = pending
        {x1, _, z1} = cell
        min = {min(x0, x1), min(z0, z1)}
        max = {max(x0, x1), max(z0, z1)}

        region = %{
          holder: holder,
          min: min,
          max: max,
          created_seq: state.seq + 1,
          created_by: actor.cid
        }

        state = %{state | claim_corners: corners}

        cond do
          Protection.area(region) > tool["region_max_area_m2"] ->
            {:reply, {:error, :region_too_large}, state}

          length(Protection.held(p, holder)) >= tool["region_max_count"] ->
            {:reply, {:error, :region_limit}, state}

          (policy_error =
             check_claim_policy(Map.get(state, :claim_policy), actor, min, max, :character)) !=
              :ok ->
            {:reply, policy_error, state}

          Protection.overlaps?(p, min, max) ->
            {:reply, {:error, :region_overlap}, state}

          region_occupied?(state, region, actor.cid) ->
            {:reply, {:error, :region_occupied}, state}

          true ->
            commit_protection(state, state, {:character, actor.cid}, %{
              {state.seq + 1, 1} => region
            })
        end

      match?({_, %{holder: ^holder}}, Protection.region_at(p, cell)) ->
        {id, _} = Protection.region_at(p, cell)

        commit_protection(state, %{state | claim_corners: corners}, {:character, actor.cid}, %{
          id => nil
        })

      Protection.holder(p, cell) != nil ->
        {:reply, {:error, :region_overlap}, state}

      (policy_error =
         check_claim_policy_point(Map.get(state, :claim_policy), actor, cell, :character)) != :ok ->
        {:reply, policy_error, state}

      true ->
        {:reply, {:ok, state.seq},
         %{state | claim_corners: Map.put(state.claim_corners, actor.player, cell)}}
    end
  end

  @default_guild_max_area_m2 1_000_000
  @default_guild_max_count 64
  @default_character_max_units 16

  @doc """
  全服统一 32 m 归属单位拼接认领：个人（`:character`）或公会（`:guild`）一次认领一个或多个 32 m × 32 m 标准归属单位
  （如 `[{0, 0}, {1, 0}, {0, 1}]` 拼成 L 形、T 形等任意非方形领地），每单位独立落盘且同持有者相邻格自动无缝互通。
  """
  def claim_units(before, state, actor, holder_kind, unit_coords, opts \\ [])
      when is_map(actor) and holder_kind in [:character, :guild] and is_list(unit_coords) do
    units = Enum.uniq(unit_coords)

    with :ok <- validate_unit_list(units),
         {:ok, holder} <- resolve_unit_holder(actor, holder_kind),
         :ok <- check_unit_quota(state.protection, holder, holder_kind, length(units), opts),
         {:ok, delta} <-
           build_unit_regions_delta(state, actor, holder, holder_kind, units, opts[:authorizer]) do
      commit_protection(before, state, Access.character_principal(actor), delta)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc """
  全服统一 32 m 归属单位按格释放：允许个人或持 `:claim_guild_plot` 权限的公会成员按单个/多个 32 m 单位退地重塑领地形状；
  处于 `:frozen_grace` 冻结宽限期的单位禁止普通释放（显式拒绝 `:protected_region_frozen`）。
  """
  def release_units(before, state, actor, holder_kind, unit_coords)
      when is_map(actor) and holder_kind in [:character, :guild] and is_list(unit_coords) do
    units = Enum.uniq(unit_coords)

    with :ok <- validate_unit_list(units),
         {:ok, holder} <- resolve_unit_holder(actor, holder_kind),
         {:ok, delta} <- resolve_release_unit_delta(state.protection, holder, units) do
      commit_protection(before, state, Access.character_principal(actor), delta)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @doc """
  公会圈地提交（Sov-3，已统一对齐 32 m 归属单位）：
  - 默认要求矩形严格对齐 32 m 网格（否则拒绝 `:unaligned_ownership_unit`），并自动拆分为标准 32 m 归属单位原子落盘，
    便于后续按单格扩建/退租拼成非方形领地；
  - 可通过 `align_to_units: false` 兼容旧调用方测试夹具。
  """
  def claim_guild_region(before, state, actor, {x0, z0} = min_xz, {x1, z1} = max_xz, opts \\ [])
      when is_map(actor) and is_integer(x0) and is_integer(z0) and is_integer(x1) and
             is_integer(z1) do
    align? = Keyword.get(opts, :align_to_units, true)

    cond do
      x0 > x1 or z0 > z1 ->
        {:reply, {:error, :invalid_region}, state}

      align? and not SovereigntyContract.unit_aligned_rect?(min_xz, max_xz) ->
        {:reply, {:error, :unaligned_ownership_unit}, state}

      align? ->
        units = SovereigntyContract.cells_in_rect(min_xz, max_xz)
        claim_units(before, state, actor, :guild, units, opts)

      true ->
        claim_guild_region_raw(before, state, actor, min_xz, max_xz, opts)
    end
  end

  defp claim_guild_region_raw(before, state, actor, min_xz, max_xz, opts) do
    guild_id = Map.get(actor, :guild_id)
    perms = Map.get(actor, :guild_permissions, [])
    max_area = Keyword.get(opts, :max_area_m2, @default_guild_max_area_m2)
    max_count = Keyword.get(opts, :max_count, @default_guild_max_count)
    p = state.protection

    cond do
      not (is_integer(guild_id) and guild_id > 0) or
          not OrgPermissions.has?(perms, :claim_guild_plot) ->
        {:reply, {:error, :guild_claim_permission_required}, state}

      true ->
        holder = {:guild, guild_id}

        region = %{
          holder: holder,
          min: min_xz,
          max: max_xz,
          created_seq: state.seq + 1,
          created_by: Map.get(actor, :cid)
        }

        cond do
          Protection.area(region) > max_area ->
            {:reply, {:error, :region_too_large}, state}

          length(Protection.held(p, holder)) >= max_count ->
            {:reply, {:error, :region_limit}, state}

          (policy_error =
             check_claim_policy(Map.get(state, :claim_policy), actor, min_xz, max_xz, :guild)) !=
              :ok ->
            {:reply, policy_error, state}

          Protection.overlaps?(p, min_xz, max_xz) ->
            {:reply, {:error, :region_overlap}, state}

          region_occupied?(state, region, Map.get(actor, :cid)) ->
            {:reply, {:error, :region_occupied}, state}

          true ->
            commit_protection(
              before,
              state,
              Access.character_principal(actor),
              %{{state.seq + 1, 1} => region}
            )
        end
    end
  end

  defp validate_unit_list([]), do: {:error, :invalid_region}

  defp validate_unit_list(units) do
    if Enum.all?(units, fn
         {ux, uz} when is_integer(ux) and is_integer(uz) -> true
         _ -> false
       end) do
      :ok
    else
      {:error, :invalid_region}
    end
  end

  defp resolve_unit_holder(actor, :character) do
    case Map.get(actor, :cid) do
      cid when is_integer(cid) and cid > 0 -> {:ok, {:character, cid}}
      _ -> {:error, :invalid_actor}
    end
  end

  defp resolve_unit_holder(actor, :guild) do
    guild_id = Map.get(actor, :guild_id)
    perms = Map.get(actor, :guild_permissions, [])

    if is_integer(guild_id) and guild_id > 0 and OrgPermissions.has?(perms, :claim_guild_plot) do
      {:ok, {:guild, guild_id}}
    else
      {:error, :guild_claim_permission_required}
    end
  end

  defp check_unit_quota(protection, holder, holder_kind, add_count, opts) do
    existing = Protection.held(protection, holder)
    existing_count = length(existing)

    existing_area =
      Enum.reduce(existing, 0, fn id, acc -> acc + Protection.area(protection.regions[id]) end)

    add_area = add_count * SovereigntyContract.unit_area_m2()

    default_max_count =
      if holder_kind == :guild, do: @default_guild_max_count, else: @default_character_max_units

    max_count = Keyword.get(opts, :max_count, default_max_count)
    max_area = Keyword.get(opts, :max_area_m2, @default_guild_max_area_m2)

    cond do
      existing_count + add_count > max_count -> {:error, :region_limit}
      existing_area + add_area > max_area -> {:error, :region_too_large}
      true -> :ok
    end
  end

  defp build_unit_regions_delta(state, actor, holder, holder_kind, units, authorizer) do
    seq = state.seq + 1
    cid = Map.get(actor, :cid)
    policy = Map.get(state, :claim_policy)

    units
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {{ux, uz}, ord}, {:ok, acc} ->
      {min_xz, max_xz} = SovereigntyContract.unit_bounds({ux, uz})

      region = %{
        holder: holder,
        min: min_xz,
        max: max_xz,
        unit: {ux, uz},
        created_seq: seq,
        created_by: cid
      }

      cond do
        (err = check_claim_policy(policy, actor, min_xz, max_xz, holder_kind)) != :ok ->
          {:halt, err}

        (err = check_claim_policy(authorizer, actor, min_xz, max_xz, holder_kind)) != :ok ->
          {:halt, err}

        Protection.overlaps?(state.protection, min_xz, max_xz) ->
          {:halt, {:error, :region_overlap}}

        region_occupied?(state, region, cid) ->
          {:halt, {:error, :region_occupied}}

        true ->
          {:cont, {:ok, Map.put(acc, {seq, ord}, region)}}
      end
    end)
  end

  defp resolve_release_unit_delta(protection, holder, units) do
    Enum.reduce_while(units, {:ok, %{}}, fn {ux, uz}, {:ok, acc} ->
      {{x0, z0} = min, max} = SovereigntyContract.unit_bounds({ux, uz})

      case Protection.region_at(protection, {x0, 0, z0}) do
        {_id, %{holder: ^holder, lifecycle: :frozen_grace}} ->
          {:halt, {:error, :protected_region_frozen}}

        {id, %{holder: ^holder, min: ^min, max: ^max}} ->
          {:cont, {:ok, Map.put(acc, id, nil)}}

        _ ->
          {:halt, {:error, :unit_not_owned}}
      end
    end)
  end

  # 世界级认领准入：支持 Sov-3 注入的 `ZoneGrid` 建地政策回调（`fun/4`）以及 F4 浮空岛静态 map 策略。
  defp check_claim_policy(nil, _actor, _min, _max, _holder_kind), do: :ok

  defp check_claim_policy(policy_fn, actor, min_xz, max_xz, holder_kind)
       when is_function(policy_fn, 4) do
    policy_fn.(actor, min_xz, max_xz, holder_kind)
  catch
    :exit, reason ->
      Logger.error("claim_policy_unavailable reason=#{inspect(reason)}")
      {:error, :claim_policy_unavailable}
  end

  defp check_claim_policy(policy, actor, {x0, z0}, {x1, z1}, _holder_kind) when is_map(policy) do
    req_guild = Map.get(policy, :required_guild_id)
    forbid_r = Map.get(policy, :forbidden_radius_m, 0)

    cond do
      is_integer(req_guild) and req_guild > 0 and Map.get(actor, :guild_id) != req_guild ->
        {:error, :guild_membership_required}

      is_integer(forbid_r) and forbid_r > 0 and
          SovereigntyContract.rect_intersects_disk?({x0, z0}, {x1, z1}, forbid_r) ->
        {:error, :claim_forbidden_zone}

      true ->
        :ok
    end
  end

  defp check_claim_policy_point(nil, _actor, _cell, _holder_kind), do: :ok

  defp check_claim_policy_point(policy, actor, {x, _y, z}, holder_kind),
    do: check_claim_policy(policy, actor, {x, z}, {x, z}, holder_kind)

  # 矩形内有别的角色花材料放下的格或他人建造的 Prefab 实例时不能认领；作者格与天然地形不算占用。
  def region_occupied?(state, region, cid) do
    inside = &Protection.contains?(region, &1)
    foreign = &(&1 != nil and &1 != cid)
    placer = fn id -> state.instances |> Map.get(id, %{}) |> Map.get(:placed_by) end

    Enum.any?(state.placed_by, fn {_, cells} ->
      Enum.any?(cells, fn {cell, by} -> foreign.(by) and inside.(cell) end)
    end) or
      Enum.any?(state.macro_owners, fn {cell, id} -> inside.(cell) and foreign.(placer.(id)) end) or
      Enum.any?(state.instances, fn {_, r} ->
        Map.has_key?(r, :fine) and foreign.(r.placed_by) and
          Enum.any?(VoxelRegion.World.Fine.macros(r), inside)
      end) or
      Enum.any?(state.refined, fn {cell, slots} ->
        inside.(cell) and Enum.any?(slots, fn {_, {_, id}} -> foreign.(placer.(id)) end)
      end)
  end

  # 区域增量独立成一笔事务；边界改变后热工作集（接触图、视线缓存）整体重建，边界两侧液体重新唤醒。
  def commit_protection(before, state, principal, delta) do
    next = %{state | seq: state.seq + 1, protection: Protection.apply(state.protection, delta)}
    rects = for {id, r} <- delta, r = r || before.protection.regions[id], do: r

    wet =
      for {cell, _} <- next.liquid_units,
          Enum.any?(rects, &Protection.contains?(&1, cell, 1)),
          do: cell

    next = next |> Thermal.rebuild_work() |> Liquids.wake_liquid(wet)
    txn = %{seq: next.seq, entries: [], coarse: [], protection: delta}

    case Log.append_log(before, next, txn, principal) do
      :ok ->
        :ets.insert(next.snapshot_ets, {:combat_protection, next.protection})
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], before)

        Logger.info(
          "voxel_protection seq=#{next.seq} changes=#{inspect(delta)} regions=#{map_size(next.protection.regions)}"
        )

        {:reply, {:ok, next.seq}, Liquids.schedule_liquid(next)}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  # ---- Sov-5：冻结宽限期、续租解冻、安全撤离盒计算与清理释放

  @doc """
  批量将命中指定矩形集合（如失守行政分区的 32 m 格列表）或指定区域 ID 的活跃玩家/公会保护区
  切入 `:frozen_grace` 冻结宽限期。

  铁律：系统保留区（`:reserved`）与中立公共行会飞地（`{:order, _}`）永不受主权易手冻结影响。
  """
  def freeze_regions(before, state, targets, opts \\ []) when is_list(targets) do
    grace_expires_at = Keyword.get(opts, :grace_expires_at)
    reason = Keyword.get(opts, :reason, :sovereignty_lost)

    replay = Keyword.get(opts, :recover, false)
    through_seq = Keyword.get(opts, :freeze_through_seq)

    # 区域 ID 首项为创建事务序号。老待办若没有失守序号，只能补已冻结记录。
    matched =
      for {{birth, _} = id, region} <- state.protection.regions,
          if(is_integer(through_seq), do: birth <= through_seq, else: not replay),
          freezable_holder?(region.holder),
          Map.get(region, :lifecycle, :active) != :frozen_grace,
          region_matches_targets?(id, region, targets) do
        updated =
          region
          |> Map.put(:lifecycle, :frozen_grace)
          |> Map.put(:grace_expires_at, grace_expires_at)
          |> Map.put(:freeze_reason, reason)

        {id, updated}
      end

    # 失守回放只补同一事发时间的既有冻结，不能延长旧宽限或重复写 World。
    recovered =
      if replay do
        for {{birth, _} = id,
             %{
               lifecycle: :frozen_grace,
               grace_expires_at: %DateTime{} = deadline,
               freeze_reason: ^reason
             } = r} <-
              state.protection.regions,
            is_nil(through_seq) or birth <= through_seq,
            DateTime.compare(deadline, grace_expires_at) == :eq,
            region_matches_targets?(id, r, targets),
            do: frozen_summary(id, r)
      else
        []
      end

    case matched do
      [] ->
        {:reply, {:ok, %{seq: state.seq, frozen_regions: recovered}}, state}

      entries ->
        delta = Map.new(entries)

        case commit_protection(before, state, :operator, delta) do
          {:reply, {:ok, seq}, next} ->
            summary = recovered ++ Enum.map(entries, fn {id, r} -> frozen_summary(id, r) end)

            {:reply, {:ok, %{seq: seq, frozen_regions: summary}}, next}

          other ->
            other
        end
    end
  end

  defp frozen_summary(id, region) do
    region
    |> Map.take([:holder, :min, :max, :grace_expires_at, :freeze_reason])
    |> Map.put(:region_id, id)
  end

  @doc "将处于 `:frozen_grace` 的保护区解冻恢复为 `:active`（用于新主权方续租或补缴欠费）。"
  def unfreeze_region(before, state, region_id) do
    case Map.fetch(state.protection.regions, region_id) do
      :error ->
        {:reply, {:error, :region_not_found}, state}

      {:ok, %{lifecycle: :frozen_grace} = region} ->
        restored = Map.drop(region, [:lifecycle, :grace_expires_at, :freeze_reason])

        case commit_protection(before, state, :operator, %{region_id => restored}) do
          {:reply, {:ok, seq}, next} ->
            {:reply, {:ok, %{seq: seq, region_id: region_id, holder: restored.holder}}, next}

          other ->
            other
        end

      {:ok, _region} ->
        {:reply, {:error, :region_not_frozen}, state}
    end
  end

  @doc "只读检查冻结保护区并计算其紧凑 3D 导出盒 `{{x0, y0, z0}, {x1, y1, z1}}`（供 `World.parcel_export/2` 打包 VXPL）。"
  def inspect_frozen_box(state, region_id, opts \\ []) do
    case Map.fetch(state.protection.regions, region_id) do
      :error ->
        {:reply, {:error, :region_not_found}, state}

      {:ok, %{lifecycle: :frozen_grace, min: {x0, z0}, max: {x1, z1}} = region} ->
        {y0, y1} =
          case Keyword.get(opts, :y_range) do
            {lo_y, hi_y} when is_integer(lo_y) and is_integer(hi_y) and lo_y < hi_y ->
              {lo_y, hi_y}

            _ ->
              infer_vertical_bounds(state, region)
          end

        box = {{x0, y0, z0}, {x1 + 1, y1, z1 + 1}}
        {:reply, {:ok, %{region_id: region_id, region: region, box: box}}, state}

      {:ok, _region} ->
        {:reply, {:error, :region_not_frozen}, state}
    end
  end

  @doc """
  在 VXPL 地块包已持久化入安全库后，清理冻结地块内的玩家建造内容还原自然基线，并释放保护区占用。
  """
  def release_frozen_region(state, region_id, box, opts \\ []) do
    case Map.fetch(state.protection.regions, region_id) do
      :error ->
        {:reply, {:error, :region_not_found}, state}

      {:ok, %{lifecycle: :frozen_grace} = region} ->
        clear? = Keyword.get(opts, :clear_to_baseline, true)

        with {:ok, cleared_state} <- maybe_clear_box_to_baseline(state, box, clear?),
             {:reply, {:ok, seq}, final_state} <-
               commit_protection(cleared_state, cleared_state, :operator, %{region_id => nil}) do
          {:reply, {:ok, %{seq: seq, region_id: region_id, holder: region.holder}}, final_state}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
          {:reply, {:error, reason}, next_state} -> {:reply, {:error, reason}, next_state}
        end

      {:ok, _region} ->
        {:reply, {:error, :region_not_frozen}, state}
    end
  end

  defp freezable_holder?({:character, _}), do: true
  defp freezable_holder?({:guild, _}), do: true
  defp freezable_holder?(_), do: false

  defp region_matches_targets?(id, region, targets) do
    Enum.any?(targets, fn
      {{tx0, tz0}, {tx1, tz1}} ->
        {rx0, rz0} = region.min
        {rx1, rz1} = region.max
        rx0 <= tx1 and tx0 <= rx1 and rz0 <= tz1 and tz0 <= rz1

      target_id ->
        target_id == id
    end)
  end

  defp infer_vertical_bounds(state, region) do
    inside? = &Protection.contains?(region, &1)

    overlay_ys =
      for {{0, {_, y, _} = cell}, _} <- state.overlay, inside?.(cell), do: y

    placed_ys =
      for {_, chunk_cells} <- state.placed_by,
          {{_, y, _} = cell, _} <- chunk_cells,
          inside?.(cell),
          do: y

    refined_ys =
      for {{_, y, _} = cell, _} <- state.refined, inside?.(cell), do: y

    owner_ys =
      for {{_, y, _} = cell, _} <- state.macro_owners, inside?.(cell), do: y

    liquid_ys =
      for {{_, y, _} = cell, _} <- state.liquid_units, inside?.(cell), do: y

    attach_ys =
      for {slot, _} <- state.attachments,
          {_, y, _} = cell <- Attachments.macros([slot]),
          inside?.(cell),
          do: y

    case overlay_ys ++ placed_ys ++ refined_ys ++ owner_ys ++ liquid_ys ++ attach_ys do
      [] -> {0, 1}
      ys -> {Enum.min(ys), Enum.max(ys) + 1}
    end
  end

  defp maybe_clear_box_to_baseline(state, _box, false), do: {:ok, state}
  defp maybe_clear_box_to_baseline(state, nil, true), do: {:ok, state}

  defp maybe_clear_box_to_baseline(state, {{x0, y0, z0}, {x1, y1, z1}}, true) do
    inside? = fn {x, y, z} -> x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1 end

    if Enum.any?(state.instances, fn {_, r} ->
         Map.has_key?(r, :fine) and Enum.any?(VoxelRegion.World.Fine.macros(r), inside?)
       end) do
      {:error, :fine_unsupported}
    else
      clear_ordinary_box(state, inside?)
    end
  end

  defp clear_ordinary_box(state, inside?) do
    # 收集盒内所有存在非基线改动的宏格与整棵实例树
    refined_cells = for {cell, _} <- state.refined, inside?.(cell), do: cell
    owner_cells = for {cell, _} <- state.macro_owners, inside?.(cell), do: cell
    overlay_cells = for {{0, cell}, _} <- state.overlay, inside?.(cell), do: cell
    liquid_cells = for {cell, _} <- state.liquid_units, inside?.(cell), do: cell

    placed_cells =
      for {_, chunk_cells} <- state.placed_by,
          {cell, _} <- chunk_cells,
          inside?.(cell),
          do: cell

    attach_slots =
      for {slot, _} <- state.attachments,
          Enum.any?(Attachments.macros([slot]), inside?),
          do: slot

    attach_cells = Attachments.macros(attach_slots)

    instance_owners =
      for(
        cell <- refined_cells,
        {_, {_, owner}} <- RefinedSlots.to_map(state.refined[cell]),
        do: owner
      ) ++
        for(cell <- owner_cells, do: state.macro_owners[cell])

    roots =
      for id <- MmoContracts.Voxel.Refined.ancestors(state.instances, Enum.uniq(instance_owners)),
          Map.get(state.instances[id], :parent_id, {0, 0}) == {0, 0},
          do: id

    removed_ids =
      Enum.reduce(roots, MapSet.new(), fn root, acc ->
        MapSet.union(acc, Prefabs.subtree_ids(state, root))
      end)

    subtree_cells = Prefabs.subtree_cells(state, removed_ids)

    dirty_cells =
      Enum.uniq(
        overlay_cells ++
          placed_cells ++
          refined_cells ++
          owner_cells ++
          liquid_cells ++
          attach_cells ++
          subtree_cells
      )

    if dirty_cells == [] and MapSet.size(removed_ids) == 0 and attach_slots == [] do
      {:ok, state}
    else
      before = state
      next = Prefabs.clear_subtree(state, removed_ids, subtree_cells)
      next = drop_attachments(next, attach_slots)
      next = Edits.ensure_sources(next, dirty_cells)

      next =
        Enum.reduce(dirty_cells, next, fn cell, s ->
          {baseline, s} = natural_baseline_value(s, cell)

          s =
            %{
              (s
               |> put_refined(cell, %{})
               |> put_macro_owner(cell, nil)
               |> put_liquid(%{cell => 0}))
              | placed_by: chunk_delete(s.placed_by, cell)
            }

          Edits.put_overlay(s, 0, cell, baseline)
        end)

      case Prefabs.prefab_reply(before, next, :operator, dirty_cells, %{}) do
        {:reply, {:ok, _seq}, committed} -> {:ok, committed}
        {:reply, {:error, reason}, _} -> {:error, reason}
      end
    end
  end

  defp natural_baseline_value(state, cell) do
    region = region_of(cell)

    case decoded(state, 0, region) do
      {:ok, payload, next_state} ->
        {MmoContracts.Voxel.Payload.value(
           payload,
           MmoContracts.Voxel.Payload.local(region, cell)
         ), next_state}

      {:error, :missing, next_state} ->
        {{0, MmoContracts.Voxel.Skins.uniform(0)}, next_state}

      {:error, _reason, next_state} ->
        {{0, MmoContracts.Voxel.Skins.uniform(0)}, next_state}
    end
  end
end
