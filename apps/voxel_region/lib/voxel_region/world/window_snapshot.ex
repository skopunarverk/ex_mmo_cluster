defmodule VoxelRegion.World.WindowSnapshot do
  alias VoxelRegion.RefinedSlots

  @moduledoc """
  全局系统功能：窗口观察切点的只读输入。World 冻结引用后经受保护 ETS 表一次性交接给发送进程，
  发送进程在自己的堆里重建派生索引并调用既有观察算法。不改变输入或快照语义，
  不捕获日志、模拟工作态或其他窗口的几何；跨窗整件保留完整微格／附件槽。
  """
  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{CollisionSource, Prefab}
  alias VoxelRegion.World.{Canonical, Observation, Payloads}

  # 256 条一批兼顾单次运输峰值（满足 flat_size 上界）并把跨进程同步往返次数缩减为原 1/4。
  @batch 256

  @doc "在 World 内保留本窗口整件的原输入引用；不跨进程运输，不以世界总 seq 代替几何依赖。"
  def geometry_inputs(%{properties: nil}, _box), do: %{}

  def geometry_inputs(state, box) do
    for owner <- Canonical.refined_owners_in_regions(state, CollisionSource.regions(box)),
        into: %{},
        do: {owner, Observation.component_inputs(state, owner)}
  end

  @doc "异步结果只在该整件几何与目录未改变时回填既有缓存；其他世界提交不废弃它。"
  def accept_geometry(state, inputs, rows) do
    current =
      Enum.filter(rows, fn {owner, _} ->
        Map.has_key?(state.refined_owners, owner) and
          Map.get(inputs, owner) == Observation.component_inputs(state, owner)
      end)

    Observation.remember_component_geometry(state, current)
  end

  @doc "在 World 堆上冻结窗口只读输入视图；不编码，供 ETS 一次性交接或游标运输。"
  def freeze_view(state, box, opts \\ []) do
    view =
      if Keyword.get(opts, :include_properties, true),
        do: freeze_combined_view(state, box),
        else: freeze_collision_view(state, box)

    # 只冻结当前碰撞投影，避免运输在途属性、关节和返料账。
    view
    |> Map.put(:snapshot_solids, Observation.contact_solids(state))
    |> Map.put(:movable_view, VoxelRegion.World.MovableSync.freeze(state, box))
  end

  @doc "在 World 堆上冻结窗口输入引用并包装成批量拉取游标；`include_properties: false` 仅冻结未缓存区 core 与 1 格 ring 所需的最小碰撞输入。"
  def freeze(state, box, opts \\ []) do
    %{fields: transport_fields(freeze_view(state, box, opts)), entries: nil}
  end

  @doc """
  延迟属性路径专用冻结（`defer_properties: true`）：单遍扫描 `coords` 整件几何缓存，返回 `{view, missing_inputs}`。
  只携带 `build_properties/3` 实际消费的 27 区属性与整件输入，跳过 `payloads`、`liquid_units` 与外圈 98 个邻区，
  并仅对未命中缓存的 `missing` 整件保存回填依赖，消除 `World` 回合内的双倍 `component_tag` 排序。
  """
  def freeze_properties_view(state, box, _opts \\ []) do
    coords = CollisionSource.regions(box)
    keys = Enum.map(coords, &{0, &1})
    whole = Canonical.refined_owners_in_regions(state, coords)

    {geometry, missing, missing_inputs} =
      if state.properties == nil do
        {%{}, MapSet.new(), %{}}
      else
        cache = Map.get(state, :component_cache, %{})

        Enum.reduce(whole, {%{}, MapSet.new(), %{}}, fn owner, {geom, miss, inputs} ->
          if Canonical.local_damage_owner?(state, owner) do
            {geom, miss, inputs}
          else
            tag = Observation.component_inputs(state, owner)

            case Map.fetch(cache, owner) do
              {:ok, {^tag, cached}} -> {Map.put(geom, owner, cached), miss, inputs}
              _ -> {geom, MapSet.put(miss, owner), Map.put(inputs, owner, tag)}
            end
          end
        end)
      end

    macro_owner_regions =
      for region <- coords,
          table = Map.get(state.macro_owner_regions, region),
          is_map(table) and map_size(table) > 0,
          into: %{},
          do: {region, table}

    missing_cells =
      if MapSet.size(missing) == 0 do
        MapSet.new()
      else
        for owner <- missing,
            cell <- Map.fetch!(state.refined_owners, owner),
            into: MapSet.new(),
            do: cell
      end

    {cells, extra_owners} =
      Enum.reduce(
        coords,
        {missing_cells, MapSet.new()},
        fn region, acc ->
          case {Map.get(macro_owner_regions, region), Map.get(state.refined_regions, region)} do
            {reg_macros, table}
            when is_map(reg_macros) and is_map(table) and map_size(table) > 0 ->
              Enum.reduce(table, acc, fn {cell, slots}, {cells, extra} ->
                if is_map_key(reg_macros, cell) do
                  case RefinedSlots.fetch(slots, 0) do
                    {:ok, {_, owner}} ->
                      {MapSet.union(
                         MapSet.put(cells, cell),
                         Map.fetch!(state.refined_owners, owner)
                       ), MapSet.put(extra, owner)}

                    :error ->
                      {MapSet.put(cells, cell), extra}
                  end
                else
                  {cells, extra}
                end
              end)

            _ ->
              acc
          end
        end
      )

    owners = MapSet.union(whole, extra_owners)

    macro_owner_ids =
      case Map.get(state, :macro_region_owners) do
        region_owners when is_map(region_owners) and map_size(region_owners) > 0 ->
          for region <- coords,
              owner <- Map.keys(Map.get(region_owners, region, %{})),
              do: owner

        _ ->
          for {_region, table} <- macro_owner_regions, owner <- Map.values(table), do: owner
      end

    ids =
      MmoContracts.Voxel.Refined.ancestors(
        state.instances,
        Enum.uniq(
          VoxelRegion.World.Fine.ids(state, coords) ++ MapSet.to_list(owners) ++ macro_owner_ids
        )
      )

    {attachments, aids} = collect_box_attachments(state, box, coords)
    {damage, epochs, anima, pending_casts} = collect_properties(state, box, coords, owners, aids)

    liquid_units =
      if map_size(state.liquid_units) == 0 do
        %{}
      else
        Enum.reduce(coords, %{}, fn region, acc ->
          case Map.get(state.liquid_regions, region) do
            table when is_map(table) and map_size(table) > 0 ->
              reg_macros = Map.get(macro_owner_regions, region, %{})

              Enum.reduce(table, acc, fn {cell, units}, a ->
                if is_map_key(reg_macros, cell) or is_map_key(anima, cell),
                  do: Map.put(a, cell, units),
                  else: a
              end)

            _ ->
              acc
          end
        end)
      end

    # 按窗口 27 区的 `overlay_regions` 精确筛选，避免因他区存在 overlay 而全量扫描本窗十万级归属宏格。
    overlay =
      if map_size(state.overlay) == 0 do
        %{}
      else
        Enum.reduce(coords, %{}, fn region, acc ->
          case Map.get(state.overlay_regions, {0, region}) do
            %MapSet{} = region_cells ->
              if MapSet.size(region_cells) == 0 do
                acc
              else
                reg_macros = Map.get(macro_owner_regions, region, %{})

                Enum.reduce(region_cells, acc, fn cell, a ->
                  if is_map_key(reg_macros, cell) or is_map_key(anima, cell) do
                    key = {0, cell}

                    case Map.fetch(state.overlay, key) do
                      {:ok, val} -> Map.put(a, key, val)
                      :error -> a
                    end
                  else
                    a
                  end
                end)
              end

            _ ->
              acc
          end
        end)
      end

    view =
      state
      |> Map.take([
        :cv,
        :seq,
        :coalesce_id,
        :source,
        :material_units_per_micro,
        :properties,
        :food_receipts,
        :shard_bounds
      ])
      |> Map.merge(%{
        source_state: source_view(state.source_state, keys),
        refined: Map.take(state.refined, MapSet.to_list(cells)),
        snapshot_geometry: geometry,
        snapshot_owners: missing,
        macro_owners: %{},
        macro_owner_regions: macro_owner_regions,
        attachments: attachments,
        instances: Map.take(state.instances, ids),
        prefabs: take_prefabs(state, ids),
        liquid_units: liquid_units,
        overlay: overlay,
        overlay_regions: %{},
        region_bases: Map.take(state.region_bases, keys),
        decoded: Map.take(state.decoded, keys),
        snapshots: MapSet.new(Enum.filter(keys, &MapSet.member?(state.snapshots, &1))),
        payloads: %{},
        cache_limit: VoxelRegion.World.Cache.stats(state.cache).limit_bytes,
        damage: damage,
        epochs: epochs,
        protection: %{regions: state.protection.regions},
        thermal: state.thermal && Map.take(state.thermal, [:config, :structures]),
        magic: state.magic && Map.take(state.magic, [:anima]),
        anima: anima,
        volleys: Map.new(state.volleys, fn {cid, step} -> {cid, %{record: step.record}} end),
        pending_casts: pending_casts
      })

    {view, missing_inputs}
  end

  @doc "同 `freeze_properties_view/3`，将冻结视图包装为分批拉取游标。"
  def freeze_properties(state, box, opts \\ []) do
    {view, missing_inputs} = freeze_properties_view(state, box, opts)
    {%{fields: transport_fields(view), entries: nil}, missing_inputs}
  end

  defp freeze_collision_view(state, box) do
    coords = CollisionSource.regions(box)
    missing_coords = Enum.reject(coords, &Payloads.cached?(state, {0, &1}))
    missing_set = MapSet.new(missing_coords)

    payload_near =
      for {x, y, z} <- missing_coords,
          dx <- -1..1,
          dy <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, y + dy, z + dz}

    keys = Enum.map(payload_near, &{0, &1})

    {refined, owners} =
      Enum.reduce(payload_near, {%{}, MapSet.new()}, fn region, {ref_acc, own_acc} ->
        table = Map.get(state.refined_regions, region, %{})

        cond do
          map_size(table) == 0 ->
            {ref_acc, own_acc}

          MapSet.member?(missing_set, region) ->
            region_owners = Map.keys(Map.get(state.refined_region_owners, region, %{}))
            {Map.merge(ref_acc, table), Enum.into(region_owners, own_acc)}

          true ->
            adj = adjacent_missing(region, missing_coords)

            if adj == [] do
              {ref_acc, own_acc}
            else
              Enum.reduce(table, {ref_acc, own_acc}, fn {cell, slots}, {r_acc, o_acc} ->
                if in_any_span?(cell, adj) do
                  o_acc = RefinedSlots.owners_into(slots, o_acc)
                  {Map.put(r_acc, cell, slots), o_acc}
                else
                  {r_acc, o_acc}
                end
              end)
            end
        end
      end)

    macros =
      Enum.reduce(payload_near, %{}, fn region, acc ->
        table = Map.get(state.macro_owner_regions, region, %{})

        cond do
          map_size(table) == 0 ->
            acc

          MapSet.member?(missing_set, region) ->
            Map.merge(acc, table)

          true ->
            adj = adjacent_missing(region, missing_coords)

            if adj == [] do
              acc
            else
              Enum.reduce(table, acc, fn {cell, owner}, a ->
                if in_any_span?(cell, adj), do: Map.put(a, cell, owner), else: a
              end)
            end
        end
      end)

    liquids =
      Enum.reduce(payload_near, %{}, fn region, acc ->
        table = Map.get(state.liquid_regions, region, %{})

        cond do
          map_size(table) == 0 ->
            acc

          MapSet.member?(missing_set, region) ->
            Map.merge(acc, table)

          true ->
            adj = adjacent_missing(region, missing_coords)

            if adj == [] do
              acc
            else
              Enum.reduce(table, acc, fn {cell, units}, a ->
                if in_any_span?(cell, adj), do: Map.put(a, cell, units), else: a
              end)
            end
        end
      end)

    attachments =
      Enum.reduce(payload_near, %{}, fn region, acc ->
        table = Map.get(state.attachment_regions, region, %{})

        cond do
          map_size(table) == 0 ->
            acc

          MapSet.member?(missing_set, region) ->
            Map.merge(acc, table)

          true ->
            adj = adjacent_missing(region, missing_coords)

            if adj == [] do
              acc
            else
              Enum.reduce(table, acc, fn {{_, _, micro} = slot, val}, a ->
                anchor_macro = elem(Prefab.macro_slot(micro), 0)
                if in_any_span?(anchor_macro, adj), do: Map.put(a, slot, val), else: a
              end)
            end
        end
      end)

    ids =
      MmoContracts.Voxel.Refined.ancestors(
        state.instances,
        Enum.uniq(
          VoxelRegion.World.Fine.ids(state, missing_coords) ++
            MapSet.to_list(owners) ++ Map.values(macros)
        )
      )

    overlay_keys =
      for key <- keys, cell <- Map.get(state.overlay_regions, key, MapSet.new()), do: {0, cell}

    view =
      state
      |> Map.take([:cv, :seq, :coalesce_id, :source, :material_units_per_micro, :shard_bounds])
      |> Map.merge(%{
        payload_epoch: Map.take(Map.get(state, :payload_epoch, %{}), keys),
        properties: nil,
        food_receipts: %{},
        source_state: source_view(state.source_state, keys),
        refined: refined,
        snapshot_geometry: %{},
        snapshot_owners: MapSet.new(),
        macro_owners: macros,
        attachments: attachments,
        instances: Map.take(state.instances, ids),
        prefabs: take_prefabs(state, ids),
        liquid_units: liquids,
        overlay: Map.take(state.overlay, overlay_keys),
        overlay_regions: Map.take(state.overlay_regions, keys),
        region_bases: Map.take(state.region_bases, keys),
        decoded: Map.take(state.decoded, keys),
        snapshots: MapSet.new(Enum.filter(keys, &MapSet.member?(state.snapshots, &1))),
        payloads: Payloads.export_cached(state, Enum.map(coords, &{0, &1})),
        cache_limit: VoxelRegion.World.Cache.stats(state.cache).limit_bytes,
        damage: %{},
        epochs: %{},
        protection: %{regions: %{}},
        thermal: state.thermal && Map.take(state.thermal, [:config, :structures]),
        magic: state.magic && Map.take(state.magic, [:anima]),
        anima: %{},
        volleys: %{},
        pending_casts: %{}
      })

    view
  end

  defp freeze_combined_view(state, box) do
    coords = CollisionSource.regions(box)

    near =
      for {x, y, z} <- coords,
          dx <- -1..1,
          dy <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, y + dy, z + dz}

    keys = Enum.map(near, &{0, &1})

    whole = Canonical.refined_owners_in_regions(state, coords)
    geometry = Observation.cached_component_geometry(state, whole)
    missing = MapSet.difference(whole, MapSet.new(Map.keys(geometry)))
    missing = if state.properties == nil, do: MapSet.new(), else: missing

    # 完整载荷命中后不再携带它的原始几何；属性汇总只取缓存未命中的完整整件。
    payload_near =
      for {x, y, z} <- coords,
          not Payloads.cached?(state, {0, {x, y, z}}),
          dx <- -1..1,
          dy <- -1..1,
          dz <- -1..1,
          into: MapSet.new(),
          do: {x + dx, y + dy, z + dz}

    local_cells = Canonical.refined_in_regions(state, payload_near)

    cells =
      Enum.reduce(missing, local_cells, &MapSet.union(&2, Map.fetch!(state.refined_owners, &1)))

    owners = Canonical.refined_owners_in_regions(state, near)
    macros = Map.new(Canonical.macro_owners_in_regions(state, near))

    # 宏格观察沿原 target_at 语义读取槽 0；若宏／微记录同格，保留相同的实际目标与整件汇总输入。
    cells =
      Enum.reduce(macros, cells, fn {cell, _}, cells ->
        case Map.fetch(state.refined, cell) do
          {:ok, slots} ->
            case RefinedSlots.fetch(slots, 0) do
              {:ok, {_, owner}} ->
                MapSet.union(MapSet.put(cells, cell), Map.fetch!(state.refined_owners, owner))

              :error ->
                MapSet.put(cells, cell)
            end

          :error ->
            cells
        end
      end)

    ids =
      MmoContracts.Voxel.Refined.ancestors(
        state.instances,
        Enum.uniq(
          VoxelRegion.World.Fine.ids(state, coords) ++
            MapSet.to_list(owners) ++ Map.values(macros)
        )
      )

    {attachments, aids} = collect_attachments(state, near)
    {damage, epochs, anima, pending_casts} = collect_properties(state, box, coords, owners, aids)

    overlay_keys =
      for key <- keys, cell <- Map.get(state.overlay_regions, key, MapSet.new()), do: {0, cell}

    view =
      state
      |> Map.take([
        :cv,
        :seq,
        :coalesce_id,
        :source,
        :material_units_per_micro,
        :properties,
        :food_receipts,
        :shard_bounds
      ])
      |> Map.merge(%{
        payload_epoch: Map.take(Map.get(state, :payload_epoch, %{}), keys),
        source_state: source_view(state.source_state, keys),
        refined: Map.take(state.refined, MapSet.to_list(cells)),
        snapshot_geometry: geometry,
        snapshot_owners: missing,
        macro_owners: macros,
        attachments: attachments,
        instances: Map.take(state.instances, ids),
        prefabs: take_prefabs(state, ids),
        liquid_units: Map.new(Canonical.liquid_in_regions(state, near)),
        overlay: Map.take(state.overlay, overlay_keys),
        overlay_regions: Map.take(state.overlay_regions, keys),
        region_bases: Map.take(state.region_bases, keys),
        decoded: Map.take(state.decoded, keys),
        snapshots: MapSet.new(Enum.filter(keys, &MapSet.member?(state.snapshots, &1))),
        payloads: Payloads.export_cached(state, Enum.map(coords, &{0, &1})),
        cache_limit: VoxelRegion.World.Cache.stats(state.cache).limit_bytes,
        damage: damage,
        # 自然chunk只运输不可变紧凑正文；发送端观察仍枚举原globalXYZ世代。
        epochs: epochs,
        protection: %{regions: state.protection.regions},
        # 动量切片 3c（C4）：保留热环境中的运行结构表，供发送进程同时投影线上结构记录与静止运动学碰撞体。
        thermal: state.thermal && Map.take(state.thermal, [:config, :structures]),
        magic: state.magic && Map.take(state.magic, [:anima]),
        anima: anima,
        volleys: Map.new(state.volleys, fn {cid, step} -> {cid, %{record: step.record}} end),
        pending_casts: pending_casts
      })

    view
  end

  defp adjacent_missing({nx, ny, nz}, missing_coords) do
    Enum.filter(missing_coords, fn {mx, my, mz} ->
      abs(mx - nx) <= 1 and abs(my - ny) <= 1 and abs(mz - nz) <= 1
    end)
  end

  defp in_any_span?(cell, regions),
    do: Enum.any?(regions, &Payload.in_span?(Payload.local(&1, cell)))

  defp collect_attachments(state, regions),
    do: expand_attachments(state, Canonical.attachments_in_regions(state, regions))

  # 附件按锚点所在 L0 区建索引，但面/棱附件的 -1 侧支撑可落在盒内正边界宏格上；
  # 盒内 27 区直接经 `attachment_region_aids` 取唯一附件 id 并 C 级整区合并，仅对 +X/+Y/+Z 紧邻外区按足迹与 box 判交。
  defp collect_box_attachments(state, box, coords) do
    coords_set = MapSet.new(coords)

    inner_aids =
      case Map.get(state, :attachment_region_aids) do
        region_aids when is_map(region_aids) and map_size(region_aids) > 0 ->
          Enum.reduce(coords, MapSet.new(), fn region, acc ->
            case Map.get(region_aids, region) do
              table when is_map(table) and map_size(table) > 0 ->
                Enum.into(Map.keys(table), acc)

              _ ->
                acc
            end
          end)

        _ ->
          Enum.reduce(coords, MapSet.new(), fn region, acc ->
            case Map.get(state.attachment_regions, region) do
              table when is_map(table) and map_size(table) > 0 ->
                Enum.reduce(table, acc, fn {_slot, {aid, _}}, a -> MapSet.put(a, aid) end)

              _ ->
                acc
            end
          end)
      end

    outer_plus =
      for {x, y, z} <- coords,
          dx <- 0..1,
          dy <- 0..1,
          dz <- 0..1,
          {dx, dy, dz} != {0, 0, 0},
          nb = {x + dx, y + dy, z + dz},
          not MapSet.member?(coords_set, nb),
          uniq: true,
          do: nb

    aids =
      Enum.reduce(outer_plus, inner_aids, fn region, acc ->
        case Map.get(state.attachment_regions, region) do
          table when is_map(table) and map_size(table) > 0 ->
            Enum.reduce(table, acc, fn {slot, {aid, _}}, a ->
              if MapSet.member?(a, aid) do
                a
              else
                if Enum.any?(
                     VoxelRegion.Attachments.macros([slot]),
                     &VoxelRegion.PropertyObservation.contains?(&1, box)
                   ),
                   do: MapSet.put(a, aid),
                   else: a
              end
            end)

          _ ->
            acc
        end
      end)

    expand_aids(state, aids, coords_set)
  end

  defp expand_attachments(state, slots) do
    aids = MapSet.new(slots, fn slot -> elem(Map.fetch!(state.attachments, slot), 0) end)
    expand_aids(state, aids, MapSet.new())
  end

  defp expand_aids(state, aids, full_regions) do
    if MapSet.size(aids) == 0 do
      {%{}, aids}
    else
      attachment_regions =
        Enum.reduce(aids, MapSet.new(), fn aid, acc ->
          Enum.into(Map.keys(Map.fetch!(state.aid_regions, aid)), acc)
        end)

      attachments =
        Enum.reduce(attachment_regions, %{}, fn region, acc ->
          table = Map.fetch!(state.attachment_regions, region)

          if MapSet.member?(full_regions, region) do
            if map_size(acc) == 0, do: table, else: Map.merge(acc, table)
          else
            Enum.reduce(table, acc, fn {slot, {aid, _} = value}, a ->
              if MapSet.member?(aids, aid), do: Map.put(a, slot, value), else: a
            end)
          end
        end)

      {attachments, aids}
    end
  end

  defp collect_properties(state, box, coords, owners, aids) do
    chunks = Enum.flat_map(coords, &CollisionSource.chunk_coords/1)

    # 页索引定位逐格键；整件与附件按相交几何的身份取完整属性，不受属性行最后命中坐标影响。
    damage_keys =
      for chunk <- chunks,
          key <- Map.get(state.pages.unit_damage, {:chunk, :damage, chunk}, MapSet.new()),
          do: key

    damage_keys = damage_keys ++ Enum.map(owners, &{2, &1}) ++ Enum.map(aids, &{3, &1})

    anima =
      if(state.magic && state.magic.anima,
        do:
          Map.filter(state.anima, fn {cell, _} ->
            VoxelRegion.PropertyObservation.contains?(cell, box)
          end),
        else: %{}
      )

    pending =
      Map.new(state.pending_casts, fn {cid, pending} -> {cid, %{record: pending.record}} end)

    {Map.take(state.damage, damage_keys), Map.take(state.epochs, chunks), anima, pending}
  end

  defp take_prefabs(state, ids) do
    Map.new(
      Map.take(
        state.prefabs,
        Enum.uniq(for id <- ids, do: state.instances[id].definition_id)
      ),
      fn {id, prefab} -> {id, Map.take(prefab, [:presentation_bindings])} end
    )
  end

  # 窗口只读 L0 区域及其 ring；复用 `GeneratedStore.project_view/2` 仅携带本次所需列，避免全表复制。
  defp source_view(source, keys), do: VoxelRegion.GeneratedStore.project_view(source, keys)

  # 这些容器中的自然记录表单独运输；保留原始输入形状，不引入通用递归序列化器。
  defp transport_fields(view) do
    {view, tables} =
      Enum.reduce(
        [[:source_state, :index, :bounds], [:protection, :regions]],
        {view, []},
        fn path, {view, tables} ->
          case safe_get_in(view, path) do
            table when is_map(table) and not is_struct(table) ->
              {_, view} = pop_in(view, path)
              {view, [{{:table, path}, table} | tables]}

            _ ->
              {view, tables}
          end
        end
      )

    Map.to_list(view) ++ Enum.reverse(tables)
  end

  # `%ColumnBoundsIndex{}` 等结构体本身已是 off-heap refc 二进制，不实现 Access 且无需按表拆分运输。
  defp safe_get_in(current, []), do: current

  defp safe_get_in(current, [key | rest]) when is_map(current) and not is_struct(current) do
    case Map.fetch(current, key) do
      {:ok, next} -> safe_get_in(next, rest)
      :error -> nil
    end
  end

  defp safe_get_in(_current, _path), do: nil

  @doc "抽取至多一批冻结条目；游标仅承担运输，不读取当前世界。"
  def next(cursor), do: take(cursor, @batch, [])

  defp take(cursor, 0, items), do: {Enum.reverse(items), cursor}
  defp take(%{fields: [], entries: nil}, _, []), do: :done
  defp take(%{fields: [], entries: nil} = cursor, _, items), do: {Enum.reverse(items), cursor}

  defp take(%{entries: {field, iterator}} = cursor, left, items) do
    case :maps.next(iterator) do
      :none ->
        take(%{cursor | entries: nil}, left, items)

      {key, value, rest} ->
        items = [{:entry, field, key, value} | items]

        take(%{cursor | entries: {field, rest}}, left - 1, items)
    end
  end

  defp take(%{fields: [{field, value} | rest], entries: nil} = cursor, left, items) do
    if is_map(value) and not is_struct(value) do
      take(%{cursor | fields: rest, entries: {field, :maps.iterator(value)}}, left - 1, [
        {:value, field, %{}} | items
      ])
    else
      take(%{cursor | fields: rest}, left - 1, [{:value, field, value} | items])
    end
  end

  @doc "发送进程接纳冻结条目；不验证或推断上游已冻结的事实。"
  def accept(view, items) do
    Enum.reduce(items, view, fn
      {:value, {:table, path}, value}, acc ->
        put_in(acc, path, value)

      {:entry, {:table, path}, key, value}, acc ->
        update_in(acc, path, &Map.put(&1, key, value))

      {:value, field, value}, acc ->
        Map.put(acc, field, value)

      {:entry, field, key, value}, acc ->
        Map.update!(acc, field, &Map.put(&1, key, value))
    end)
  end

  @doc "在发送进程重建可丢弃索引，沿唯一观察算法组装快照。"
  def build(view, box, opts \\ []) do
    {view, cached} = prepare_view(view)
    geometry = prepare_geometry(view, box, opts)

    Observation.capture_canonical_snapshot(
      %{view | snapshot_geometry: geometry},
      box,
      geometry,
      cached,
      opts
    )
  end

  @doc "消费已冻结的属性输入；不重新物化区域或建立碰撞，保持窗口 N 不变，仅回传本次新算的整件几何。"
  def build_properties(view, box, opts) do
    view = prepare_properties_view(view)
    newly_built = Observation.snapshot_component_geometry(view, box, view.snapshot_owners)
    geometry = Map.merge(view.snapshot_geometry, newly_built)
    properties = Observation.capture_properties(view, box, geometry, opts)
    {Map.put(properties, :transaction_seq, view.seq), newly_built}
  end

  # 属性组装不物化区域载荷，无需重建 macro_owners / liquid / attachments 的区域派生索引；仅在存在细化格时建 refined 索引。
  defp prepare_properties_view(view) do
    view =
      view
      |> Map.drop([:payloads])
      |> Map.put(:cache, VoxelRegion.World.Cache.new(view.cache_limit))

    view =
      if map_size(view.refined) > 0,
        do: Canonical.index_refined(view),
        else:
          Map.merge(view, %{refined_owners: %{}, refined_regions: %{}, refined_region_owners: %{}})

    Map.put(view, :pages, %{fine: VoxelRegion.World.Fine.index(view)})
  end

  defp prepare_view(view) do
    cached = view.payloads
    view = Map.drop(view, [:payloads])

    view =
      Map.merge(view, %{
        cache: VoxelRegion.World.Cache.new(view.cache_limit)
      })

    view =
      view
      |> Canonical.index_refined()
      |> Canonical.index_macro_owners()
      |> Canonical.index_liquid()
      |> Canonical.index_attachments()

    # 一次性重建 Fine 派生索引，避免后续每格 target_at/Fine.solid_at 退化为全量重扫 view.instances。
    view = Map.put(view, :pages, %{fine: VoxelRegion.World.Fine.index(view)})

    view =
      Enum.reduce(cached, view, fn {key, {bytes, header}}, acc ->
        Payloads.cache_put(acc, key, bytes, header)
      end)

    {view, cached}
  end

  defp prepare_geometry(view, box, opts) do
    if Keyword.get(opts, :include_properties, true) do
      Map.merge(
        view.snapshot_geometry,
        Observation.snapshot_component_geometry(view, box, view.snapshot_owners)
      )
    else
      %{}
    end
  end
end
