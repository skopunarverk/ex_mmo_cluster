defmodule WorldServer.SovereigntyHub do
  @moduledoc """
  全局系统功能（Sov-4）：零安实体主权核心（SovHub / 界碑）的定时自维护编排器。

  职责与自维护不变量（设计稿 §3.3 T2 / T4）：
  - 冷启及周期先核对物理锚点，暂不可查时保留状态，确认存活后按联盟事件切点补齐激活、断供、到期与窗口切换；
  - 周期定时推进所有未失效核心，按联盟总活跃核心数计算边际递增燃料消耗；
  - 锚定激活或断供/核心被毁时自动联动 `WorldServer.Sovereignty.transfer_zone/5` 更新 32 m 行政分区归属，
    并在主权丧失时触发 `on_sovereignty_lost_fn` 回调（供 Sov-5 将区内受保护地块转入 `:frozen_grace` 心血保护宽限期）。
  """
  use GenServer
  require Logger

  alias DataService.{Economy, Repo}
  alias DataService.Schema.Org
  alias DataService.SovereigntyHubs, as: HubStore
  alias MmoContracts.OrgPermissions
  alias MmoContracts.SovereigntyHub, as: Contract
  alias WorldServer.Sovereignty
  alias WorldServer.Sovereignty.CoreVoxels

  @default_tick_ms 60_000

  defstruct sovereignty_server: Sovereignty,
            auto_tick_ms: @default_tick_ms,
            world_resolver: nil,
            core_material: Contract.core_voxel_material(),
            core_table: nil,
            on_sovereignty_lost_fn: nil

  @doc "启动零安主权核心编排器；测试可传 `name: nil`, `auto_tick_ms: :disabled`, `initial_tick_now_utc:`。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name_opt =
      if Keyword.has_key?(opts, :name) do
        case Keyword.get(opts, :name) do
          nil -> []
          name -> [name: name]
        end
      else
        [name: __MODULE__]
      end

    GenServer.start_link(__MODULE__, opts, name_opt)
  end

  @doc "在零安分区落地锚定一座新的实体主权核心（须属玩家联盟且持 `:manage_sov_hub` 权限）。"
  @spec anchor_hub(GenServer.server(), map(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def anchor_hub(server \\ __MODULE__, actor, params, opts \\ []),
    do: GenServer.call(server, {:anchor_hub, actor, params, opts}, :infinity)

  @doc "按正整数单价（默认 1）从联盟国库或指定账户付费补给；同一幂等键只补一次。"
  @spec refuel_hub(GenServer.server(), map(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def refuel_hub(server \\ __MODULE__, actor, hub_id, amount, opts \\ []),
    do: GenServer.call(server, {:refuel_hub, actor, hub_id, amount, opts})

  @doc "敌对联盟在易伤时段内对目标主权核心发起争夺。"
  @spec contest_hub(GenServer.server(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def contest_hub(server \\ __MODULE__, attacker_alliance_id, hub_id, opts \\ []),
    do: GenServer.call(server, {:contest_hub, attacker_alliance_id, hub_id, opts})

  @doc "主权核心体素结构被物理摧毁时的权威回调入口：立即失效并吊销片区主权。"
  @spec report_core_destroyed(GenServer.server(), pos_integer(), pos_integer() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def report_core_destroyed(
        server \\ __MODULE__,
        hub_id,
        destroyer_alliance_id \\ nil,
        opts \\ []
      ),
      do: GenServer.call(server, {:report_core_destroyed, hub_id, destroyer_alliance_id, opts})

  @doc "显式推进全部未失效主权核心到给定 UTC 时刻（生产由定时器自驱动，测试可确定性快进）。"
  @spec tick(GenServer.server(), DateTime.t()) :: :ok
  def tick(server \\ __MODULE__, %DateTime{} = now_utc \\ DateTime.utc_now()),
    do: GenServer.call(server, {:tick, now_utc})

  @doc "CLI 只读诊断入口：列出指定世界全部未失效主权核心、燃料余量与下次状态跃迁时间。"
  @spec list_hubs(GenServer.server(), String.t()) :: [map()]
  def list_hubs(server \\ __MODULE__, world_id),
    do: GenServer.call(server, {:list_hubs, world_id})

  @doc "同一批主权核心数据派生本世界列表与全服联盟计费数量。"
  def view_hubs(server, world), do: GenServer.call(server, {:view_hubs, world})

  @doc "在体素写入前拒绝破坏非易伤核心的整笔提交。"
  def guard_voxel_edits(server \\ __MODULE__, world, edits, principal)

  def guard_voxel_edits(server, world, edits, _) do
    # 创世包可能先于本服务导入地块；索引尚未发布时从同一 PG 真值读取，不能把空表当作无盾。
    locked =
      if server == __MODULE__ and
           (:ets.whereis(server) == :undefined or not :ets.member(server, :ready)) do
        protected =
          for h <- HubStore.list_world_hubs(world),
              not Contract.core_vulnerable?(h),
              into: MapSet.new(),
              do: h.anchor

        Enum.any?(edits, fn {cell, material} ->
          material != Contract.core_voxel_material() and MapSet.member?(protected, cell)
        end)
      else
        Enum.any?(CoreVoxels.hits(server, world, edits), &elem(&1, 1))
      end

    if locked,
      do: {:error, :hub_invulnerable},
      else: :ok
  end

  @doc "按提交时命中的核心身份投递摧毁事件，避免冻结地块时同步回入 World。"
  def handle_voxels_committed(server \\ __MODULE__, world, edits, principal, opts \\ []) do
    CoreVoxels.notify(server, world, edits, principal, opts)
  end

  @impl true
  def handle_cast({:core_change, key, material, seq, principal, opts}, state) do
    for id <- CoreVoxels.destroyed_ids(state, key, material, seq) do
      attacker =
        case principal do
          p when is_tuple(p) and tuple_size(p) >= 2 and elem(p, 0) == :character ->
            get_in(DataService.Orgs.inspect_member(elem(p, 1)), [:nation, :id])

          _ ->
            nil
        end

      case destroy(state, id, attacker, opts) do
        {:ok, _} ->
          Logger.info("sov_core_destroyed hub_id=#{id} attacker=#{inspect(attacker)}")

        {:error, reason} ->
          Logger.error("sov_core_destroy_failed hub_id=#{id} reason=#{inspect(reason)}")
      end
    end

    {:noreply, state}
  end

  @impl true
  def init(opts) do
    state = %__MODULE__{
      core_table: CoreVoxels.new(Keyword.get(opts, :name, __MODULE__), :set),
      core_material: CoreVoxels.material(opts),
      world_resolver: opts[:world_resolver],
      sovereignty_server: Keyword.get(opts, :sovereignty_server, Sovereignty),
      auto_tick_ms: Keyword.get(opts, :auto_tick_ms, @default_tick_ms),
      on_sovereignty_lost_fn: Keyword.get(opts, :on_sovereignty_lost_fn)
    }

    # 冷启动立即自推进一次，确保停服期间跨过截止时间的核心立刻落盘，零幽灵主权；
    # 无数据库单测环境下（Repo 未启动）延后至周期 tick 再执行，避免阻断 Application 启动。
    initial_now = Keyword.get(opts, :initial_tick_now_utc) || DateTime.utc_now()
    if Process.whereis(DataService.Repo), do: run_tick(state, initial_now, true)
    :ets.insert(state.core_table, {:ready, true})
    schedule_tick(state.auto_tick_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:auto_tick, state) do
    if Process.whereis(DataService.Repo), do: run_tick(state, DateTime.utc_now())
    schedule_tick(state.auto_tick_ms)
    {:noreply, state}
  end

  @impl true
  def terminate(_, state), do: CoreVoxels.close(state.core_table)

  @impl true

  def handle_call({:anchor_hub, actor, params, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()
    world_id = Map.fetch!(params, :world_id)
    zone_id = Map.fetch!(params, :zone_id)
    anchor = Map.get(params, :anchor)

    with :ok <- authorize_hub_actor(actor),
         :ok <- CoreVoxels.validate_anchor(anchor),
         {ax, _, az} = anchor,
         true <-
           Map.get(params, :initial_fuel, 0) in 0..2_147_483_647 || {:error, :invalid_fuel_amount},
         :ok <- verify_null_sec_zone(state.sovereignty_server, world_id, zone_id, {ax, az}) do
      hub =
        Contract.new(%{
          world_id: world_id,
          zone_id: zone_id,
          alliance_id: actor.nation_id,
          anchor: anchor,
          fuel_units: Map.get(params, :initial_fuel, 0),
          base_hourly_fuel:
            Map.get_lazy(params, :base_hourly_fuel, fn ->
              Sovereignty.zone_unit_count(state.sovereignty_server, world_id, zone_id)
              |> Contract.base_hourly_fuel_for_units()
            end),
          vulnerability_window: Map.get(params, :vulnerability_window, Contract.default_window()),
          now_utc: now_utc
        })

      case Repo.transact(
             fn ->
               with {:ok, saved} <- HubStore.insert_hub(hub),
                    :ok <- pay_initial(saved, opts),
                    :ok <- require_world(state, opts) do
                 CoreVoxels.place(state, saved, actor, HubStore)
               end
             end,
             timeout: :infinity
           ) do
        {:ok, saved} ->
          log_transition(saved, :unclaimed, saved.state)
          {:reply, {:ok, saved}, state}

        {:error, reason} = err ->
          Logger.warning(
            "sov_anchor_failed world_id=#{world_id} zone_id=#{zone_id} reason=#{inspect(reason)}"
          )

          {:reply, err, state}
      end
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:refuel_hub, actor, hub_id, amount, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()

    with :ok <- authorize_hub_actor(actor),
         %{} = hub <- HubStore.get_hub(hub_id) || {:error, :hub_not_found},
         :ok <-
           if(hub.alliance_id == actor.nation_id, do: :ok, else: {:error, :not_hub_alliance}),
         {:ok, updated} <- Contract.refuel(hub, amount, now_utc),
         {:ok, saved} <- pay_and_refuel(hub, updated, amount, opts) do
      CoreVoxels.sync(state, saved)
      if hub.state != saved.state, do: log_transition(saved, hub.state, saved.state)
      {:reply, {:ok, saved}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:contest_hub, attacker_alliance_id, hub_id, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()

    with %{} = hub <- HubStore.get_hub(hub_id) || {:error, :hub_not_found},
         {:ok, contested} <- Contract.start_contest(hub, attacker_alliance_id, now_utc, opts),
         {:ok, saved} <- HubStore.update_hub(contested) do
      CoreVoxels.sync(state, saved)
      log_transition(saved, hub.state, saved.state)
      {:reply, {:ok, saved}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:report_core_destroyed, hub_id, destroyer_alliance_id, opts}, _from, state) do
    {:reply, destroy(state, hub_id, destroyer_alliance_id, opts), state}
  end

  def handle_call({:tick, now_utc}, _from, state) do
    run_tick(state, now_utc)
    {:reply, :ok, state}
  end

  def handle_call({:view_hubs, world}, _, state) do
    hubs = HubStore.list_active_hubs()
    {:reply, {Enum.filter(hubs, &(&1.world_id == world)), active_counts(hubs)}, state}
  end

  def handle_call({:list_hubs, world_id}, _from, state) do
    {:reply, HubStore.list_world_hubs(world_id), state}
  end

  defp require_world(state, opts) do
    if opts[:require_world] && is_nil(state.world_resolver),
      do: {:error, {:voxel_anchor_failed, :world_not_found}},
      else: :ok
  end

  defp pay_initial(hub, opts) do
    amount = hub.fuel_units

    if opts[:charge_initial_fuel] && amount > 0 do
      entries = [{{:org, hub.alliance_id}, -amount}, {{:system, :sink}, amount}]

      with {:ok, %{replayed: false}} <-
             Economy.post("sov_hub:anchor:#{hub.id}", "sov_hub_anchor", entries, %{
               hub_id: hub.id,
               amount: amount
             }) do
        :ok
      else
        {:ok, _} -> {:error, :idempotency_conflict}
        error -> error
      end
    else
      :ok
    end
  end

  defp destroy(state, hub_id, destroyer_alliance_id, opts) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()

    with %{} = hub <- HubStore.get_hub(hub_id) || {:error, :hub_not_found},
         {:ok, destroyed, _events} <- Contract.destroy_core(hub, destroyer_alliance_id, now_utc),
         destroyed = Map.put(destroyed, :freeze_through_seq, opts[:event_seq]),
         :ok <- Sovereignty.revoke_destroyed_hub(state.sovereignty_server, destroyed) do
      CoreVoxels.sync(state, destroyed)
      log_transition(destroyed, hub.state, destroyed.state)
      with :ok <- finish_freeze(state, destroyed, false), do: {:ok, destroyed}
    end
  end

  defp notify_loss(state, hub, prev, reason, opts) do
    case state.on_sovereignty_lost_fn do
      nil -> :ok
      f when is_function(f, 5) -> f.(hub.world_id, hub.zone_id, prev, reason, opts)
      f -> f.(hub.world_id, hub.zone_id, prev, reason)
    end
  end

  defp finish_freeze(state, hub, replay) do
    opts = [
      now_utc: hub.fuel_updated_at,
      freeze_through_seq: hub.freeze_through_seq,
      recover: replay
    ]

    case notify_loss(state, hub, hub.alliance_id, :core_destroyed, opts) do
      {:error, reason} = error ->
        Logger.error("core_freeze_pending hub_id=#{hub.id} reason=#{inspect(reason)}")
        error

      _ ->
        HubStore.complete_freeze(hub.id)
    end
  end

  @doc "全服同一联盟生效核心数量，计费与视图共用。"
  def active_counts(hubs) do
    hubs
    |> Enum.filter(&billable?/1)
    |> Enum.frequencies_by(& &1.alliance_id)
  end

  defp run_tick(state, now_utc, boot \\ false) do
    hubs = HubStore.list_active_hubs()
    if boot, do: Enum.each(hubs, &CoreVoxels.sync(state, &1))
    Enum.each(HubStore.pending_freezes(), &finish_freeze(state, &1, true))
    %{live: live, missing: gone, world_unavailable: waiting} = CoreVoxels.classify(state, hubs)

    for {hub, seq} <- gone do
      case destroy(state, hub.id, nil, now_utc: now_utc, event_seq: seq) do
        {:ok, _} ->
          Logger.info("sov_core_reconciled hub_id=#{hub.id}")

        {:error, reason} ->
          Logger.error("sov_core_reconcile_failed hub_id=#{hub.id} reason=#{inspect(reason)}")
      end
    end

    # 暂不可查的核心不推进；其上次确认的计费资格在恢复前不变。
    held = active_counts(waiting)

    for {alliance, group} <- Enum.group_by(live, & &1.alliance_id) do
      final = advance_group(Enum.map(group, &{&1, []}), Map.get(held, alliance, 0), now_utc)

      Enum.zip(group, final)
      |> Enum.each(fn {hub, {updated, events}} ->
        if updated != hub do
          {:ok, saved} = HubStore.update_hub(updated)
          CoreVoxels.sync(state, saved)
          if hub.state != saved.state, do: log_transition(saved, hub.state, saved.state)
          apply_events(state, saved, events)
        end
      end)
    end
  end

  # 同一时刻激活或失效的多座核心共用切点前的费率。仅跨状态变化切段，不逐秒补拍。
  defp advance_group(group, held, until) do
    count = max(1, held + Enum.count(group, fn {hub, _} -> billable?(hub) end))

    cutoff =
      Enum.reduce(group, until, fn {hub, _}, limit ->
        Contract.segment_end(hub, count, limit)
      end)

    advanced =
      Enum.map(group, fn {hub, events} ->
        {next, emitted} = Contract.advance(hub, cutoff, count)
        {next, events ++ emitted}
      end)

    if DateTime.compare(cutoff, until) == :lt,
      do: advance_group(advanced, held, until),
      else: advanced
  end

  defp billable?(hub), do: hub.state in [:active, :low_fuel, :contested]

  defp pay_and_refuel(hub, updated, amount, opts) do
    price = Keyword.get(opts, :fuel_unit_price, 1)
    payer = Keyword.get(opts, :payer_account, {:org, hub.alliance_id})

    cond do
      not is_integer(price) or price <= 0 ->
        {:error, :invalid_fuel_unit_price}

      amount * price > 9_223_372_036_854_775_807 or updated.fuel_units > 2_147_483_647 ->
        {:error, :invalid_fuel_amount}

      true ->
        cost = amount * price

        key =
          Keyword.get_lazy(opts, :idempotency_key, fn ->
            "sov_hub:refuel:#{hub.id}:#{Ecto.UUID.generate()}"
          end)

        entries = [{payer, -cost}, {{:system, :sink}, cost}]
        meta = %{hub_id: hub.id, amount: amount, unit_price: price}

        # Hub 由本进程串行推进；账本与燃料写入共用一个数据库事务，重放只读当前值。
        Repo.transact(fn ->
          case Economy.post(key, "sov_hub_refuel", entries, meta) do
            {:ok, %{replayed: false}} -> HubStore.update_hub(updated)
            {:ok, %{replayed: true, kind: "sov_hub_refuel"}} -> {:ok, hub}
            {:ok, _} -> {:error, :idempotency_conflict}
            {:error, _} = error -> error
          end
        end)
    end
  end

  defp apply_events(state, hub, events) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      case apply_event(state, hub, event) do
        {:error, reason} = error ->
          Logger.error(
            "sov_hub_event_failed hub_id=#{hub.id} event=#{inspect(event)} reason=#{inspect(reason)}"
          )

          {:halt, error}

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp apply_event(state, hub, {:activate_sovereignty, alliance_id}) do
    Sovereignty.transfer_zone(
      state.sovereignty_server,
      hub.world_id,
      hub.zone_id,
      alliance_id,
      "hub_anchored"
    )
  end

  defp apply_event(state, hub, {:revoke_sovereignty, prev_alliance_id, reason}) do
    with {:ok, _} <-
           Sovereignty.transfer_zone(
             state.sovereignty_server,
             hub.world_id,
             hub.zone_id,
             nil,
             Atom.to_string(reason)
           ) do
      notify_loss(state, hub, prev_alliance_id, reason, [])
    end
  end

  defp apply_event(_, _, _), do: :ok

  defp authorize_hub_actor(actor) when is_map(actor) do
    nation_id = Map.get(actor, :nation_id)
    perms = Map.get(actor, :guild_permissions, [])

    cond do
      not OrgPermissions.has?(perms, :manage_sov_hub) ->
        {:error, :sov_hub_permission_required}

      not (is_integer(nation_id) and nation_id > 0) ->
        {:error, :alliance_required}

      true ->
        case Repo.get(Org, nation_id) do
          %Org{kind: "alliance"} -> :ok
          _ -> {:error, :alliance_required}
        end
    end
  end

  defp authorize_hub_actor(_), do: {:error, :sov_hub_permission_required}

  defp verify_null_sec_zone(sov_server, world_id, zone_id, {ax, az}) do
    zone = Sovereignty.inspect_zone(sov_server, world_id, {ax, az})

    cond do
      zone.zone_id != zone_id -> {:error, :anchor_outside_zone}
      zone.security_tier != :null_sec -> {:error, :not_null_sec_zone}
      true -> :ok
    end
  end

  defp schedule_tick(:disabled), do: :ok

  defp schedule_tick(ms) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :auto_tick, ms)
    :ok
  end

  defp log_transition(hub, from_state, to_state) do
    Logger.info(
      "sovereignty_hub_transition world_id=#{hub.world_id} hub_id=#{hub.id} zone_id=#{hub.zone_id} from=#{from_state} to=#{to_state} fuel_remaining=#{hub.fuel_units} next_transition_at=#{inspect(hub.next_transition_at)}"
    )
  end
end
