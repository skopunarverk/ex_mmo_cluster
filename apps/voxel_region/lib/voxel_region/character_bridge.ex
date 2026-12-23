defmodule VoxelRegion.CharacterBridge do
  @moduledoc """
  全局系统功能（水平扩展决策稿 D1）：`VoxelRegion.World` 与 `character_server` 的调用方侧正交桥接器。

  职责与不变量：
  - **通用角色快照**：World 每次接纳时加载角色视图，日志授权后同库提交，延期和回合结束即释放。
  - **单真值边界**：当 `DataService.Repo` 已启动且当前世界未开启 `account_isolation: :isolated` 时，
    7 类角色资产（材料、相态库存、物品、装备、信标调谐、食物回执、蓝图商业授权）
    唯一权威真值在 `CharacterServer.Assets`（PG），`World` 状态与 `voxel_overlay_log` 均不保留角色账本副本；
  - **离线单测与隔离沙盒兼容**：未启动 PG 或 `account_isolation: :isolated` 时返回 `:local`，
    由 `World` 内存沙盒接管，保持纯几何/物理单测零外部依赖。
  """

  require Logger
  import MmoContracts.Economy, only: [is_character_id: 1]

  alias CharacterServer.{Assets, EquipmentNotifier}
  alias MmoContracts.{Equipment, Items}
  alias VoxelRegion.World.{PageLoad, Tools}

  @meta_table :voxel_world_character_meta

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

    isolated? = state.character_mode == :local

    economy_enabled? =
      case profile do
        %MmoContracts.WorldProfile{} ->
          MmoContracts.WorldProfile.module_enabled?(profile, :economy)

        _ ->
          true
      end

    meta = %{
      world_id: Map.get(state, :world_id) || "default",
      isolated?: isolated?,
      economy_enabled?: economy_enabled?,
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
    case fetch_meta(server) do
      {:ok, %{isolated?: false} = meta} -> {:pg, meta}
      {:ok, %{isolated?: true}} -> :local
      :error -> raise "World 角色账本元数据不可用 #{inspect(server)}"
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
    with {:ok, plan} <- PageLoad.call(server, {:claim_craft, actor, request}, 300_000),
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

      key = "consume:#{cid}:#{id}:#{Base.url_encode64(:crypto.strong_rand_bytes(16))}"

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

  @doc "异步读条开始校验（`:craft` / `:sort` / `:beacon` 统一入口；共享资产按实际执行回合加载）。"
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
              {:ok, VoxelRegion.World.Forge.windup(plan)}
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

  @doc "异步读条提交（`:craft` / `:sort` / `:beacon` 统一入口；按所属结算路径提交资产）。"
  def commit_channel(world, :craft, key, actor, request) do
    case mode(world) do
      {:pg, meta} ->
        Task.start(fn ->
          result = craft_item(meta, world, actor, Map.put(request, :forge_key, key))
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
    with {:ok, dest} <-
           find_sharded_beacon_destination(shards, extract_cid(actor), to, check_attuned: true) do
      km = distance_m(actor.position, dest.core_m) / 1000.0
      {:ok, dest.windup_base_s + dest.windup_per_km_s * km}
    end
  end

  defp prepare_sharded_beacon(world, shards, actor, %{from: from, to: to}) do
    with {:ok, source} <- VoxelRegion.World.beacon_check_source(world, actor, from),
         {:ok, dest} <-
           find_sharded_beacon_destination(shards, extract_cid(actor), to, check_attuned: true),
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

  @doc "跨页只携带角色身份，快照由 World 在实际执行时取得。"
  def call_with_ctx(server, cid, inner_fn)
      when is_integer(cid) and cid > 0 and is_function(inner_fn, 1) do
    case mode(server) do
      {:pg, _} -> inner_fn.({:with_character_ctx, cid, :current})
      :local -> inner_fn.(:local)
    end
  end

  @doc "只在换版检查期间投影在持相态材料，复用本地兼容规则。"
  def catalog_view(%{character_mode: :pg} = state),
    do:
      Map.merge(
        state,
        Map.take(Assets.held_phase_materials(), [:material_balances, :phase_inventory])
      )

  def catalog_view(state), do: state

  @doc "同一条查询投影请求的角色，隔离服由调用方继续按角色筛选。"
  def snapshots_for_cids(%{character_mode: :pg}, cids), do: Assets.material_snapshot(cids)
  def snapshots_for_cids(state, _), do: state

  @doc "冻结窗口时读取未确认的回执，保留隔离日志的原游标。"
  def pending_food(%{character_mode: :pg}), do: Assets.pending_food_receipts()
  def pending_food(state), do: state.food_receipts

  @doc "重入时重新裁决，不把临时角色视图带入等待队列。"
  def run(%{character_mode: :pg} = state, cid, fun) do
    ctx = Assets.character_snapshot(cid)

    case fun.(hydrate_state(state, ctx)) do
      {:reply, reply, next} -> {:reply, reply, strip_character(next)}
      {tag, next} when tag in [:noreply, :deferred] -> {tag, strip_character(next)}
    end
  end

  def run(state, _, fun), do: fun.(state)

  @doc "日志授权后按本轮快照校验材料版本，同库结算后才允许发布。"
  def commit(%{character_ctx: %{cid: cid} = ctx} = state, journal, append) do
    deltas = extract_deltas(ctx, state, cid)
    {key, deltas} = transaction(state, journal, cid, deltas)

    case Assets.commit_terrain(cid, key, deltas, ctx.material_versions, append) do
      {:ok, %{replayed: true, supply_seq: seq}} ->
        {:supply_replayed, seq}

      {:ok, %{revoked_cids: revoked} = result} ->
        if revoked != [] or map_size(deltas.item_deltas) > 0,
          do: EquipmentNotifier.notify([cid | revoked])

        case Map.get(result, :food_ids, []) do
          [] -> :ok
          [id] -> {:food_committed, id}
        end

      {:error, reason} = error ->
        Logger.warning(
          "voxel_character_commit_rejected cid=#{cid} seq=#{journal.seq} reason=#{inspect(reason)}"
        )

        error
    end
  end

  def commit(_, _, append), do: append.()

  defp transaction(state, journal, cid, deltas) do
    case Map.to_list(Map.get(journal, :material_supplies, %{})) do
      [{{^cid, supply}, %{quantities: _}}] when is_binary(supply) ->
        # 兼容已发放的 supply 凭证，跨片重放也不得重复发料。
        {"supply:#{cid}:#{supply}", Map.put(deltas, :supply_seq, journal.seq)}

      [{{0, {:city_unit, key}}, _}] ->
        {operation_id({:city_unit, state.world_id, key, cid}), deltas}

      _ ->
        identity =
          case state.input_current do
            {:input, %{id: id}, {:info, {:body_death, ^cid, _}}} ->
              {:death, cid, id}

            _ ->
              # Db 的稳定分片身份不包含可变边界；各独立文件日志另以自身路径区分。
              log =
                case state.log do
                  {VoxelRegion.OverlayLog.Db, _} -> :db
                  {_, path} -> path
                end

              {:terrain, state.world_id, state.shard_id, state.cv, log, journal.seq, cid}
          end

        {operation_id(identity), deltas}
    end
  end

  defp operation_id(identity),
    do:
      "terrain:" <>
        Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic])))

  defp hydrate_state(state, ctx) do
    Map.merge(state, %{
      material_balances: ctx.material_balances,
      phase_inventory: ctx.phase_inventory,
      item_balances: ctx.item_balances,
      equipped_loadouts: ctx.equipped_loadouts,
      beacon_attunements: ctx.beacon_attunements,
      character_ctx: ctx,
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

        if a != b,
          do: Map.put(acc, m, Map.get(after_state.phase_inventory, {cid, m}, {0.0, 0.0})),
          else: acc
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

    before_beacons = Map.get(before.beacon_attunements, cid, [])
    after_beacons = Map.get(after_state.beacon_attunements, cid, [])
    attuned_beacons = Enum.reject(after_beacons, &(&1 in before_beacons))

    # 临时视图不携带历史回执，本回合仅可能新增一笔。
    after_food = Map.get(after_state.food_receipts, cid, %{})

    new_food =
      after_food
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    %{
      material_deltas: material_deltas,
      phase_updates: phase_updates,
      item_deltas: item_deltas,
      attuned_beacons: attuned_beacons,
      food_receipts: new_food
    }
  end

  defp strip_character(state) do
    %{clear_assets(state) | character_ctx: nil, external_character_assets: false}
  end

  @asset_fields [
    :material_balances,
    :phase_inventory,
    :item_balances,
    :equipped_loadouts,
    :prefab_licenses,
    :beacon_attunements,
    :food_receipts
  ]

  @empty_assets Map.new(@asset_fields, &{&1, %{}})

  @doc "共享服结束回合及恢复旧切点后清除资产副本；升级时由 Migration 独立回填。"
  def clear_assets(%{character_mode: :pg} = state),
    do: Map.merge(state, @empty_assets)

  def clear_assets(state), do: state

  @doc "共享服空间日志和重放历史均不保留角色账本。"
  def filter_overlay_txn(%{character_mode: :pg}, txn), do: Map.drop(txn, @asset_fields)
  def filter_overlay_txn(_state, txn), do: txn

  # ---- 内部辅助 ----

  def extract_cid(%{cid: cid}) when is_integer(cid) and cid > 0, do: cid
  def extract_cid(_), do: nil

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
end
