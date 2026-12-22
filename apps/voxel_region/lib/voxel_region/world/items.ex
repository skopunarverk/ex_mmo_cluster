defmodule VoxelRegion.World.Items do
  @moduledoc """
  全局系统功能（玩法闭环 P2 / P3 / P4）：World 侧物品堆叠库存、热锻台制作、溜槽水加速、探矿与蓝图授权原语。

  设计原则（遵循 `Voxim/Docs/Items.md` 与 `AGENTS.md §2`）：
  - 物品堆叠键 `{item_id, normalized_slots}` 与 `material_balances` 共享同一原子事务提交点（`Log.append_log`）；
  - 锻台核心只读自身已确认温度（`Circuit.temperature/3 >= min_kelvin`），冷锻台显式拒绝 `{:error, {:station_too_cold, current_k, min_k}}`；
  - 溜槽核心只读 6 面邻宏格是否含水（材料 21），含水时分选读条减半；
  - 地脉透视由角色直接施放，按权威脚点扫描球内基础矿格。
  """

  import MmoContracts.Economy, only: [is_character_id: 1]
  alias MmoContracts.Equipment
  alias MmoContracts.Items, as: Contract
  alias VoxelRegion.{Circuit, Climate, Damage, Thermal}
  alias VoxelRegion.World.{Canonical, Log, Observation, Production}

  @starter_prospect_materials MapSet.new([15, 16, 17, 89])
  @starter_prospect_radius_m 14
  @starter_prospect_duration_ms 10_000
  @magic_sense_duration_ms 12_000
  @starter_prospect_max_cells 128
  @starter_prospect_cooldown_ms 5_000

  @doc "旧全局行和日志增量在装入时拒绝无法编码的角色键。"
  def stored_character_id!(cid) when is_character_id(cid), do: cid

  def stored_character_id!(cid),
    do: raise(ArgumentError, "角色实体键超出范围 domain=1 cid=#{inspect(cid)}")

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

  @doc "旧全局行和后缀单槽增量只在读入时转换，卸下仍须覆盖切点已有装备。"
  def upgrade_equipment(%{equipped_items: old} = data) do
    delta = Map.new(old, fn {cid, stack} -> {cid, legacy_loadout(stack)} end)
    data |> Map.delete(:equipped_items) |> Map.put_new(:equipped_loadouts, delta)
  end

  def upgrade_equipment(data), do: data

  @doc "旧装备仅能占用主手。"
  def legacy_loadout(nil), do: %{}
  def legacy_loadout(stack), do: %{main_hand: stack}

  @doc "日志回放与提交共用，空装备删除角色键。"
  def merge_loadouts(loadouts, delta) do
    Enum.reduce(delta, loadouts, fn
      {cid, slots}, acc when map_size(slots) == 0 -> Map.delete(acc, stored_character_id!(cid))
      {cid, slots}, acc -> Map.put(acc, stored_character_id!(cid), slots)
    end)
  end

  defp current(state, cid), do: Map.get(state.equipped_loadouts, cid, %{})

  defp valid_slots(state, cid) do
    Map.filter(current(state, cid), fn {slot, {id, slots}} ->
      match?({:ok, _}, update_slots(state, cid, %{}, {:equip, slot, id, slots}))
    end)
  end

  @doc "读取有效装备，订阅与 Gate 进程同寿命。"
  def equipment_state(%{properties: nil} = s, _, _),
    do: {:reply, {:error, :property_catalog_unavailable}, s}

  def equipment_state(s, cid, gate) do
    s =
      case {gate, s.equipment_gates[cid]} do
        {nil, _} ->
          s

        {^gate, {^gate, _}} ->
          s

        {pid, old} when is_pid(pid) ->
          if old, do: Process.demonitor(elem(old, 1), [:flush])
          put_in(s.equipment_gates[cid], {pid, Process.monitor(pid)})
      end

    slots = current(s, cid)
    {:reply, sheet(s, cid, slots), s}
  end

  defp sheet(state, cid, slots) do
    derived = Equipment.derive_sheet(state.properties.items, slots)
    %{derived | mining_power: mining_power(state, cid, slots) || 0.0}
  end

  @doc "只在最终库存提交时裁掉已失效引用。"
  def invalidate(state, changes) do
    prune(state, for({{cid, _}, 0} <- changes, do: cid))
  end

  @doc "目录换版和库存结算共用的失效清理，返回待写日志的角色增量。"
  def prune(state, cids) do
    delta =
      for cid <- cids,
          Map.has_key?(state.equipped_loadouts, cid),
          slots = valid_slots(state, cid),
          slots != state.equipped_loadouts[cid],
          into: %{},
          do: {cid, slots}

    {%{state | equipped_loadouts: merge_loadouts(state.equipped_loadouts, delta)}, delta}
  end

  @doc "仅向在线角色通知已提交的变化，Gate 通过原有串行队列读取最新权威值。"
  def notify(state, cids) do
    for cid <- cids,
        {gate, _} <- [state.equipment_gates[cid]],
        do: send(gate, {:equipment_invalidated, cid})

    :ok
  end

  @doc "提交装备事务，拒绝时保留旧真值。"
  def change(s, cid, _) when not is_character_id(cid),
    do: {:reply, {:error, :invalid_character_id}, s}

  def change(%{properties: nil} = s, _, _),
    do: {:reply, {:error, :property_catalog_unavailable}, s}

  def change(s, cid, op) do
    with {:ok, slots} <- update_slots(s, cid, current(s, cid), op),
         snapshot = sheet(s, cid, slots),
         :ok <- MmoContracts.Session.Codec.validate_equipment(snapshot) do
      if slots == current(s, cid) do
        {:reply, {:ok, snapshot}, s}
      else
        commit_change(s, cid, slots, snapshot)
      end
    else
      {:error, _} = e -> {:reply, e, s}
    end
  end

  defp commit_change(s, cid, slots, snapshot) do
    delta = %{cid => slots}
    next = %{s | seq: s.seq + 1, equipped_loadouts: merge_loadouts(s.equipped_loadouts, delta)}
    txn = %{seq: next.seq, entries: [], coarse: [], equipped_loadouts: delta}

    case Log.append_log(s, next, txn, {:character, cid}) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], s)
        notify(next, [cid])
        {:reply, {:ok, snapshot}, next}

      {:error, _} = e ->
        {:reply, e, s}
    end
  end

  defp update_slots(s, cid, loadout, {:equip, slot, id, raw}) do
    with {:ok, d, slots} <- Contract.stack(s.properties.items, id, raw),
         true <- (slot != nil and d.equip_slot == slot) || {:error, :wrong_slot},
         true <- Map.has_key?(s.item_balances, {cid, {id, slots}}) || {:error, :insufficient_item},
         true <-
           Contract.mass_known?(s.properties.items, d, slots) ||
             {:error, :missing_material_density} do
      {:ok, Map.put(loadout, slot, {id, slots})}
    end
  end

  defp update_slots(_, _, loadout, {:unequip, slot}) do
    if slot in Equipment.slots(),
      do: {:ok, Map.delete(loadout, slot)},
      else: {:error, :wrong_slot}
  end

  defp update_slots(_, _, _, :clear), do: {:ok, %{}}

  @doc "接纳持久化授权记录，存档价格必须已经按设价规则规范化。"
  def valid_license_record?(%{
        owner: owner,
        mode: mode,
        price: price,
        holders: %MapSet{} = holders
      }) do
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

  @doc "主手镐优先，否则使用背包最高镐威力。无镐返回 nil 由默认工具决定。"
  def best_mining_power(%{properties: nil}, _cid), do: {:error, :property_catalog_unavailable}

  def best_mining_power(state, cid), do: mining_power(state, cid, current(state, cid))

  defp mining_power(state, cid, loadout) do
    cat = state.properties.items

    with {id, slots} <- loadout[:main_hand],
         %{category: :tool} = d <- cat.by_id[id] do
      Contract.derive_stats(cat, d, slots).power
    else
      _ -> best_in_bag(state, cid)
    end
  end

  @doc "玩家使用绑定武器的普攻或技能必须持有并装备匹配主手；NPC 和无绑定工具沿用基础冲击。"
  def combat_impact_scale(_, %{controller: :npc}, _), do: {:ok, 1.0}

  def combat_impact_scale(state, actor, tool_id) do
    cat = state.properties.items

    if MapSet.member?(state.properties.weapon_tools, tool_id) do
      with {id, slots} = stack <- current(state, actor.cid)[:main_hand],
           true <- Map.has_key?(state.item_balances, {actor.cid, stack}),
           %{category: :weapon, holdable_id: hold, base_power: base} = d
           when base > 0 and not is_nil(hold) <- cat.by_id[id],
           true <- MapSet.member?(state.properties.holdable_tools[hold], tool_id) do
        {:ok, Contract.derive_stats(cat, d, slots).power / base}
      else
        _ -> {:error, :weapon_required}
      end
    else
      {:ok, 1.0}
    end
  end

  defp best_in_bag(state, cid) do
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

  @doc "只在物品目录接纳合法的消耗品堆叠。"
  def inspect_consumable(%{properties: nil}, _, _), do: {:error, :property_catalog_unavailable}

  def inspect_consumable(s, id, slots) do
    with {:ok, d, _} <- Contract.stack(s.properties.items, id, slots) do
      if d.category == :consumable, do: {:ok, d.consumable}, else: {:error, :not_consumable}
    end
  end

  @doc "扣件与待交付效果走同一笔日志。断线后由既有身体消费游标补交并退休收据。"
  def consume_item(s, cid, id, slots, expected \\ nil) do
    stack = {id, slots}

    {expected, token} =
      case expected do
        {:reserved, spec, %{cid: ^cid, effect_id: group} = token} when group == spec.effect_id ->
          {spec, token}

        other ->
          {other, nil}
      end

    with {:ok, spec} <- inspect_consumable(s, id, slots),
         true <- (expected == nil or expected == spec) || {:error, :consumable_changed},
         count = Map.get(s.item_balances, {cid, stack}, 0),
         true <- count > 0 || {:error, :insufficient_item} do
      {paid, delta} = settle_item(s, cid, stack, -1)
      seq = s.seq + 1
      # 补交只认原生命，进程引用与监视器不落盘。
      pending =
        if token,
          do: %{consumable: spec, life_generation: token.life_generation},
          else: %{consumable: spec}

      receipts = %{cid => %{seq => pending}}

      next = %{
        paid
        | seq: seq,
          food_receipts: Production.merge_food_receipts(s.food_receipts, receipts)
      }

      txn = %{
        seq: seq,
        entries: [],
        coarse: [],
        item_balances: delta.item_balances,
        food_receipts: receipts
      }

      case Log.append_log(s, next, txn, {:character, cid}) do
        :ok ->
          next = Log.remember_entry(next, txn)
          Observation.fanout(next, txn)
          next = Observation.fanout_canonical(next, txn, [], [], s)

          {:reply,
           {:ok,
            %{
              seq: seq,
              item_id: id,
              slots: slots,
              consumable: spec,
              remaining_count: count - 1,
              reservation: token
            }}, next}

        {:error, _} = error ->
          {:reply, error, s}
      end
    else
      {:error, _} = error -> {:reply, error, s}
    end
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

  @doc "只读校验物品制作槽选材与工作台/热锻台空间条件（不扣料、不写日志，供 PG 桥接器使用）。"
  def check_craft_station(before, actor, request) do
    item_id = Map.get(request, :item_id)
    raw_slots = Map.get(request, :slots)
    count = Map.get(request, :count, 1)
    station_coord = Map.get(request, :station_coord)

    with {:ok, current} <- VoxelRegion.World.Tools.current_actor(actor),
         true <- is_character_id(current.cid) || {:error, :invalid_character_id},
         true <- before.properties != nil || {:error, :property_catalog_unavailable},
         true <- (is_integer(count) and count > 0 and count <= 64) || {:error, :invalid_count},
         {:ok, %{design: design, slots: slots, inputs: unit_inputs}} <-
           Contract.craft_requirements(before.properties.items, item_id, raw_slots),
         {:ok, state} <- check_station(before, current, design.station, station_coord) do
      {:reply,
       {:ok,
        %{
          cid: current.cid,
          design: design,
          slots: slots,
          count: count,
          unit_inputs: unit_inputs,
          seq: state.seq
        }}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, before}
    end
  end

  @doc "只读查询蓝图原发布者（系统蓝图返回 `:system_prefab_immutable`，未知蓝图返回 `:unknown_prefab`）。"
  def prefab_license_owner(state, id) do
    cond do
      MapSet.member?(state.system_prefab_ids, id) ->
        {:error, :system_prefab_immutable}

      is_map_key(state.prefabs, id) ->
        owner =
          case Map.fetch(state.prefab_licenses, id) do
            {:ok, %{owner: owner}} ->
              owner

            :error ->
              Enum.find_value(state.published, fn row -> if row.id == id, do: row.publisher end)
          end

        {:ok, owner}

      true ->
        {:error, :unknown_prefab}
    end
  end

  @doc "只读查询蓝图完整定义闭包 ID 列表（供 PG 商业授权校验）。"
  def prefab_closure(state, id) do
    case VoxelRegion.Prefab.Catalog.closure(state.prefabs, [id]) do
      {:ok, ids} -> {:ok, ids}
      {:error, :definition_not_found} -> {:error, :unknown_prefab}
    end
  end

  @doc "只校验制作条件并返回读条秒数，不预扣材料。"
  def craft_windup(state, actor, request) do
    with {:ok, _, design, _, _, _} <- craft_plan(state, actor, request), do: {:ok, design.craft_s}
  end

  defp craft_plan(_, %{cid: cid}, _) when not is_character_id(cid),
    do: {:error, :invalid_character_id}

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

  @doc "发布地脉透视工具时，客户端显示范围和间隔取自同一施法规则。"
  def starter_prospect_tool do
    %{
      "action" => "magic.ore_sense",
      "display_name" => "地脉透视",
      "id" => "magic.ore_sense",
      "interval_seconds" => @starter_prospect_cooldown_ms / 1_000,
      "power" => 1,
      "range_macro" => @starter_prospect_radius_m,
      "tool_id" => 25
    }
  end

  @doc "装页闭包与实际扫描共用球域 L0 页键计算（完整 XYZ）。"
  def sphere_region_keys({x, y, z}, radius) when is_integer(radius) and radius >= 0 do
    lo = Canonical.region_of({x - radius, y - radius, z - radius})
    {hx, hy, hz} = Canonical.region_of({x + radius, y + radius, z + radius})
    Enum.map(VoxelRegion.CollisionSource.regions({lo, {hx + 1, hy + 1, hz + 1}}), &{0, &1})
  end

  @doc "装页闭包与实际扫描共用权威脚点和固定半径。"
  def prospect_area(%{properties: nil}, _), do: {:error, :property_catalog_unavailable}

  def prospect_area(_state, {x, y, z}),
    do: {:ok, {floor(x), floor(y), floor(z)}, @starter_prospect_radius_m}

  @doc "地脉透视仅在完整扫描成功后计入角色冷却，空扫描同样计入。"
  def prospect(state, cid, feet, now_ms \\ System.monotonic_time(:millisecond)) do
    with {:ok, origin, radius} <- prospect_area(state, feet),
         true <- now_ms >= Map.get(state.prospect_ready_at, cid, now_ms),
         {:ok, hits, next} <- scan_starter_ores(state, origin, radius) do
      ready_at =
        state.prospect_ready_at
        |> Map.filter(fn {_, deadline} -> deadline > now_ms end)
        |> Map.put(cid, now_ms + @starter_prospect_cooldown_ms)

      result =
        hits
        |> prospect_result(radius, @starter_prospect_duration_ms)
        |> Map.put(:world_seq, state.seq)

      {:reply, {:ok, result}, %{next | prospect_ready_at: ready_at}}
    else
      false -> {:reply, {:error, :prospect_cooldown}, state}
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, next} -> {:reply, {:error, reason}, next}
    end
  end

  @doc "高阶物理场感知〈探〉：按真实物理轴与阈值扫描完整 XYZ 球域，复用 48 帧显像载荷。"
  def scan_field(%{properties: nil} = state, _origin, _radius, _query),
    do: {:error, :property_catalog_unavailable, state}

  def scan_field(%{thermal: nil} = state, _origin, _radius, {"temperature", _op, _threshold}),
    do: {:error, :thermal_unavailable, state}

  def scan_field(state, origin, radius, {"temperature", op, threshold}) do
    env = state.thermal.config
    materials = state.properties.materials

    # 从权威属性表一次性抽取当前所有带温度记录的宏格/微格热行，按所属宏格取最高温度；
    # 未建热行的格与 `Circuit.temperature/3` 一致，回退为该格气候环境空气温度。
    temps =
      Enum.reduce(state.damage, %{}, fn
        {_key, %{granularity: g, temperature_kelvin: t} = row}, acc
        when g in [0, 1] and is_number(t) ->
          Map.update(acc, Damage.macro(row), t, &max(&1, t))

        _, acc ->
          acc
      end)

    matcher = fn coord, mat ->
      if mat != 0 and Map.has_key?(materials, mat) do
        temp = Map.get_lazy(temps, coord, fn -> Climate.air_k(env, coord) end)
        compare_value(temp, op, threshold)
      else
        false
      end
    end

    case scan_sphere(state, origin, radius, matcher) do
      {:ok, hits, next} ->
        {:ok, prospect_result(hits, radius, @magic_sense_duration_ms), next}

      {:error, _, _} = error ->
        error
    end
  end

  def scan_field(state, origin, radius, {axis, op, threshold}) do
    matching =
      state.properties.materials
      |> Enum.filter(fn {id, props} ->
        id != 0 and
          case material_axis_value(props, axis) do
            nil -> false
            value -> compare_value(value, op, threshold)
          end
      end)
      |> MapSet.new(&elem(&1, 0))

    if MapSet.size(matching) == 0 do
      {:ok, prospect_result([], radius, @magic_sense_duration_ms), state}
    else
      case scan_sphere(state, origin, radius, fn _coord, mat -> MapSet.member?(matching, mat) end) do
        {:ok, hits, next} ->
          {:ok, prospect_result(hits, radius, @magic_sense_duration_ms), next}

        {:error, _, _} = error ->
          error
      end
    end
  end

  defp material_axis_value(props, "density"), do: Map.get(props, "density_kg_m3")
  defp material_axis_value(props, "thermal_cond"), do: Map.get(props, "thermal_conductivity")

  defp material_axis_value(props, "electrical"),
    do: Map.get(props, "electrical_conductivity", 0.0)

  defp material_axis_value(props, "anima_cap"), do: Map.get(props, "anima_capacity", 1.0)
  defp material_axis_value(_props, _axis), do: nil

  defp compare_value(value, "gt", threshold) when is_number(value), do: value > threshold
  defp compare_value(value, "lt", threshold) when is_number(value), do: value < threshold
  defp compare_value(_, _, _), do: false

  defp prospect_result([], _radius, _duration_ms), do: %{duration_ms: 0, radius_m: 0, cells: []}

  defp prospect_result(hits, radius, duration_ms) do
    cells =
      hits
      |> Enum.sort()
      |> Enum.take(@starter_prospect_max_cells)
      |> Enum.map(fn {_, {x, y, z}, mat} -> %{x: x, y: y, z: z, material_id: mat} end)

    %{
      duration_ms: duration_ms,
      radius_m: radius,
      cells: cells
    }
  end

  @doc "只有原发布者可以设价，作者身份不重复写入持有人集合。"
  def set_prefab_license(before, cid, id, mode, price) do
    with true <- is_character_id(cid) or {:error, :invalid_character_id},
         true <-
           not MapSet.member?(before.system_prefab_ids, id) or {:error, :system_prefab_immutable},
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

  @doc "按完整定义闭包检查使用权，收费子件不能通过免费父件绕过（PG 外迁回合已在调用方完成授权校验）。"
  def authorize_prefab_use(%{external_character_assets: true} = state, _cid, id) do
    case VoxelRegion.Prefab.Catalog.closure(state.prefabs, [id]) do
      {:ok, _ids} -> :ok
      {:error, :definition_not_found} -> {:error, :unknown_prefab}
    end
  end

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

  defp persist_license_change(before, id, entry, principal, _receipts) do
    seq = before.seq + 1

    next = %{
      before
      | seq: seq,
        prefab_licenses: Map.put(before.prefab_licenses, id, entry)
    }

    txn = %{
      seq: seq,
      entries: [],
      coarse: [],
      prefab_licenses: %{id => entry}
    }

    commit(before, next, txn, principal, seq)
  end

  defp commit(before, next, txn, principal, result) do
    case Log.append_log(before, next, txn, principal) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], before)
        {:reply, {:ok, result}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end

  defp check_station(state, _actor, nil, _coord), do: {:ok, state}

  defp check_station(_state, _actor, _station, nil), do: {:error, :station_required}

  defp check_station(state, actor, %{core_materials: cores, min_kelvin: min_k}, {x, y, z} = coord)
       when is_integer(x) and is_integer(y) and is_integer(z) do
    micro = VoxelRegion.Spatial.micro_resolution()

    with :ok <- Production.build_reach(actor.eye, coord, 3.0),
         # 复用权威实占目标构造（含真实宏格 owner 与 incarnation），同时排除细分微格充当整格锻台。
         {:ok, %{granularity: 0, material: mat} = target, state} <-
           Canonical.fetch_target_at({x * micro, y * micro, z * micro}, state),
         true <- mat in cores,
         %{config: env} <- state.thermal do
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
      {:ok, _, _} -> {:error, :invalid_station}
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

  defp scan_starter_ores(state, origin, radius) do
    materials = state.properties.materials

    scan_sphere(state, origin, radius, fn _coord, mat ->
      MapSet.member?(@starter_prospect_materials, mat) and Map.has_key?(materials, mat)
    end)
  end

  defp scan_sphere(state, {ox, oy, oz}, radius, matcher) do
    offsets = -radius..radius
    r2 = radius * radius

    for dx <- offsets,
        dy <- offsets,
        dz <- offsets,
        d = dx * dx + dy * dy + dz * dz,
        d <= r2,
        reduce: {:ok, [], state} do
      {:ok, hits, state} ->
        coord = {ox + dx, oy + dy, oz + dz}

        case Canonical.cell_value(state, 0, coord) do
          {:ok, {mat, _}, next} ->
            if matcher.(coord, mat),
              do: {:ok, [{d, coord, mat} | hits], next},
              else: {:ok, hits, next}

          {:error, _, _} = error ->
            error
        end

      error ->
        error
    end
  end
end
