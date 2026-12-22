defmodule CharacterServer.Assets do
  @moduledoc """
  场景无关角色资产唯一权威入口（玩家与 NPC 共用，按 `cid` 归属）。

  所有写操作基于 PostgreSQL 单库 ACID 与 `character_asset_receipts` 幂等凭证，
  不依赖 `VoxelRegion.World` 或 `SceneServer`。
  """

  alias DataService.CharacterAssets

  @doc "查询角色全部正余额材料列表。"
  defdelegate material_balances(cid), to: CharacterAssets

  @doc "换版核对每种在持相态材料的语义。"
  defdelegate held_phase_materials(), to: CharacterAssets

  @doc "按角色集合批量投影材料与相态。"
  defdelegate material_snapshot(cids), to: CharacterAssets

  @doc "在同一事务内提交角色增量与空间日志。"
  defdelegate commit_terrain(cid, key, deltas, versions, append), to: CharacterAssets

  @doc "查询角色单一材料余额。"
  defdelegate material_balance(cid, material), to: CharacterAssets

  @doc "查询角色单一材料余额与相态库存 `{balance, phase_energy, phase_units}`。"
  defdelegate material_phase(cid, material), to: CharacterAssets

  @doc "查询角色全部正数量物品堆叠。"
  defdelegate item_balances(cid), to: CharacterAssets

  @doc "查询角色指定物品堆叠数量。"
  defdelegate item_count(cid, item_id, slots), to: CharacterAssets

  @doc "查询全服当前在持有的去重 `{item_id, slots}` 组合。"
  defdelegate distinct_held_item_stacks(), to: CharacterAssets

  @doc "查询角色当前装备栏 `%{slot => {item_id, slots}}`。"
  defdelegate loadout(cid), to: CharacterAssets

  @doc "查询角色施法能量账。"
  defdelegate caster_state(cid), to: CharacterAssets

  @doc "批量读取本次施法参与人的余额与版本。"
  defdelegate caster_states(cids), to: CharacterAssets

  @doc "提交施法账，按锁内实发额追加同库日志。"
  defdelegate apply_caster_changes(key, changes, append \\ fn _ -> :ok end), to: CharacterAssets

  @doc "在已有事务内原子结算施法账。"
  defdelegate apply_caster_changes_in_tx(key, changes), to: CharacterAssets

  @doc "查询角色全部已调谐信标 ID。"
  defdelegate beacon_attunements(cid), to: CharacterAssets

  @doc "判断角色是否已调谐指定信标。"
  defdelegate beacon_attuned?(cid, beacon_id), to: CharacterAssets

  @doc "查询角色待 Body 吸收的食物回执。"
  defdelegate food_receipts(cid), to: CharacterAssets

  @doc "读取待投递窗口回执。"
  defdelegate pending_food_receipts(), to: CharacterAssets

  @doc "查询蓝图授权状态。"
  defdelegate prefab_license_status(definition_id, cid), to: CharacterAssets

  @doc "判断角色是否已获指定蓝图放置授权。"
  defdelegate prefab_authorized?(definition_id, cid), to: CharacterAssets

  @doc "幂等投放材料（系统奖励、野怪掉落、创世与测试夹具共用）。"
  defdelegate supply_materials(cid, idempotency_key, materials, opts \\ []), to: CharacterAssets

  @doc "地形消耗（建造/放置/施法）前的幂等预扣。"
  defdelegate debit_for_terrain(cid, idempotency_key, cost, opts \\ []), to: CharacterAssets

  @doc "地形产出（挖掘/采集/合成）后的幂等入账。"
  defdelegate credit_from_terrain(cid, idempotency_key, produced, opts \\ []), to: CharacterAssets

  @doc "地形提交被拒时按原 `idempotency_key` 幂等全额退还预扣资产。"
  defdelegate refund_terrain_receipt(idempotency_key), to: CharacterAssets

  @doc "装备已持有物品到指定槽位。"
  defdelegate equip_item(cid, slot, item_id, slots), to: CharacterAssets, as: :set_loadout_slot

  @doc "清空指定装备槽。"
  defdelegate unequip_slot(cid, slot), to: CharacterAssets, as: :clear_loadout_slot

  @doc "清空角色全部装备槽。"
  defdelegate clear_loadout(cid), to: CharacterAssets

  @doc "单库 ACID 制作物品。"
  defdelegate craft_item_atomic(cid, material_costs, item_id, slots, count), to: CharacterAssets

  @doc "单库 ACID 消费一件消耗品并记录待吸收回执。"
  defdelegate consume_item_atomic(cid, item_id, slots, idempotency_key, pending_receipt),
    to: CharacterAssets

  @doc "只读加载单一角色的紧凑资产快照。"
  defdelegate character_snapshot(cid), to: CharacterAssets

  @doc "按交易身份幂等写入角色资产增量。"
  defdelegate apply_terrain_deltas(cid, idempotency_key, deltas), to: CharacterAssets

  @doc "幂等登记新发布蓝图归属。"
  defdelegate ensure_prefab_license(definition_id, owner_cid), to: CharacterAssets

  @doc "按完整闭包校验蓝图商业授权。"
  defdelegate prefab_authorized_closure?(closure_ids, cid), to: CharacterAssets

  @doc "幂等开户施法能量账。"
  defdelegate ensure_caster_state(cid, initial_energy_mj, granted_j \\ 0.0), to: CharacterAssets

  @doc "登记角色已调谐指定信标。"
  defdelegate attune_beacon(cid, beacon_id), to: CharacterAssets

  @doc "幂等写入待身体吸收的食物回执。"
  defdelegate record_food_receipt(cid, idempotency_key, receipt), to: CharacterAssets

  @doc "确认角色已吸收指定 seq 及之前的食物回执。"
  defdelegate ack_food_receipts(cid, up_to_seq), to: CharacterAssets

  @doc "设置蓝图商业授权模式与价格。"
  defdelegate set_prefab_license(definition_id, owner_cid, mode, price), to: CharacterAssets
end
