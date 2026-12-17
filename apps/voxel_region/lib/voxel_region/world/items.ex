defmodule VoxelRegion.World.Items do
  @moduledoc """
  全局系统功能（玩法闭环 P2 / P3 / P4）：World 侧物品堆叠库存、热锻台制作、溜槽水加速、探矿与蓝图授权原语。

  设计原则（遵循 `Voxim/Docs/Items.md` 与 `AGENTS.md §2`）：
  - 物品堆叠键 `{item_id, normalized_slots}` 与 `material_balances` 共享同一原子事务提交点（`Log.append_log`）；
  - 锻台核心只读自身已确认温度（`Circuit.temperature/3 >= min_kelvin`），冷锻台显式拒绝 `{:error, {:station_too_cold, current_k, min_k}}`；
  - 溜槽核心只读 6 面邻宏格是否含水（材料 21），含水时分选读条减半；
  - 探矿取角色持有物品中的最大目录半径，按权威体素真值在有界半径内扫描最近矿脉。
  """

  import MmoContracts.Economy, only: [is_character_id: 1]
  alias MmoContracts.Items, as: Contract
  alias VoxelRegion.{Circuit, Thermal}
  alias VoxelRegion.World.{Canonical, Log, Observation, Production}

  # 只扫描天然矿脉/原矿材料，排除成品冶炼金属块（如 24 铜块锻台）以免探矿锤误报自家工坊设施
  @ore_materials MapSet.new([15, 16, 17, 18, 23, 89, 90])

  @doc "旧全局行和日志增量在装入时拒绝无法编码的角色键。"
  def stored_character_id!(cid) when is_character_id(cid), do: cid
  def stored_character_id!(cid), do: raise(ArgumentError, "角色实体键超出范围 domain=1 cid=#{inspect(cid)}")

  @doc "合并物品堆叠增量（数量为 0 自动删键，供事务提交与日志重放共用）。"
  def merge_item_balances(balances, delta) do
    Enum.reduce(delta, balances, fn
      {{cid, _} = key, count}, acc when is_integer(count) and count > 0 ->
        stored_character_id!(cid)
        Map.put(acc, key, count)

      {{cid, _} = key, 0}, acc ->
        stored_character_id!(cid)
        Map.delete(acc, key)
    end)
  end

  @doc "按角色合并装备引用，卸下以 nil 删除；在线提交和日志重放共用。"
  def merge_equipped_items(items, delta) do
    Enum.reduce(delta, items, fn
      {cid, nil}, acc -> Map.delete(acc, stored_character_id!(cid))
      {cid, stack}, acc -> Map.put(acc, stored_character_id!(cid), stack)
    end)
  end

  @doc "在线目录接纳后计算有效装备和待持久化的卸下增量，由 World 合并到启动维护事务。"
  def restore_equipment(state) do
    removed = for {cid, _} <- state.equipped_items, is_nil(equipped_stack(state, cid)), into: %{}, do: {cid, nil}
    %{equipped_items: merge_equipped_items(state.equipped_items, removed), removed: removed}
  end

  @doc "只展示仍持有且目录允许的装备。"
  def equipped_item(state, cid) do
    case equipped_stack(state, cid) do
      {design, slots} -> equipped(state.properties.items, design, slots)
      nil -> nil
    end
  end

  defp equipped_stack(state, cid) do
    with {id, slots} = stack <- Map.get(state.equipped_items, cid),
         true <- Map.get(state.item_balances, {cid, stack}, 0) > 0,
         %{items: catalog} <- state.properties,
         {:ok, design} <- Contract.design(catalog, id),
         true <- equippable?(design) do
      {design, slots}
    else
      _ -> nil
    end
  end

  defp equipped(catalog, design, slots) do
    %{
      item_id: design.item_id,
      slots: slots,
      name: Contract.display_name(catalog, design, slots),
      holdable_id: design.holdable_id,
      category: design.category,
      base_power: design.base_power,
      power: Contract.derive_stats(catalog, design, slots).power
    }
  end

  @doc "接纳装备时校验目录、槽位与库存，只持久化堆叠键。"
  def equip_item(state, cid, _, _) when not is_character_id(cid),
    do: {:reply, {:error, :invalid_character_id}, state}

  def equip_item(%{properties: nil} = state, _, _, _),
    do: {:reply, {:error, :property_catalog_unavailable}, state}

  def equip_item(state, cid, id, raw_slots) do
    catalog = state.properties.items

    with {:ok, design, slots} <- Contract.stack(catalog, id, raw_slots),
         stack = {id, slots},
         true <-
           Map.get(state.item_balances, {cid, stack}, 0) > 0 || {:error, :insufficient_item},
         true <- equippable?(design) || {:error, :item_not_equippable} do
      item = equipped(catalog, design, slots)

      if Map.get(state.equipped_items, cid) == stack,
        do: {:reply, {:ok, item}, state},
        else: persist_equipment(state, cid, stack, item)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp equippable?(design), do: design.category in [:tool, :weapon]

  @doc "卸下引用，未设置时不追加空事务。"
  def unequip_item(state, cid) when not is_character_id(cid),
    do: {:reply, {:error, :invalid_character_id}, state}

  def unequip_item(state, cid) do
    if Map.has_key?(state.equipped_items, cid),
      do: persist_equipment(state, cid, nil, nil),
      else: {:reply, {:ok, nil}, state}
  end

  defp persist_equipment(state, cid, stack, result) do
    delta = %{cid => stack}
    seq = state.seq + 1

    next = %{
      state
      | seq: seq,
        equipped_items: merge_equipped_items(state.equipped_items, delta)
    }

    txn = %{seq: seq, entries: [], coarse: [], equipped_items: delta}
    commit(state, next, txn, {:character, cid}, result)
  end

  @doc "装备镐优先，未装备镐时沿用背包最强镐。"
  def effective_mining_power(state, cid) do
    case equipped_stack(state, cid) do
      {%{category: :tool} = design, slots} ->
        Contract.derive_stats(state.properties.items, design, slots).power

      _ -> best_mining_power(state, cid)
    end
  end

  @doc "同一持物的普攻和技能按装备派生威力与基准威力之比缩放。"
  def combat_impact_scale(state, cid, tool_id) do
    with {%{category: :weapon, holdable_id: id, base_power: base} = design, slots}
         when not is_nil(id) and base > 0 <- equipped_stack(state, cid),
         true <- MapSet.member?(state.properties.holdable_tools[id], tool_id) do
      Contract.derive_stats(state.properties.items, design, slots).power / base
    else
      _ -> 1.0
    end
  end

  @doc "接纳持久化授权记录，存档价格必须已经按设价规则规范化。"
  def valid_license_record?(%{owner: owner, mode: mode, price: price, holders: %MapSet{} = holders}) do
    is_character_id(owner) and license_price(mode, price) === {:ok, price} and
      Enum.all?(holders, &is_character_id(&1))
  end

  def valid_license_record?(_), do: false

  @doc "旧全局行、实体行与后缀重放在此接纳授权，nil 表示删除。"
  def merge_prefab_licenses(licenses, delta) do
    Enum.reduce(delta, licenses, fn
      {prefab_id, nil}, acc ->
        Map.delete(acc, prefab_id)

      {prefab_id, entry}, acc ->
        unless valid_license_record?(entry),
          do: raise(ArgumentError, "授权载荷非法 domain=2 entity_key=#{Base.encode16(prefab_id)}")

        Map.put(acc, prefab_id, entry)
    end)
  end

  @doc "查询角色当前全部物品堆叠（含派生显示名与物性统计）。"
  def list_for_character(%{properties: nil}, _cid), do: {:error, :property_catalog_unavailable}

  def list_for_character(state, cid) when is_integer(cid) and cid > 0 do
    state.item_balances
    |> Enum.filter(fn {{owner_cid, _stack}, _} -> owner_cid == cid end)
    |> Enum.map(fn {{^cid, {item_id, slots}}, count} ->
      {:ok, design} = Contract.design(state.properties.items, item_id)

      %{
        item_id: item_id,
        slots: slots,
        count: count,
        name: Contract.display_name(state.properties.items, design, slots),
        stats: Contract.derive_stats(state.properties.items, design, slots)
      }
    end)
    |> Enum.sort_by(&{&1.item_id, &1.slots})
  end

  @doc "查询角色是否持有至少一件指定 item_id 的物品（任意合法槽组合）。"
  def has_item?(%{properties: nil}, _cid, _item_id), do: {:error, :property_catalog_unavailable}

  def has_item?(state, cid, item_id) do
    Enum.any?(state.item_balances, fn
      {{^cid, {^item_id, _slots}}, _} -> true
      _ -> false
    end)
  end

  @doc "查询角色可调用的最高采矿镐威力（持有石镐/铜镐时自动提升；未持有时返回 nil 由默认工具决定）。"
  def best_mining_power(%{properties: nil}, _cid), do: {:error, :property_catalog_unavailable}

  def best_mining_power(state, cid) do
    state.item_balances
    |> Enum.reduce(nil, fn
      {{^cid, {item_id, slots}}, _}, best ->
        {:ok, design} = Contract.design(state.properties.items, item_id)

        if design.category == :tool do
          power = Contract.derive_stats(state.properties.items, design, slots).power
          if is_nil(best), do: power, else: max(best, power)
        else
          best
        end

      _, best ->
        best
    end)
  end

  @doc "按 delta 增减角色物品堆叠数量，返回更新后的 state 与 `{item_balances: delta}`。"
  def settle_item(state, cid, stack, delta) do
    key = {cid, stack}
    changes = %{key => Map.get(state.item_balances, key, 0) + delta}

    {%{state | item_balances: merge_item_balances(state.item_balances, changes)},
     %{item_balances: changes}}
  end

  @doc """
  制作一件或多件物品（遵循 `Docs/Items.md §5`）：
  - 校验物品设计与槽材料；
  - 若需锻台，校验角色到锻台格距离 ≤ 3.0 m、格材质属于认可锻台核心、且确认温度 `Circuit.temperature/3 >= min_kelvin`；
  - 校验全部材料余额充足后，单笔事务原子扣料并加件入库持久化。
  """
  def craft_item(before, actor, request) do
    with {:ok, state, design, slots, count, delta} <- craft_plan(before, actor, request),
         item_id = design.item_id,
         stack = {item_id, slots},
         {:ok, next} <-
           Production.convert(
             state,
             actor,
             delta,
             "voxel_item_crafted",
             "item_id=#{item_id} slots=#{inspect(slots)} count=#{count}",
             {stack, count}
           ) do
      result = %{
        seq: next.seq,
        item_id: item_id,
        slots: slots,
        count: Map.fetch!(next.item_balances, {actor.cid, stack}),
        name: Contract.display_name(state.properties.items, design, slots)
      }

      {:reply, {:ok, result}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, before}
    end
  end

  @doc "只校验制作条件并返回读条秒数，不预扣材料。"
  def craft_windup(state, actor, request) do
    with {:ok, _, design, _, _, _} <- craft_plan(state, actor, request), do: {:ok, design.craft_s}
  end

  defp craft_plan(_, %{cid: cid}, _) when not is_character_id(cid), do: {:error, :invalid_character_id}
  defp craft_plan(%{properties: nil}, _, _), do: {:error, :property_catalog_unavailable}

  defp craft_plan(before, actor, request) do
    item_id = Map.get(request, :item_id)
    raw_slots = Map.get(request, :slots)
    count = Map.get(request, :count, 1)
    station_coord = Map.get(request, :station_coord)

    with true <- is_integer(count) and count > 0 and count <= 64,
         {:ok, %{design: design, slots: slots, inputs: unit_inputs}} <-
           Contract.craft_requirements(before.properties.items, item_id, raw_slots),
         {:ok, state} <- check_station(before, actor, design.station, station_coord),
         delta = Map.new(unit_inputs, fn {mat, units} -> {mat, -units * count} end),
         :ok <- check_material_inputs(state, actor.cid, delta) do
      {:ok, state, design, slots, count, delta}
    else
      false -> {:error, :invalid_count}
      error -> error
    end
  end

  @doc "判断溜槽格任一面相邻宏格是否含水（材料 21），用于加速混合矿分选（`Docs/Items.md §5.1`）。"
  def sluice_has_adjacent_water?(state, {x, y, z} = coord)
      when is_integer(x) and is_integer(y) and is_integer(z) do
    Enum.any?(Thermal.neighbors(coord), fn neighbor ->
      case Canonical.cell_value(state, 0, neighbor) do
        {:ok, {21, _}, _} -> true
        _ -> false
      end
    end)
  end

  def sluice_has_adjacent_water?(_state, _coord), do: false

  @doc "按当前库存和权威脚点推导装页与扫描范围。"
  def prospect_area(%{properties: nil}, _, _), do: {:error, :property_catalog_unavailable}

  def prospect_area(state, cid, {x, y, z}) do
    radius =
      for {{^cid, {id, _}}, _} <- state.item_balances, reduce: 0 do
        best -> max(best, Map.fetch!(state.properties.items.by_id, id).prospect_radius_m)
      end

    if radius > 0,
      do: {:ok, {floor(x), floor(y), floor(z)}, radius},
      else: {:error, :prospecting_tool_required}
  end

  @doc "持探矿工具的角色按一米步长读取球内最近矿格，保留解码缓存与读取错误。"
  def prospect(state, cid, feet) do
    with {:ok, origin, radius} <- prospect_area(state, cid, feet) do
      case scan_nearest_ore(state, origin, radius) do
        {:ok, nil, next} ->
          {:reply, {:ok, %{found: false, radius_m: radius}}, next}

        {:ok, {dist_sq, coord, mat}, next} ->
          result = %{
            found: true,
            material: mat,
            coord: coord,
            distance_m: Float.round(:math.sqrt(dist_sq), 1),
            direction: direction_hint(origin, coord)
          }

          {:reply, {:ok, result}, next}

        {:error, reason, next} ->
          {:reply, {:error, reason}, next}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @doc "只有原发布者可以设价，作者身份不重复写入持有人集合。"
  def set_prefab_license(before, cid, id, mode, price) do
    with true <- is_character_id(cid) or {:error, :invalid_character_id},
         true <- not MapSet.member?(before.system_prefab_ids, id) or {:error, :system_prefab_immutable},
         {:ok, entry} <- license(before, id),
         true <- entry.owner == cid or {:error, :not_prefab_owner},
         {:ok, amount} <- license_price(mode, price) do
      persist_license_change(
        before,
        id,
        %{entry | mode: mode, price: amount},
        {:character, cid},
        %{}
      )
    else
      error -> {:reply, error, before}
    end
  end

  defp license_price(:public_free, _), do: {:ok, 0}

  defp license_price(:licensed_royalty, price) when is_integer(price) and price > 0,
    do: {:ok, price}

  defp license_price(_, _), do: {:error, :invalid_license_price}

  @doc "预留后核对作者和报价，在同一日志中写入授权和交易收据。"
  def grant_prefab_license(before, _, %{buyer_cid: cid, owner_cid: owner})
      when not is_character_id(cid) or not is_character_id(owner),
      do: {:reply, {:error, :invalid_character_id}, before}

  def grant_prefab_license(before, id, %{
        purchase_id: sid,
        buyer_cid: cid,
        owner_cid: owner,
        expected_price: price
      })
      when is_binary(sid) and byte_size(sid) > 0 do
    case Map.get(before.trade_receipts, sid) do
      {:committed, seq} ->
        {:reply, {:ok, seq}, before}

      :cancelled ->
        {:reply, {:error, :settlement_cancelled}, before}

      nil ->
        with {:ok, entry} <- license(before, id),
             true <-
               (entry.owner == owner and entry.price == price and entry.mode == :licensed_royalty) or
                 {:error, :price_changed},
             false <- licensed?(entry, cid) do
          updated = %{entry | holders: MapSet.put(entry.holders, cid)}

          persist_license_change(before, id, updated, :system, %{
            sid => {:committed, before.seq + 1}
          })
        else
          true -> {:reply, {:error, :already_licensed}, before}
          error -> {:reply, error, before}
        end
    end
  end

  def grant_prefab_license(before, _, _), do: {:reply, {:error, :invalid_purchase}, before}

  @doc "按完整定义闭包检查使用权，收费子件不能通过免费父件绕过。"
  def authorize_prefab_use(state, cid, id) do
    case VoxelRegion.Prefab.Catalog.closure(state.prefabs, [id]) do
      {:ok, ids} ->
        if Enum.all?(ids, fn key -> licensed?(Map.get(state.prefab_licenses, key), cid) end),
          do: :ok,
          else: {:error, :prefab_license_required}

      {:error, :definition_not_found} ->
        {:error, :unknown_prefab}
    end
  end

  defp licensed?(nil, _), do: true

  defp licensed?(entry, cid),
    do: entry.mode == :public_free or entry.owner == cid or MapSet.member?(entry.holders, cid)

  @doc "读取目录中已知定义的报价和当前使用权。"
  def prefab_license_status(state, id, cid) do
    with {:ok, entry} <- license(state, id) do
      %{mode: entry.mode, price: entry.price, owner: entry.owner, licensed: licensed?(entry, cid)}
    end
  end

  defp license(state, id) do
    case Map.fetch(state.prefab_licenses, id) do
      {:ok, _} = found ->
        found

      :error when is_map_key(state.prefabs, id) ->
        owner = Enum.find_value(state.published, fn row -> if row.id == id, do: row.publisher end)
        {:ok, %{mode: :public_free, price: 0, owner: owner, holders: MapSet.new()}}

      :error ->
        {:error, :unknown_prefab}
    end
  end

  defp persist_license_change(before, id, entry, principal, receipts) do
    seq = before.seq + 1

    next = %{
      before
      | seq: seq,
        prefab_licenses: Map.put(before.prefab_licenses, id, entry),
        trade_receipts: Map.merge(before.trade_receipts, receipts)
    }

    txn = %{
      seq: seq,
      entries: [],
      coarse: [],
      prefab_licenses: %{id => entry},
      trade_receipts: receipts
    }

    commit(before, next, txn, principal, seq)
  end

  defp commit(before, next, txn, principal, result) do
    case Log.append_log(before, next, txn, principal) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        Observation.fanout_canonical(next, txn, [], [], before)
        {:reply, {:ok, result}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  defp check_station(state, _actor, nil, _coord), do: {:ok, state}

  defp check_station(_state, _actor, _station, nil), do: {:error, :station_required}

  defp check_station(state, actor, %{core_materials: cores, min_kelvin: min_k}, {x, y, z} = coord)
       when is_integer(x) and is_integer(y) and is_integer(z) do
    with :ok <- Production.build_reach(actor.eye, coord, 3.0),
         {:ok, {mat, _}, state} <- Canonical.cell_value(state, 0, coord),
         true <- mat in cores,
         %{config: env} <- state.thermal do
      epoch = VoxelRegion.EpochChunk.get(state.epochs, coord)
      micro = VoxelRegion.Spatial.micro_resolution()

      target = %{
        granularity: 0,
        micro: {x * micro, y * micro, z * micro},
        owner: {0, 0},
        incarnation: epoch,
        material: mat
      }

      temp_k = Circuit.temperature(state.damage, env, target)

      if temp_k >= min_k do
        {:ok, state}
      else
        cur = Float.round(temp_k, 2)
        {:error, {:station_too_cold, cur, min_k}}
      end
    else
      nil -> {:error, :thermal_unavailable}
      false -> {:error, :invalid_station}
      {:error, reason, _} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_station(_state, _actor, _station, _coord), do: {:error, :invalid_station}

  defp check_material_inputs(state, cid, inputs) do
    Enum.reduce_while(inputs, :ok, fn {mat, change}, :ok ->
      have = Map.get(state.material_balances, {cid, mat}, 0)
      if have + change >= 0, do: {:cont, :ok}, else: {:halt, {:error, :insufficient_material}}
    end)
  end

  defp scan_nearest_ore(state, {ox, oy, oz}, radius) do
    offsets = -radius..radius

    for dx <- offsets,
        dy <- offsets,
        dz <- offsets,
        d = dx * dx + dy * dy + dz * dz,
        d <= radius * radius,
        reduce: {:ok, nil, state} do
      {:ok, best, state} when best == nil or d < elem(best, 0) ->
        coord = {ox + dx, oy + dy, oz + dz}

        case Canonical.cell_value(state, 0, coord) do
          {:ok, {mat, _}, next} ->
            nearest = if MapSet.member?(@ore_materials, mat), do: {d, coord, mat}, else: best
            {:ok, nearest, next}

          {:error, _, _} = error ->
            error
        end

      acc ->
        acc
    end
  end

  defp direction_hint({ox, oy, oz}, {tx, ty, tz}) do
    dx = tx - ox
    dy = ty - oy
    dz = tz - oz

    vert =
      cond do
        dy >= 3 -> "上方"
        dy <= -3 -> "下方"
        true -> "同层"
      end

    horiz =
      cond do
        abs(dx) < 2 and abs(dz) < 2 -> "正"
        dx >= 2 and dz >= 2 -> "东南"
        dx >= 2 and dz <= -2 -> "东北"
        dx <= -2 and dz >= 2 -> "西南"
        dx <= -2 and dz <= -2 -> "西北"
        dx >= 2 -> "东"
        dx <= -2 -> "西"
        dz >= 2 -> "南"
        true -> "北"
      end

    "#{horiz}·#{vert}"
  end
end
