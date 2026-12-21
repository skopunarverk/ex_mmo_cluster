defmodule VoxelRegion.CharacterBridge do
  @moduledoc """
  全局系统功能（水平扩展决策稿 D1）：`VoxelRegion.World` 与 `character_server` 的调用方侧正交桥接器。

  职责与不变量：
  - **World 回合内零读库**：所有 PostgreSQL 读写均在调用方进程（`GateServer` worker、`NpcServer.Body`、
    `WorldGenesis` 或测试调用方）执行，绝不阻塞 `VoxelRegion.World` GenServer 主循环；
  - **单真值边界**：当 `DataService.Repo` 已启动且当前世界未开启 `account_isolation: :isolated` 时，
    8 类角色资产（材料、相态库存、物品、装备、施法能量账、信标调谐、食物回执、蓝图商业授权）
    唯一权威真值在 `CharacterServer.Assets`（PG），`World` 状态与 `voxel_overlay_log` 均不保留角色账本副本；
  - **离线单测与隔离沙盒兼容**：未启动 PG 或 `account_isolation: :isolated` 时返回 `:local`，
    由 `World` 内存沙盒接管，保持纯几何/物理单测零外部依赖。
  """

  import MmoContracts.Economy, only: [is_character_id: 1]

  alias CharacterServer.{Assets, EquipmentNotifier}
  alias MmoContracts.{Equipment, Items}
  alias VoxelRegion.World.{PageLoad, Tools}

  @meta_table :voxel_world_character_meta
  @micro 8

  # ---- 轻量只读元数据 ETS（World 启动/更新目录时登记，退出时清理） ----

  @doc "确保共享只读元数据 ETS 表存在（幂等，由 `VoxelRegion.Application` 与 `register/2` 共同保障）。"
  @spec ensure_table() :: :ok
  def ensure_table do
    case :ets.whereis(@meta_table) do
      :undefined ->
        try do
          :ets.new(@meta_table, [:named_table, :set, :public, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc "登记或刷新当前 `World` 进程的只读配置快照（无锁读供调用方判断桥接模式与目录元数据）。"
  @spec register(pid(), map()) :: :ok
  def register(pid, state) when is_pid(pid) and is_map(state) do
    ensure_table()

    profile = Map.get(state, :world_profile)

    isolated? =
      case profile do
        %{isolation: %{account_isolation: :isolated}} -> true
        _ -> false
      end

    economy_enabled? =
      case profile do
        %MmoContracts.WorldProfile{} -> MmoContracts.WorldProfile.module_enabled?(profile, :economy)
        _ -> true
      end

    meta = %{
      world_id: Map.get(state, :world_id) || "default",
      isolated?: isolated?,
      economy_enabled?: economy_enabled?,
      production_materials: Map.get(state, :production_materials, []),
      material_units_per_micro: Map.get(state, :material_units_per_micro, 8),
      properties: Map.get(state, :properties)
    }

    :ets.insert(@meta_table, {pid, meta})
    :ok
  end

  @doc "注销已停止的 `World` 进程元数据。"
  @spec unregister(pid()) :: :ok
  def unregister(pid) when is_pid(pid) do
    if :ets.whereis(@meta_table) != :undefined do
      :ets.delete(@meta_table, pid)
    end

    :ok
  end

  @doc "无锁判断目标 `World` 是否启用 `character_server`（PG 单真值）模式；支持本节点及跨节点 `{name, node}`。"
  @spec mode(GenServer.server()) :: {:pg, map()} | :local
  def mode(server) do
    with true <- Process.whereis(DataService.Repo) != nil,
         {:ok, %{isolated?: false} = meta} <- fetch_meta(server) do
      {:pg, meta}
    else
      _ -> :local
    end
  end

  defp fetch_meta({name, remote}) when is_atom(name) and is_atom(remote) and remote != node() do
    :erpc.call(remote, __MODULE__, :fetch_local_meta, [name])
  catch
    _, _ -> :error
  end

  defp fetch_meta(server), do: fetch_local_meta(server)

  @doc false
  def fetch_local_meta(server) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         true <- :ets.whereis(@meta_table) != :undefined,
         [{^pid, meta}] <- :ets.lookup(@meta_table, pid) do
      {:ok, meta}
    else
      _ -> :error
    end
  end

  # ---- 纯角色资产读写（完全绕过 World 事务日志） ----

  @doc "只读查询角色在当前世界生产材料集合下的余额列表（PG 真值）。"
  def material_balances(meta, server, cid) when is_integer(cid) and cid > 0 do
    balances =
      cid
      |> Assets.material_balances()
      |> Map.new(&{&1.material, &1.balance})

    seq = VoxelRegion.World.seq(server)

    Enum.map(meta.production_materials, fn mat ->
      %{
        seq: seq,
        material: mat,
        balance: Map.get(balances, mat, 0),
        cost: build_cost(meta, mat)
      }
    end)
  end

  @doc "服务端授权供给材料（PG 幂等入账，同 `{cid, supply_id}` 重放幂等）。"
  def material_supply(_meta, _server, cid, _supply_id, _quantities)
      when not is_character_id(cid),
      do: {:error, :invalid_character_id}

  def material_supply(meta, server, cid, supply_id, quantities) do
    valid =
      is_binary(supply_id) and byte_size(supply_id) > 0 and
        is_map(quantities) and map_size(quantities) > 0 and
        Enum.all?(quantities, fn {material, units} ->
          material in meta.production_materials and is_integer(units) and units > 0
        end)

    if valid do
      case Assets.supply_materials(cid, "supply:#{cid}:#{supply_id}", quantities) do
        {:ok, _} -> {:ok, VoxelRegion.World.seq(server)}
        {:error, _} = err -> err
      end
    else
      {:error, :invalid_material_supply}
    end
  end

  @doc "只读查询角色物品堆叠（PG 真值 + 目录派生物性）。"
  def item_balances(%{properties: nil}, _cid), do: {:error, :property_catalog_unavailable}

  def item_balances(%{properties: %{items: catalog}}, cid) when is_integer(cid) and cid > 0 do
    cid
    |> Assets.item_balances()
    |> Enum.map(fn %{item_id: item_id, slots: slots, count: count} ->
      {:ok, design} = Items.design(catalog, item_id)

      %{
        item_id: item_id,
        slots: slots,
        count: count,
        name: Items.display_name(catalog, design, slots),
        stats: Items.derive_stats(catalog, design, slots)
      }
    end)
    |> Enum.sort_by(&{&1.item_id, &1.slots})
  end

  @doc "读取角色权威装备面板并向 `CharacterServer.EquipmentNotifier` 登记在线 Gate。"
  def equipment_state(%{properties: nil}, _cid, _gate),
    do: {:error, :property_catalog_unavailable}

  def equipment_state(%{properties: %{items: catalog}}, cid, gate)
      when is_integer(cid) and cid > 0 do
    EquipmentNotifier.subscribe(cid, gate)
    loadout = Assets.loadout(cid)
    items = Assets.item_balances(cid)
    held = Map.new(items, &{{&1.item_id, &1.slots}, &1.count})

    valid_loadout =
      Enum.reduce(loadout, %{}, fn {slot, {id, slots} = stack}, acc ->
        valid? =
          with {:ok, d, norm} <- Items.stack(catalog, id, slots),
               true <- d.equip_slot == slot,
               true <- Map.get(held, {id, norm}, 0) > 0,
               true <- Items.mass_known?(catalog, d, norm) do
            true
          else
            _ -> false
          end

        if valid? do
          Map.put(acc, slot, stack)
        else
          # 目录换版或库存失效时持久清理 PG 装备槽，保证旧目录回退后绝不复活。
          _ = Assets.unequip_slot(cid, slot)
          acc
        end
      end)

    derive_equipment_sheet(catalog, valid_loadout, items)
  end

  @doc "装备 / 卸下 / 清空装备槽（单库 PG ACID + 在线 Gate 通知）。"
  def equipment_change(_meta, cid, _op) when not is_character_id(cid),
    do: {:error, :invalid_character_id}

  def equipment_change(%{properties: nil}, _cid, _op),
    do: {:error, :property_catalog_unavailable}

  def equipment_change(%{properties: %{items: catalog}}, cid, op) do
    current = Assets.loadout(cid)
    items = Assets.item_balances(cid)

    with {:ok, next_loadout, db_action} <- plan_loadout_change(catalog, cid, current, op),
         snapshot = derive_equipment_sheet(catalog, next_loadout, items),
         :ok <- MmoContracts.Session.Codec.validate_equipment(snapshot) do
      if next_loadout == current do
        {:ok, snapshot}
      else
        case apply_loadout_action(cid, db_action) do
          :ok ->
            EquipmentNotifier.notify([cid])
            {:ok, snapshot}

          {:ok, _} ->
            EquipmentNotifier.notify([cid])
            {:ok, snapshot}

          {:error, _} = err ->
            err
        end
      end
    end
  end

  @doc "热锻台/工作台只读空间校核 + PG 单库 ACID 制作物品。"
  def craft_item(%{properties: nil}, _server, _actor, _request),
    do: {:error, :property_catalog_unavailable}

  def craft_item(%{properties: %{items: catalog}}, server, actor, request) do
    with {:ok, plan} <- PageLoad.call(server, {:check_craft_station, actor, request}, 300_000),
         costs = Map.new(plan.unit_inputs, fn {mat, u} -> {mat, u * plan.count} end),
         {:ok, new_count} <-
           Assets.craft_item_atomic(plan.cid, costs, plan.design.item_id, plan.slots, plan.count) do
      EquipmentNotifier.notify([plan.cid])

      {:ok,
       %{
         seq: plan.seq,
         item_id: plan.design.item_id,
         slots: plan.slots,
         count: new_count,
         name: Items.display_name(catalog, plan.design, plan.slots)
       }}
    end
  end

  @doc "PG 单库 ACID 消费一件消耗品并落盘待身体吸收回执。"
  def consume_item(%{properties: nil}, _cid, _id, _slots, _expected),
    do: {:error, :property_catalog_unavailable}

  def consume_item(%{properties: %{items: catalog}}, cid, id, raw_slots, expected) do
    {expected_spec, token} =
      case expected do
        {:reserved, spec, %{cid: ^cid, effect_id: group} = tok} when group == spec.effect_id ->
          {spec, tok}

        other ->
          {other, nil}
      end

    with {:ok, design, norm_slots} <- Items.stack(catalog, id, raw_slots),
         true <- design.category == :consumable || {:error, :not_consumable},
         spec = design.consumable,
         true <- (expected_spec == nil or expected_spec == spec) || {:error, :consumable_changed} do
      pending =
        if token,
          do: %{consumable: spec, life_generation: token.life_generation},
          else: %{consumable: spec}

      key = "consume:#{cid}:#{id}:#{System.unique_integer([:positive, :monotonic])}"

      with {:ok, res} <- Assets.consume_item_atomic(cid, id, norm_slots, key, pending) do
        if res.revoked_cids != [], do: EquipmentNotifier.notify(res.revoked_cids)

        {:ok,
         %{
           seq: res.seq,
           item_id: id,
           slots: norm_slots,
           consumable: spec,
           remaining_count: res.remaining_count,
           reservation: token
         }}
      end
    end
  end

  @doc "确认角色已吸收指定 seq 及之前的食物回执。"
  def ack_food_receipts(cid, cursor_seq)
      when is_integer(cid) and cid > 0 and is_integer(cursor_seq) and cursor_seq > 0 do
    Assets.ack_food_receipts(cid, cursor_seq)
  end

  @doc "原发布者设置蓝图授权策略与价格（空间目录校验归属 + PG 唯一真值落盘）。"
  def set_prefab_license(%{economy_enabled?: false}, _server, _actor, _prefab_id, _mode, _price),
    do: {:error, :module_disabled}

  def set_prefab_license(_meta, server, actor, prefab_id, mode, price) do
    with {:ok, current} <- Tools.current_actor(actor),
         true <- is_character_id(current.cid) || {:error, :invalid_character_id},
         {:ok, owner} <- PageLoad.call(server, {:prefab_license_owner, prefab_id}),
         true <- owner == current.cid || {:error, :not_prefab_owner},
         {:ok, amount} <- normalize_license_price(mode, price),
         :ok <- Assets.set_prefab_license(prefab_id, current.cid, mode, amount) do
      {:ok, max(VoxelRegion.World.seq(server), 1)}
    end
  end

  @doc "属性目录换版前在调用方侧核对 PG 中所有在持有物品堆叠仍可按新目录解释。"
  def check_catalog_items_compatible(server, catalog) do
    case mode(server) do
      {:pg, _meta} ->
        ok? =
          Enum.all?(Assets.distinct_held_item_stacks(), fn {id, slots} ->
            catalog != nil and match?({:ok, _, _}, Items.stack(catalog.items, id, slots))
          end)

        if ok?, do: :ok, else: {:error, :property_version_in_use}

      :local ->
        :ok
    end
  end

  @doc "异步读条开始校验（`:craft` / `:sort` / `:beacon` 统一入口；PG 模式在调用方任务侧水合，零阻塞 World）。"
  def prepare_channel(world, :craft, key, actor, request) do
    case mode(world) do
      {:pg, _meta} ->
        Task.start(fn ->
          result =
            with {:ok, plan} <-
                   PageLoad.call(world, {:check_craft_station, actor, request}, 300_000),
                 :ok <-
                   Enum.reduce_while(plan.unit_inputs, :ok, fn {mat, units}, :ok ->
                     if Assets.material_balance(plan.cid, mat) >= units * plan.count,
                       do: {:cont, :ok},
                       else: {:halt, {:error, :insufficient_material}}
                   end) do
              {:ok, plan.design.craft_s}
            end

          send(actor.player, {:craft_prepared, key, result})
        end)

        :ok

      :local ->
        send(world, {:prepare_craft, key, actor, request})
        :ok
    end
  end

  def prepare_channel(world, :beacon, key, actor, request) do
    shards = VoxelRegion.ShardRouter.all_shard_servers(world)

    if length(shards) > 1 do
      Task.start(fn ->
        result = prepare_sharded_beacon(world, shards, actor, request)
        send(actor.player, {:beacon_prepared, key, result})
      end)

      :ok
    else
      do_prepare_channel(world, :beacon, key, actor, request)
    end
  end

  def prepare_channel(world, :sort, key, actor, request),
    do: do_prepare_channel(world, :sort, key, actor, request)

  defp do_prepare_channel(world, kind, key, actor, request) do
    reply_tag = if kind == :sort, do: :sort_prepared, else: :beacon_prepared
    local_tag = if kind == :sort, do: :prepare_sort, else: :prepare_beacon

    case mode(world) do
      {:pg, _meta} ->
        cid = extract_cid(actor)

        if is_integer(cid) and cid > 0 do
          Task.start(fn ->
            result =
              call_with_ctx(world, cid, fn
                {:with_character_ctx, ^cid, ctx} ->
                  PageLoad.call(
                    world,
                    {:with_character_ctx, cid, ctx, {:channel_prepare, kind, actor, request}},
                    300_000
                  )

                :local ->
                  PageLoad.call(world, {:channel_prepare, kind, actor, request}, 300_000)
              end)

            send(actor.player, {reply_tag, key, result})
          end)
        else
          send(world, {local_tag, key, actor, request})
        end

        :ok

      :local ->
        send(world, {local_tag, key, actor, request})
        :ok
    end
  end

  @doc "异步读条提交（`:craft` / `:sort` / `:beacon` 统一入口；PG 模式在调用方任务侧落盘 PG）。"
  def commit_channel(world, :craft, key, actor, request) do
    case mode(world) do
      {:pg, _meta} ->
        Task.start(fn ->
          result = VoxelRegion.World.craft_item(world, actor, request)
          send(actor.player, {:craft_committed, key, result})
        end)

        :ok

      :local ->
        send(world, {:commit_craft, key, actor, request})
        :ok
    end
  end

  def commit_channel(world, :beacon, key, actor, request) do
    shards = VoxelRegion.ShardRouter.all_shard_servers(world)

    if length(shards) > 1 do
      Task.start(fn ->
        result = commit_sharded_beacon(shards, actor, request)
        send(actor.player, {:beacon_committed, key, result})
      end)

      :ok
    else
      do_commit_channel(world, :beacon, key, actor, request)
    end
  end

  def commit_channel(world, :sort, key, actor, request),
    do: do_commit_channel(world, :sort, key, actor, request)

  defp do_commit_channel(world, kind, key, actor, request) do
    reply_tag = if kind == :sort, do: :sort_committed, else: :beacon_committed
    local_tag = if kind == :sort, do: :commit_sort, else: :commit_beacon

    case mode(world) do
      {:pg, _meta} ->
        cid = extract_cid(actor)

        if is_integer(cid) and cid > 0 do
          Task.start(fn ->
            result =
              call_with_ctx(world, cid, fn
                {:with_character_ctx, ^cid, ctx} ->
                  PageLoad.call(
                    world,
                    {:with_character_ctx, cid, ctx, {:channel_commit, kind, actor, request}},
                    300_000
                  )

                :local ->
                  PageLoad.call(world, {:channel_commit, kind, actor, request}, 300_000)
              end)

            send(actor.player, {reply_tag, key, result})
          end)
        else
          send(world, {local_tag, key, actor, request})
        end

        :ok

      :local ->
        send(world, {local_tag, key, actor, request})
        :ok
    end
  end

  defp prepare_sharded_beacon(_world, shards, actor, %{from: "", to: to}) do
    with {:ok, dest} <- find_sharded_beacon_destination(shards, extract_cid(actor), to, check_attuned: true) do
      km = distance_m(actor.position, dest.core_m) / 1000.0
      {:ok, dest.windup_base_s + dest.windup_per_km_s * km}
    end
  end

  defp prepare_sharded_beacon(world, shards, actor, %{from: from, to: to}) do
    with {:ok, source} <- VoxelRegion.World.beacon_check_source(world, actor, from),
         {:ok, dest} <- find_sharded_beacon_destination(shards, extract_cid(actor), to, check_attuned: true),
         true <- from != to || {:error, :same_beacon} do
      km = distance_m(source.core_m, dest.core_m) / 1000.0
      {:ok, source.windup_base_s + source.windup_per_km_s * km}
    end
  end

  defp commit_sharded_beacon(shards, actor, %{to: to}) do
    with {:ok, %{landing: landing}} <-
           find_sharded_beacon_destination(shards, extract_cid(actor), to, check_attuned: false) do
      {:ok, landing}
    end
  end

  defp find_sharded_beacon_destination(shards, cid, beacon_id, opts) do
    Enum.reduce_while(shards, {:error, :unknown_beacon}, fn srv, _acc ->
      case VoxelRegion.World.beacon_check_destination(srv, cid, beacon_id, opts) do
        {:error, :unknown_beacon} -> {:cont, {:error, :unknown_beacon}}
        other -> {:halt, other}
      end
    end)
  end

  defp distance_m({ax, ay, az}, {bx, by, bz}),
    do: :math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by) + (az - bz) * (az - bz))

  @doc "只读查询蓝图商业授权状态与角色使用权（PG 优先，未定价系统/已发布蓝图回落只读目录检查）。"
  def prefab_license_status(server, prefab_id, cid) when is_integer(cid) and cid > 0 do
    case Assets.prefab_license_status(prefab_id, cid) do
      %{} = status ->
        status

      {:error, :unknown_prefab} ->
        case PageLoad.call(server, {:prefab_license_owner, prefab_id}) do
          {:ok, owner} ->
            %{mode: :public_free, price: 0, owner: owner, licensed: true}

          {:error, :system_prefab_immutable} ->
            %{mode: :public_free, price: 0, owner: nil, licensed: true}

          {:error, _} ->
            {:error, :unknown_prefab}
        end
    end
  end

  @doc "蓝图首次发布成功后，在 PG 幂等登记原发布者归属。"
  def on_prefab_published(server, actor, def_id) do
    case mode(server) do
      {:pg, _meta} ->
        cid = extract_cid(actor)
        if is_character_id(cid), do: Assets.ensure_prefab_license(def_id, cid)
        :ok

      :local ->
        :ok
    end
  end

  @doc "校验蓝图完整定义闭包在 PG 中的商业授权。"
  def authorize_prefab_placement(server, actor, definition_id) do
    cid = extract_cid(actor)

    if is_character_id(cid) do
      case PageLoad.call(server, {:prefab_closure, definition_id}) do
        {:ok, closure_ids} ->
          if Assets.prefab_authorized_closure?(closure_ids, cid),
            do: :ok,
            else: {:error, :prefab_license_required}

        {:error, _} = err ->
          err
      end
    else
      :ok
    end
  end

  # ---- 地形↔角色资产回合桥接（调用方加载快照 → World 纯内存执行并剥离 → 调用方幂等落盘） ----

  @doc """
  调用方进程包裹器：进入 `World` 回合前从 PG 加载角色紧凑快照，待 `World` 无阻塞纯内存提交并返回增量后，
  由调用方进程按确定性 `op_id` 幂等落盘到 PG `character_*` 表。
  """
  def call_with_ctx(server, cid, inner_fn)
      when is_integer(cid) and cid > 0 and is_function(inner_fn, 1) do
    case mode(server) do
      {:pg, meta} ->
        snapshot = Assets.character_snapshot(cid)

        case inner_fn.({:with_character_ctx, cid, snapshot}) do
          {:character_ctx_reply, reply, seq, deltas} ->
            op_id =
              "terrain:#{meta.world_id}:#{seq}:#{cid}:#{System.unique_integer([:positive, :monotonic])}"

            case Assets.apply_terrain_deltas(cid, op_id, deltas) do
              {:ok, %{revoked_cids: revoked}} ->
                if revoked != [] or map_size(Map.get(deltas, :item_deltas, %{})) > 0 do
                  EquipmentNotifier.notify([cid | revoked])
                end

                reply

              {:error, reason} ->
                {:error, reason}
            end

          other ->
            other
        end

      :local ->
        inner_fn.(:local)
    end
  end

  @doc "为多角色只读快照（`material_snapshot` / `simulation_snapshot`）合并 PG 快照。"
  def snapshots_for_cids(cids) when is_list(cids) do
    Enum.reduce(Enum.uniq(cids), %{material_balances: %{}, phase_inventory: %{}, item_balances: %{}, equipped_loadouts: %{}, caster_energy: %{}, beacon_attunements: %{}}, fn
      cid, acc when is_integer(cid) and cid > 0 ->
        s = Assets.character_snapshot(cid)

        %{
          material_balances: Map.merge(acc.material_balances, s.material_balances),
          phase_inventory: Map.merge(acc.phase_inventory, s.phase_inventory),
          item_balances: Map.merge(acc.item_balances, s.item_balances),
          equipped_loadouts: Map.merge(acc.equipped_loadouts, s.equipped_loadouts),
          caster_energy: Map.merge(acc.caster_energy, s.caster_energy),
          beacon_attunements: Map.merge(acc.beacon_attunements, s.beacon_attunements)
        }

      _, acc ->
        acc
    end)
  end

  # ---- World 回合内纯内存水合、差分与剥离（零 DB I/O） ----

  @doc "World 回合入口：将调用方传入的 PG 角色快照临时水合到纯内存 `state`，并标记 `external_character_assets: true`。"
  def hydrate_state(state, cid, ctx) when is_integer(cid) and is_map(ctx) do
    state
    |> strip_character(cid)
    |> Map.merge(%{
      material_balances: Map.merge(state.material_balances, ctx.material_balances),
      phase_inventory: Map.merge(state.phase_inventory, ctx.phase_inventory),
      item_balances: Map.merge(state.item_balances, ctx.item_balances),
      equipped_loadouts: Map.merge(state.equipped_loadouts, ctx.equipped_loadouts),
      caster_energy: Map.merge(state.caster_energy, ctx.caster_energy),
      beacon_attunements: Map.merge(state.beacon_attunements, ctx.beacon_attunements),
      external_character_assets: true
    })
  end

  @doc "World 回合出口：计算单角色在本次回合中的全部资产净增量（仅纯内存 Map 对比）。"
  def extract_deltas(before, after_state, cid) when is_integer(cid) do
    mat_keys =
      (for({{^cid, m}, _} <- before.material_balances, do: m) ++
         for({{^cid, m}, _} <- after_state.material_balances, do: m))
      |> Enum.uniq()

    material_deltas =
      Enum.reduce(mat_keys, %{}, fn m, acc ->
        b = Map.get(before.material_balances, {cid, m}, 0)
        a = Map.get(after_state.material_balances, {cid, m}, 0)
        if a != b, do: Map.put(acc, m, a - b), else: acc
      end)

    phase_keys =
      (for({{^cid, m}, _} <- before.phase_inventory, do: m) ++
         for({{^cid, m}, _} <- after_state.phase_inventory, do: m))
      |> Enum.uniq()

    phase_updates =
      Enum.reduce(phase_keys, %{}, fn m, acc ->
        b = Map.get(before.phase_inventory, {cid, m})
        a = Map.get(after_state.phase_inventory, {cid, m})
        if a != b and match?({_, _}, a), do: Map.put(acc, m, a), else: acc
      end)

    item_keys =
      (for({{^cid, stack}, _} <- before.item_balances, do: stack) ++
         for({{^cid, stack}, _} <- after_state.item_balances, do: stack))
      |> Enum.uniq()

    item_deltas =
      Enum.reduce(item_keys, %{}, fn stack, acc ->
        b = Map.get(before.item_balances, {cid, stack}, 0)
        a = Map.get(after_state.item_balances, {cid, stack}, 0)
        if a != b, do: Map.put(acc, stack, a - b), else: acc
      end)

    {caster_init_mj, caster_delta_mj} =
      case {Map.fetch(before.caster_energy, cid), Map.fetch(after_state.caster_energy, cid)} do
        {:error, {:ok, next_val}} -> {to_mj(next_val), nil}
        {{:ok, prev_val}, {:ok, next_val}} when prev_val != next_val ->
          {nil, to_mj(next_val) - to_mj(prev_val)}
        _ -> {nil, nil}
      end

    before_beacons = Map.get(before.beacon_attunements, cid, [])
    after_beacons = Map.get(after_state.beacon_attunements, cid, [])
    attuned_beacons = Enum.reject(after_beacons, &(&1 in before_beacons))

    before_food = Map.get(before.food_receipts, cid, %{})
    after_food = Map.get(after_state.food_receipts, cid, %{})

    new_food =
      after_food
      |> Enum.reject(fn {seq, _} -> Map.has_key?(before_food, seq) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    %{
      material_deltas: material_deltas,
      phase_updates: phase_updates,
      item_deltas: item_deltas,
      caster_init_mj: caster_init_mj,
      caster_delta_mj: caster_delta_mj,
      attuned_beacons: attuned_beacons,
      food_receipts: new_food
    }
  end

  @doc "World 回合出口：彻底剥离已外迁角色的临时内存副本，防止 `World` 状态或切点膨胀。"
  def strip_character(state, cid) when is_integer(cid) do
    %{
      state
      | material_balances:
          Map.reject(state.material_balances, fn {{c, _}, _} -> c == cid end),
        phase_inventory:
          Map.reject(state.phase_inventory, fn {{c, _}, _} -> c == cid end),
        item_balances:
          Map.reject(state.item_balances, fn {{c, _}, _} -> c == cid end),
        equipped_loadouts: Map.delete(state.equipped_loadouts, cid),
        caster_energy: Map.delete(state.caster_energy, cid),
        beacon_attunements: Map.delete(state.beacon_attunements, cid),
        food_receipts: Map.delete(state.food_receipts, cid),
        external_character_assets: false
    }
  end

  @doc "当 `World` 处于外迁角色资产回合时，过滤掉角色资产键，避免写入 `voxel_overlay_log`。"
  def filter_overlay_txn(%{external_character_assets: true}, txn) do
    Map.drop(txn, [
      :material_balances,
      :phase_inventory,
      :item_balances,
      :equipped_loadouts,
      :prefab_licenses,
      :caster_energy,
      :beacon_attunements,
      :food_receipts
    ])
  end

  def filter_overlay_txn(_state, txn), do: txn

  # ---- 内部辅助 ----

  def extract_cid(%{cid: cid}) when is_integer(cid) and cid > 0, do: cid
  def extract_cid(_), do: nil

  defp build_cost(meta, material) do
    get_in(meta, [:properties, Access.key(:materials, %{}), material, "place_units"]) ||
      @micro * @micro * @micro * meta.material_units_per_micro
  end

  defp derive_equipment_sheet(catalog, loadout, items) do
    derived = Equipment.derive_sheet(catalog, loadout)
    power = mining_power(catalog, loadout, items) || 0.0
    %{derived | mining_power: power}
  end

  defp mining_power(catalog, loadout, items) do
    with {id, slots} <- loadout[:main_hand],
         %{category: :tool} = d <- catalog.by_id[id] do
      Items.derive_stats(catalog, d, slots).power
    else
      _ ->
        items
        |> Enum.reduce(nil, fn %{item_id: id, slots: slots}, best ->
          case catalog.by_id[id] do
            %{category: :tool} = d ->
              p = Items.derive_stats(catalog, d, slots).power
              if best == nil or p > best, do: p, else: best

            _ ->
              best
          end
        end)
    end
  end

  defp plan_loadout_change(catalog, cid, current, {:equip, slot, id, raw}) do
    with {:ok, d, norm_slots} <- Items.stack(catalog, id, raw),
         true <- (slot != nil and d.equip_slot == slot) || {:error, :wrong_slot},
         true <- Assets.item_count(cid, id, norm_slots) > 0 || {:error, :insufficient_item},
         true <- Items.mass_known?(catalog, d, norm_slots) || {:error, :missing_material_density} do
      {:ok, Map.put(current, slot, {id, norm_slots}), {:equip, slot, id, norm_slots}}
    end
  end

  defp plan_loadout_change(_catalog, _cid, current, {:unequip, slot}) do
    if slot in Equipment.slots(),
      do: {:ok, Map.delete(current, slot), {:unequip, slot}},
      else: {:error, :wrong_slot}
  end

  defp plan_loadout_change(_catalog, _cid, _current, :clear), do: {:ok, %{}, :clear}

  defp apply_loadout_action(cid, {:equip, slot, id, slots}),
    do: Assets.equip_item(cid, slot, id, slots)

  defp apply_loadout_action(cid, {:unequip, slot}), do: Assets.unequip_slot(cid, slot)
  defp apply_loadout_action(cid, :clear), do: Assets.clear_loadout(cid)

  defp normalize_license_price(:public_free, _), do: {:ok, 0}

  defp normalize_license_price(:licensed_royalty, price)
       when is_integer(price) and price > 0,
       do: {:ok, price}

  defp normalize_license_price(_, _), do: {:error, :invalid_license_price}

  defp to_mj(v) when is_integer(v), do: v
  defp to_mj(v) when is_float(v), do: round(v * 1000.0)
end
