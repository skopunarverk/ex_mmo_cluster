defmodule VoxelRegion.World.Closure do
  @moduledoc """
  全局系统功能（M2b 读取闭包，`m2b-on-demand-pages.md` §2.2）：World 入口裁决前要驻留的页。

  `needs(state, message)` 只按当前状态与消息求“种子”——区域键（`{level, region}`，装页时各扩同级 26 邻页）与只带 id 的身份；
  整棵实例树由装页接纳（`Pages.adopt/4`）按驻留闭合补齐，不在这里展开。返回 `:none`（不读页）、`:all`（读整表的维护入口）
  或 `{keys, ids}`。键沿用各入口既有的预备键（`edit_keys`、`tool_regions`、`intent_keys`、prefab 足迹、窗口盒），只是改在 World 内求，
  这样接纳时按当前状态重算即是父稿 P4 的“按依赖版本复核”；P1仅按仍有owner的需求保留驻留。
  """
  alias VoxelRegion.{Attachments, CollisionSource, Damage, ShardBounds}
  alias VoxelRegion.World.{Casting, Edits, Pages, Prefabs, Tools}
  import VoxelRegion.World.Canonical, only: [region_of: 1]

  @doc "开发期登记的 World 消息形状，区分页需求与显式无页；原子长度为 0，任务引用为 `:reference`。"
  def registered_entries do
    page = [
      {:launch_meteor, 2},
      {:halo_projectile_prepare, 5},
      {:halo_projectile_border, 2},
      {:movable_due, 2},
      {:movable_part_intent, 4},
      {:mechanism_tick, 2},
      {:prepare, 2},
      {:adopt_liquid, 2},
      {:adopt_liquid, 3},
      {:prepare_intent, 2},
      {:prepared_intent, 4},
      {:with_character_ctx, 4},
      {:publish_properties, 2},
      {:publish_parameters, 3},
      {:thermal_experiment, 2},
      {:sight_snapshot, 3},
      {:material_snapshot, 3},
      {:material_snapshot, 4},
      {:simulation_snapshot, 3},
      {:liquid_experiment, 2},
      {:remote_surface_query, 3},
      {:spell_intent, 3},
      {:body_tool, 4},
      {:gm, 4},
      {:gm, 5},
      {:parcel_export, 2},
      {:release_frozen_region, 4},
      {:parcel_install, 5},
      {:parcel_install, 6},
      {:beacon_install, 3},
      {:service_anchor_install, 3},
      {:service_anchor_directory, 0},
      {:service_anchor_directory, 2},
      {:beacon_check_source, 3},
      {:beacon_check_destination, 4},
      {:footing_at, 3},
      {:clear_airway, 5},
      {:liquid_fill, 7},
      {:apply_liquid_cells, 3},
      {:blueprint_action_intent, 3},
      {:production_intent, 3},
      {:attachment_intent, 3},
      {:tool_intent, 3},
      {:wild_impact, 4},
      {:instance_cells, 2},
      {:gm_prepare, 3},
      {:replacement_cells, 3},
      {:place_prefab, 5},
      {:prefab_intent, 5},
      {:city_unit_intent, 5},
      {:remove_prefab, 2},
      {:replace_prefab, 3},
      {:serve_item, 4},
      {:place_core, 4},
      {:apply_edit, 4},
      {:canonical_snapshot, 5},
      {:canonical_snapshot, 6},
      {:canonical_snapshot, 7},
      {:apply_edits, 3},
      {:reference, 2},
      {:body_contact, 4},
      {:body_death, 3},
      {:quote_cast, 4},
      {:prepare_cast, 5},
      {:volley_step_ready, 4},
      {:authorize_cast, 4},
      {:check_cast, 4},
      {:prepare_beacon, 4},
      {:commit_beacon, 4},
      {:burst_shockwave_candidates, 8},
      {:liquid_commit, 0},
      {:thermal_commit, 0},
      {:prospect, 3},
      {:prepare_sort, 4},
      {:commit_sort, 4},
      {:prepare_craft, 4},
      {:start_forge, 4},
      {:claim_craft, 3},
      {:commit_craft, 4},
      {:craft_item, 3},
      {:check_craft_station, 3},
      {:channel_prepare, 4},
      {:channel_commit, 4}
    ]

    none = [
      {:page_need, 4},
      {:page_need, 5},
      {:page_stage, 5},
      {:page_commit, 2},
      {:page_yield, 3},
      {:page_adopt, 4},
      {:page_resident_all, 0},
      {:content_version, 0},
      {:seq, 0},
      {:world_profile, 0},
      {:simulation_windows, 0},
      {:simulation_windows, 2},
      {:interactions_since, 2},
      {:admission_status, 0},
      {:retry_simulation_io, 0},
      {:liquid_activity, 0},
      {:source, 0},
      {:author_regions, 2},
      {:claim_guild_region, 5},
      {:claim_units, 5},
      {:release_units, 4},
      {:freeze_protection_regions, 3},
      {:unfreeze_protection_region, 2},
      {:inspect_frozen_box, 3},
      {:magic_digest, 0},
      {:validate_spell_program, 3},
      {:caster_state, 2},
      {:send_caster_state, 4},
      {:tool_range, 2},
      {:tool_definition, 2},
      {:material_balances, 2},
      {:production_options, 2},
      {:protected_cells, 3},
      {:material_supply, 4},
      {:beacon_directory, 2},
      {:publish_prefabs, 2},
      {:prefab_catalog, 0},
      {:mechanism_intent, 3},
      {:movable_window, 5},
      {:mechanism_window, 4},
      {:mechanism_accounting, 0},
      {:mechanism_supply, 4},
      {:mechanism_snapshot, 0},
      {:published_prefab_metadata, 0},
      {:property_catalog_bytes, 0},
      {:material_catalog, 0},
      {:parcel_prepare, 2},
      {:prefab_request, 2},
      {:prefab_inputs, 3},
      {:prefab_loaded, 4},
      {:prefab_ready, 3},
      {:prefab_known, 3},
      {:publish_prefab, 4},
      {:admit_island_seam, 0},
      {:stats, 0},
      {:residency_status, 0},
      {:maintain_residency, 0},
      {:subscribe, 5},
      {:entries_after, 2},
      {:canonical_deltas_after, 2},
      {:window_payloads, 3},
      {:window_finished, 4},
      {:window_geometry, 3},
      {:serve_cached, 3},
      {:serve_result, 6},
      {:compact, 0},
      {:export_file_snapshot, 2},
      {:timeout, 3},
      {:projectile_tick, 0},
      {:burst_shockwave_result, 5},
      {:thermal_tick, 0},
      {:thermal_tick, 2},
      {:input_continue, 0},
      {:retry_death_drop, 2},
      {:liquid_tick, 2},
      {:body_detach, 4},
      {:body_coherence, 5},
      {:body_coherence, 6},
      {:caster_presence, 4},
      {:caster_map_entry, 5},
      {:unsubscribe_canonical, 4},
      {:food_receipt_ack, 3},
      {:structure_contact_load, 4},
      {:cancel_cast, 4},
      {:cancel_forge, 2},
      {:volley_moved, 4},
      {:volley_dead, 5},
      {:volley_disconnected, 5},
      {:volley_step, 3},
      {:volley_pose_reply, 4},
      {:volley_pose_timeout, 3},
      {:thermal_step, 2},
      {:DOWN, 5},
      {:simulation_windows, 4},
      {:city_unit_receipts, 3},
      {:enclave_truce?, 3},
      {:protection_holder, 2},
      {:item_balances, 2},
      {:prefab_license_owner, 2},
      {:prefab_closure, 2},
      {:inspect_consumable, 3},
      {:consume_item, 5},
      {:equipment_state, 3},
      {:equipment_change, 3},
      {:set_prefab_license, 5},
      {:prefab_license_status, 3},
      {:shard_info, 0},
      {:register_halo_peer, 3},
      {:halo_heat_flux, 5},
      {:halo_liquid_transfer_send, 7},
      {:halo_projectile_down, 5},
      {:halo_projectile_query, 2},
      {:halo_projectile_decision, 3},
      {:halo_projectile_abort, 2},
      {:halo_projectile_ack, 3},
      {:halo_projectile_confirm, 3},
      {:halo_projectile_retire, 3},
      {:halo_liquid_state, 2},
      {:halo_region_update, 4},
      {:halo_liquid_transfer, 8},
      {:halo_liquid_ack, 3},
      {:halo_projectile_commit, 2}
    ]

    %{page: page, none: none}
  end

  @doc "消息的读取闭包种子：`:none`、`:all` 或 `{扩 26 邻页的区域键, 只装本页的区域键, 身份}`。"
  def needs(state, message) do
    case seeds(state, message) do
      {keys, ids} -> {keys, [], ids}
      other -> other
    end
  end

  @doc "预备区域所需页键：只读自身层级；若有限液体首次接纳发现真实待提交水源，由 `Liquids.adopt_liquid_regions/2` 经既有动态缺页挂闸补齐 L1–L5 粗层祖页。"
  def prepare_keys(_state, keys), do: keys

  # 读整张属性 / 热表的维护入口（目录与参数发布、热实验）：装全部有行的页（父稿 P7 允许 O(范围)）。
  defp seeds(_state, {tag, _}) when tag in [:publish_properties, :thermal_experiment], do: :all
  defp seeds(_state, {:publish_parameters, _, _}), do: :all

  # 预备之后的有限液体接纳（`adopt_liquid_regions`）只先读 L0 区域及其邻页；确有待接纳水源时再动态挂闸补齐粗层祖页。
  defp seeds(state, {:prepare, keys}), do: {prepare_keys(state, keys), []}

  defp seeds(state, {:adopt_liquid, _token, regions}), do: seeds(state, {:adopt_liquid, regions})

  defp seeds(state, {:adopt_liquid, regions}) do
    if VoxelRegion.World.Liquids.liquid_enabled?(state) and
         Enum.any?(regions, &VoxelRegion.World.Liquids.may_adopt_region?(state, &1)),
       do: {Enum.map(regions, &{0, &1}), []},
       else: :none
  end

  defp seeds(state, {:with_character_ctx, _cid, _ctx, inner}), do: seeds(state, inner)

  defp seeds(state, {:prepare_intent, {:with_character_ctx, _cid, _ctx, inner}}),
    do: intent(state, inner)

  defp seeds(state, {:prepare_intent, message}), do: intent(state, message)
  defp seeds(_state, {:prepared_intent, needs, _message, _decoded}), do: needs

  defp seeds(_state, {:serve_item, _token, _version, %{level: level, region: region}}),
    do: {[{level, region}], []}

  defp seeds(_state, {:canonical_snapshot, box, _pid, _request, _chunks}), do: box(box)
  defp seeds(_state, {:canonical_snapshot, box, _pid, _request, _chunks, _token}), do: box(box)

  defp seeds(_state, {:canonical_snapshot, box, _pid, _request, _chunks, _opts, _token}),
    do: box(box)

  defp seeds(state, {:place_core, principal, coord, material}),
    do: seeds(state, {:apply_edit, principal, coord, material})

  defp seeds(_state, {:apply_edit, _principal, coord, _material}),
    do: {Edits.edit_keys([coord]), []}

  defp seeds(_state, {:apply_edits, _principal, edits}),
    do: {Edits.edit_keys(Enum.map(edits, &elem(&1, 0))), []}

  defp seeds(_state, {:liquid_experiment, edits}),
    do: {Edits.edit_keys(Enum.map(edits, &elem(&1, 0))), []}

  defp seeds(_state, {:liquid_fill, _cid, _key, _material, seed, _level, _max}),
    do: {Edits.edit_keys([seed]), []}

  defp seeds(_state, {:apply_liquid_cells, cell_modes, _material}),
    do: {Edits.edit_keys(Enum.map(cell_modes, &elem(&1, 0))), []}

  defp seeds(state, :liquid_commit) do
    {:ok, needs} = VoxelRegion.World.Liquids.residency_dependencies(state)
    needs
  end

  # 显式热步与液体步同为已到达的物理输入：步前读取集即热 owner 的唯一种子投影（含祖页），缺页挂闸后重放。
  defp seeds(state, :thermal_commit), do: {VoxelRegion.World.Thermal.seed_keys(state), []}

  # 只读快照不物化区域载荷（不读 ring）：只要盒 / 格 / 射线范围内的页本身。
  defp seeds(_state, {:material_snapshot, _characters, cells}), do: exact(cells(cells))
  defp seeds(_state, {:material_snapshot, _characters, cells, _detail}), do: exact(cells(cells))
  defp seeds(_state, {:simulation_snapshot, _characters, box}), do: exact(box(box))

  defp seeds(_state, {:sight_snapshot, origin, rays}) do
    keys =
      for {dir, range} <- rays,
          r <- Damage.ray_regions(origin, dir, range),
          uniq: true,
          do: {0, r}

    {[], keys, []}
  end

  defp seeds(state, {:tool_intent, _actor, _request} = message), do: intent(state, message)
  defp seeds(state, {:blueprint_action_intent, _, _} = message), do: intent(state, message)
  defp seeds(state, {:production_intent, _actor, _request} = message), do: intent(state, message)

  defp seeds(state, {:attachment_intent, actor, request}) do
    cells =
      Attachments.macros(
        Attachments.footprint(request.kind, request.axis, request.anchor, request.size)
      )

    case Tools.tool_range(state, request.tool_id) do
      range when is_number(range) ->
        {Tools.tool_regions(actor, range) ++ Edits.edit_keys(cells), []}

      _ ->
        {Edits.edit_keys(cells), []}
    end
  end

  defp seeds(_state, {:body_tool, actor, _request, distance}),
    do: {Tools.tool_regions(actor, distance), []}

  defp seeds(
         _state,
         {:burst_shockwave_candidates, _id, burst, _caster_cid, _scope, _mech_budget_mj,
          _shield_obstacles, _candidates}
       ),
       do: {Pages.with_ancestors(Tools.tool_regions(%{eye: burst.center}, burst.radius_m)), []}

  defp seeds(state, {:remote_surface_query, actor, request}) do
    {[], ray_keys(state, actor.eye, request.direction, state.magic.infowave.max_range_m), []}
  end

  defp seeds(state, {:spell_intent, actor, request}), do: magic(state, actor, request)

  defp seeds(state, {:place_prefab, _id, anchor, orientation, geometry}),
    do: definition(state, geometry, anchor, orientation)

  defp seeds(state, {:prefab_intent, actor, :voxel_prefab_place_v1, r, geometry}),
    do: with_footing(definition(state, geometry, r.anchor, r.orientation), geometry, actor)

  defp seeds(state, {:prefab_intent, _actor, :voxel_prefab_remove_v1, r, _geometry}),
    do: tree(state, r.instance_id)

  defp seeds(state, {:prefab_intent, actor, :voxel_prefab_replace_v1, r, geometry}),
    do: with_footing(replacement(state, r.instance_id, geometry), geometry, actor)

  defp seeds(
         state,
         {:city_unit_intent, _actor, _key,
          %{kind: :prefab, anchor_micro: anchor, orientation: orientation}, geometry}
       ),
       do: definition(state, geometry, anchor, orientation)

  defp seeds(_state, {:city_unit_intent, _actor, _key, %{kind: :edits, edits: edits}, _geometry}),
    do: {Edits.edit_keys(Enum.map(edits, &elem(&1, 0))), []}

  defp seeds(_state, {:city_unit_intent, _actor, _key, _unit, _geometry}), do: :none

  defp seeds(state, {:prospect, _cid, feet}) do
    case VoxelRegion.World.Items.prospect_area(state, feet) do
      {:ok, origin, r} ->
        {[], VoxelRegion.World.Items.sphere_region_keys(origin, r), []}

      {:error, _} ->
        :none
    end
  end

  defp seeds(state, {:prepare_craft, _, actor, req}), do: seeds(state, {:craft_item, actor, req})
  defp seeds(state, {:start_forge, _, actor, req}), do: seeds(state, {:craft_item, actor, req})
  defp seeds(state, {:claim_craft, actor, req}), do: seeds(state, {:craft_item, actor, req})
  defp seeds(state, {:commit_craft, _, actor, req}), do: seeds(state, {:craft_item, actor, req})

  defp seeds(_, {:prepare_sort, _, _, req}), do: sort_seeds(req)
  defp seeds(_, {:commit_sort, _, _, req}), do: sort_seeds(req)

  defp seeds(state, {:channel_prepare, :sort, actor, req}),
    do: seeds(state, {:prepare_sort, nil, actor, req})

  defp seeds(state, {:channel_commit, :sort, actor, req}),
    do: seeds(state, {:commit_sort, nil, actor, req})

  defp seeds(state, {:channel_prepare, :beacon, actor, req}),
    do: seeds(state, {:prepare_beacon, nil, actor, req})

  defp seeds(state, {:channel_commit, :beacon, actor, req}),
    do: seeds(state, {:commit_beacon, nil, actor, req})

  defp seeds(_state, {:check_craft_station, _actor, %{station_coord: {_, _, _} = coord}}),
    do: {[{0, region_of(coord)}], []}

  defp seeds(_state, {:check_craft_station, _actor, _request}), do: :none

  defp seeds(_state, {:craft_item, _actor, %{station_coord: {_, _, _} = coord}}),
    do: {[{0, region_of(coord)}], []}

  defp seeds(_state, {:craft_item, _actor, _request}), do: :none

  defp seeds(state, {:remove_prefab, id}), do: tree(state, id)
  defp seeds(state, {:replace_prefab, id, definition}), do: replacement(state, id, definition)
  defp seeds(state, {:instance_cells, id}), do: tree(state, id)

  defp seeds(state, {:gm_prepare, key, args}) do
    with :ready <- VoxelRegion.World.Gm.preflight(state, key),
         {:ok, id} <- VoxelRegion.World.Gm.move_reference(args),
         do: tree(state, id),
         else: (_ -> :none)
  end

  defp seeds(state, {:replacement_cells, id, definition}), do: replacement(state, id, definition)

  defp seeds(state, {:gm, _key, :move_instance, args, geometry}) do
    {keys, ids} = tree(state, args.instance)

    case definition(state, geometry, args.anchor, args.orientation) do
      {more, _} -> {keys ++ more, ids}
      :none -> {keys, ids}
    end
  end

  defp seeds(_state, {:gm, _key, op, args}) do
    case op do
      op when op in [:clear, :fill] ->
        {Edits.edit_keys(VoxelRegion.World.Gm.macros(args)), []}

      :liquid_fill ->
        {Edits.edit_keys([args.seed]), []}

      :drain ->
        box_macros(args.box)

      :recolor ->
        case VoxelRegion.World.Gm.recolor_cells(args) do
          {:ok, cells} -> {Edits.edit_keys(cells), []}
          {:error, _} -> :none
        end

      _ ->
        :none
    end
  end

  defp seeds(_state, {:parcel_export, box}), do: box_macros(box)

  defp seeds(_state, {:release_frozen_region, _region_id, box, _opts}) when is_tuple(box),
    do: box_macros(box)

  defp seeds(_state, {:release_frozen_region, _region_id, _box, _opts}), do: :none

  defp seeds(_state, {:parcel_install, _key, %{box: {lo, hi}}, delta, _definitions}),
    do: box_macros({shift(lo, delta), shift(hi, delta)})

  defp seeds(_state, {:parcel_install, _key, %{box: {lo, hi}}, delta, _definitions, _opts}),
    do: box_macros({shift(lo, delta), shift(hi, delta)})

  defp seeds(state, {:beacon_install, _key, %{core: core}}), do: micro(state, [core])

  defp seeds(state, {:service_anchor_directory, _pid}),
    do: seeds(state, :service_anchor_directory)

  defp seeds(state, :service_anchor_directory),
    do: service_anchor_seeds(state, Map.keys(state.service_anchors))

  defp seeds(state, {:service_anchor_install, _key, %{core: {x, y, z} = core}})
       when is_integer(x) and is_integer(y) and is_integer(z), do: micro(state, [core])

  defp seeds(state, {:beacon_check_source, _actor, id}), do: beacons(state, [id])
  defp seeds(state, {:beacon_check_destination, _cid, id, _opts}), do: beacons(state, [id])

  defp seeds(_state, {:footing_at, _actor, {fx, fy, fz}}) do
    {[], [{0, region_of({floor(fx), floor(fy + 0.5) - 1, floor(fz)})}], []}
  end

  defp seeds(state, {:clear_airway, key, island, step, opts}),
    do: VoxelRegion.World.AirwayClearance.closure_seeds(state, key, island, step, opts)

  # 异步消息（Player / Scene 发来，经 handle_info）。
  defp seeds(state, {:prepare_cast, _key, actor, %{action: 1} = request, _from}),
    do: magic(state, actor, request)

  defp seeds(state, {:quote_cast, actor, request, _from}), do: magic(state, actor, request)

  defp seeds(state, {:prepare_beacon, _key, _actor, %{from: from, to: to}}),
    do: beacons(state, [from, to])

  defp seeds(state, {:commit_beacon, _key, _actor, %{to: to}}), do: beacons(state, [to])

  defp seeds(_state, {:body_contact, _cid, _pid, %{feet: feet}}),
    do: {[{0, region_of(meters(feet))}], []}

  defp seeds(_state, {:body_death, _cid, feet}), do: {Edits.edit_keys([meters(feet)]), []}

  defp seeds(_state, {:wild_impact, _mob_id, macro_cell, _impact}),
    do: {Edits.edit_keys([macro_cell]), []}

  # 已取消 / 已结算的旧授权在入口是空操作，不读页；否则前摇取消后施法区域已退休，旧授权会白白起一个冷装页任务。
  # 同序排队先于闭包（`PageLoad.held?/2`），挂起中的准备之后到达的授权仍排在其后，不会因这里返回 :none 越过它。
  defp seeds(state, {:volley_step_ready, cid, token, pose}) do
    case VoxelRegion.World.Volley.next(state, cid, {token, pose}) do
      %{pending: %{actor: actor} = pending, effect: effect, quote: quote, domain_m: domain} ->
        flight = Casting.volley_flight_keys(state, pending, effect, quote)
        {[], Enum.uniq(local_regions(state, actor, domain) ++ flight), []}

      _ ->
        :none
    end
  end

  defp seeds(state, {:authorize_cast, key, actor, request}),
    do: pending_cast(state, key, actor, request)

  defp seeds(state, {:check_cast, key, actor, request}),
    do: pending_cast(state, key, actor, request)

  defp seeds(state, {:launch_meteor, launch}),
    do: {[], VoxelRegion.World.Projectiles.preheat(state.shard_bounds, launch), []}

  defp seeds(state, {:halo_projectile_border, cells}) do
    keys =
      for c <- cells,
          ShardBounds.owns_cell?(state.shard_bounds, c),
          uniq: true,
          do: {0, region_of(c)}

    {[], keys, []}
  end

  defp seeds(state, {:halo_projectile_prepare, key, _, cell, entry}) do
    if ShardBounds.owns_cell?(state.shard_bounds, cell) and
         not VoxelRegion.World.Halo.prepared?(state, key) do
      {_, front} = Map.get(entry, :border, {nil, []})
      seeds(state, {:halo_projectile_border, [cell | Enum.map(front, &elem(&1, 2))]})
    else
      :none
    end
  end

  # 只有可能破坏地形的实体弦段需要扩邻页和祖页。
  defp seeds(%{projectile_task: %Task{ref: ref}} = state, {ref, results}) do
    {impact, reads} = VoxelRegion.World.Projectiles.result_pages(state, results)
    {Pages.with_ancestors(impact), reads, []}
  end

  defp seeds(state, {:movable_part_intent, _, r, _}),
    do: VoxelRegion.World.MovableParts.needs(state, {r.parent_id, r.child_slot})

  defp seeds(state, {:movable_due, seq}), do: VoxelRegion.World.MovableParts.due_needs(state, seq)

  defp seeds(state, {:mechanism_tick, _}) do
    {_, keys, ids} = VoxelRegion.World.Mechanisms.dependencies(state)
    {[], keys, ids}
  end

  defp seeds(_state, _message), do: :none

  defp sort_seeds(%{sluice_coord: coord}),
    do: exact(cells([coord | VoxelRegion.Thermal.neighbors(coord)]))

  defp sort_seeds(_), do: :none

  defp exact({keys, ids}), do: {[], keys, ids}

  @doc "准备与裁决期间始终持有作业实例的整树，坐标页不能代替实例身份。"
  def intent_ids({:blueprint_action_intent, _, request}), do: [request.instance_id]
  def intent_ids(_), do: []

  defp intent(state, message) do
    ids = intent_ids(message)

    if Enum.all?(ids, &Pages.tree_complete?(state, &1)) do
      case Tools.intent_keys(state, message) do
        {:ok, keys} -> {keys, ids}
        _ -> :none
      end
    else
      {[], ids}
    end
  end

  # 出手会建成结构并做弹道预测：施法域之外再加飞行走廊（魔法 v2 切片 5b：投掷结构没有射程终点，走廊长度由报价推导，
  # `Casting.flight_keys/4`）。走廊之后的飞行由 `World.Projectiles` 的页闸按段装入，不在这里装。
  defp pending_cast(state, key, actor, request) do
    case Casting.authorized_pending(state, key, actor) do
      nil -> :none
      pending -> release_keys(state, Casting.refresh_pending(pending, actor, request))
    end
  end

  # 与结算共用刷新后的角色与起手方向，独立弹道和感知读集保留各自的空间契约。
  defp release_keys(state, %{actor: actor, request: request} = pending) do
    keys = cast_keys(state, pending)
    flight = Casting.flight_keys(state, pending, actor, request)
    path = Map.get_lazy(actor, :cast_path, fn -> Casting.frozen_path(state, pending, actor) end)
    reads = keys ++ path.keys ++ flight ++ Casting.sense_keys(pending, actor)
    {[], Enum.uniq(reads), []}
  end

  @doc "前摇驻留和复验复用起手已解码程序。"
  def cast_keys(state, %{actor: actor, request: request, program: program}),
    do: magic_regions(state, actor, request.direction, Casting.aim_range(state.magic, program))

  defp magic(%{magic: nil}, _, _), do: :none

  defp magic(state, actor, request) do
    range = Casting.aim_range(state.magic, request)
    {[], Enum.uniq(magic_regions(state, actor, request.direction, range)), []}
  end

  defp ray_keys(state, eye, direction, range) do
    bounds = Map.get(state, :shard_bounds)

    Damage.ray_seam_regions(eye, direction, range, &ShardBounds.owns_l0_region?(bounds, &1))
    |> Enum.map(&{0, &1})
  end

  defp magic_regions(state, actor, direction, range) do
    eyes =
      case Map.get(actor, :aim_eyes) do
        list when is_list(list) and list != [] -> Enum.uniq([actor.eye | list])
        _ -> [actor.eye]
      end

    rays = Enum.flat_map(eyes, &ray_keys(state, &1, direction, range))

    local_regions(state, actor, state.magic.limits.local_domain_m) ++ rays
  end

  defp local_regions(state, actor, domain) do
    foot_keys =
      case Map.get(actor, :feet) do
        {fx, fy, fz} ->
          [
            {0, region_of({floor(fx), floor(fy), floor(fz)})},
            {0, region_of({floor(fx), floor(fy + 0.5) - 1, floor(fz)})}
          ]

        _ ->
          []
      end

    bounds = Map.get(state, :shard_bounds)
    local = Tools.tool_regions(actor, domain) ++ foot_keys
    Enum.filter(local, fn {0, r} -> ShardBounds.owns_l0_region?(bounds, r) end)
  end

  defp box(box), do: {Enum.map(CollisionSource.regions(box), &{0, &1}), []}
  defp cells(cells), do: {Enum.uniq(Enum.map(cells, &{0, region_of(&1)})), []}

  # 半开宏格盒的全部各级区域（地块导出 / 安装、排水）。
  defp box_macros({{x0, y0, z0}, {x1, y1, z1}}) do
    corners = for x <- [x0, x1 - 1], y <- [y0, y1 - 1], z <- [z0, z1 - 1], do: {x, y, z}
    keys = Edits.edit_keys(corners)

    full =
      for level <- 0..5,
          regions = Enum.filter(keys, &(elem(&1, 0) == level)) |> Enum.map(&elem(&1, 1)),
          {lx, ly, lz} = Enum.min(regions),
          {hx, hy, hz} = Enum.max(regions),
          x <- lx..hx,
          y <- ly..hy,
          z <- lz..hz,
          do: {level, {x, y, z}}

    {full, []}
  end

  defp shift({x, y, z}, {dx, dy, dz}), do: {x + dx, y + dy, z + dz}

  # 固定热术的建构废热与普通施法一样落在角色脚下。
  defp with_footing(
         {keys, ids},
         %{definition: %{mechanism: %{mounts: [%{program: {:thermal, _}}]}}},
         %{feet: feet}
       ),
       do: {Edits.edit_keys([meters(feet)]) ++ keys, ids}

  defp with_footing(seeds, _geometry, _actor), do: seeds

  defp definition(_state, geometry, anchor, orientation) do
    case Prefabs.definition_cells(geometry, anchor, orientation) do
      {:ok, _cells, macros} -> {Edits.edit_keys(macros), []}
      _ -> :none
    end
  end

  # 按 id 的入口：内存里有就取整树的格（树已驻留闭合），否则交装页查定位表（父稿 P1 身份定位表）。
  defp tree(state, id) do
    if Pages.tree_complete?(state, id),
      do: {Edits.edit_keys(Prefabs.owner_cells(state, id)), []},
      else: {[], [id]}
  end

  defp replacement(state, id, definition) do
    case Map.fetch(state.instances, id) do
      {:ok, instance} ->
        {keys, _} = tree(state, id)

        case definition(state, definition, instance.anchor, instance.orientation) do
          {more, _} -> {keys ++ more, []}
          :none -> {keys, []}
        end

      :error ->
        {[], [id]}
    end
  end

  defp beacons(state, ids), do: beacon_seeds(state, ids)

  @doc "信标核心的精确读取闭包种子 `{[], exact_l0_keys, []}`：只读核心所在 L0 页（含所属实例整树），不扩 26 邻页或 L1–L5 粗层。"
  def beacon_seeds(state, ids) do
    cores = for id <- ids, {:ok, beacon} <- [Map.fetch(state.beacons, id)], do: beacon.core
    micro(state, cores)
  end

  @doc "用锚点微格生成精确 L0 页种子，交给 Pages 扩展整件预制件的依赖，不扩 26 邻页或粗层。"
  def service_anchor_seeds(state, ids) do
    micro(state, for(id <- ids, do: Map.fetch!(state.service_anchors, id).core))
  end

  defp micro(_state, points) do
    exact =
      points
      |> Enum.map(&{0, region_of(elem(VoxelRegion.Prefab.macro_slot(&1), 0))})
      |> Enum.uniq()

    {[], exact, []}
  end

  defp meters({x, y, z}), do: {floor(x), floor(y), floor(z)}
end
