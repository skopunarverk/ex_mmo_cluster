defmodule WorldServer.SovereigntyHub do
  @moduledoc """
  全局系统功能（Sov-4）：零安实体主权核心（SovHub / 界碑）的定时自维护编排器。

  职责与自维护不变量（设计稿 §3.3 T2 / T4）：
  - 启动时立即按持久化截止时间戳执行一轮全量 `tick`，停服任意时长后自动补齐锚定激活、断供失效与窗口切换；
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

  @default_tick_ms 60_000

  defstruct sovereignty_server: Sovereignty,
            auto_tick_ms: @default_tick_ms,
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
    do: GenServer.call(server, {:anchor_hub, actor, params, opts})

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

  @impl true
  def init(opts) do
    state = %__MODULE__{
      sovereignty_server: Keyword.get(opts, :sovereignty_server, Sovereignty),
      auto_tick_ms: Keyword.get(opts, :auto_tick_ms, @default_tick_ms),
      on_sovereignty_lost_fn: Keyword.get(opts, :on_sovereignty_lost_fn)
    }

    # 冷启动立即自推进一次，确保停服期间跨过截止时间的核心立刻落盘，零幽灵主权；
    # 无数据库单测环境下（Repo 未启动）延后至周期 tick 再执行，避免阻断 Application 启动。
    initial_now = Keyword.get(opts, :initial_tick_now_utc) || DateTime.utc_now()
    if Process.whereis(DataService.Repo), do: run_tick(state, initial_now)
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
  def handle_call({:anchor_hub, actor, params, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()
    world_id = Map.fetch!(params, :world_id)
    zone_id = Map.fetch!(params, :zone_id)
    {ax, _ay, az} = anchor = Map.fetch!(params, :anchor)

    with :ok <- authorize_hub_actor(actor),
         :ok <- verify_null_sec_zone(state.sovereignty_server, world_id, zone_id, {ax, az}) do
      hub =
        Contract.new(%{
          world_id: world_id,
          zone_id: zone_id,
          alliance_id: actor.nation_id,
          anchor: anchor,
          fuel_units: Map.get(params, :initial_fuel, 0),
          base_hourly_fuel: Map.get(params, :base_hourly_fuel, 100),
          vulnerability_window: Map.get(params, :vulnerability_window, Contract.default_window()),
          now_utc: now_utc
        })

      case HubStore.insert_hub(hub) do
        {:ok, saved} ->
          log_transition(saved, :unclaimed, saved.state)
          {:reply, {:ok, saved}, state}

        {:error, _} = err ->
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
      log_transition(saved, hub.state, saved.state)
      {:reply, {:ok, saved}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:report_core_destroyed, hub_id, destroyer_alliance_id, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc) || DateTime.utc_now()

    with %{} = hub <- HubStore.get_hub(hub_id) || {:error, :hub_not_found},
         {:ok, destroyed, events} <- Contract.destroy_core(hub, destroyer_alliance_id, now_utc),
         {:ok, saved} <- HubStore.update_hub(destroyed) do
      log_transition(saved, hub.state, saved.state)
      apply_events(state, saved, events)
      {:reply, {:ok, saved}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:tick, now_utc}, _from, state) do
    run_tick(state, now_utc)
    {:reply, :ok, state}
  end

  def handle_call({:list_hubs, world_id}, _from, state) do
    {:reply, HubStore.list_world_hubs(world_id), state}
  end

  defp run_tick(state, now_utc) do
    hubs = HubStore.list_active_hubs()

    counts_by_alliance =
      hubs
      |> Enum.filter(&(&1.state in [:active, :low_fuel, :contested]))
      |> Enum.frequencies_by(& &1.alliance_id)

    Enum.each(hubs, fn hub ->
      count = max(Map.get(counts_by_alliance, hub.alliance_id, 1), 1)
      {updated, events} = Contract.advance(hub, now_utc, count)

      if updated != hub do
        {:ok, saved} = HubStore.update_hub(updated)

        if hub.state != saved.state do
          log_transition(saved, hub.state, saved.state)
        end

        apply_events(state, saved, events)
      end
    end)
  end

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
    Enum.each(events, fn
      {:activate_sovereignty, alliance_id} ->
        _ =
          Sovereignty.transfer_zone(
            state.sovereignty_server,
            hub.world_id,
            hub.zone_id,
            alliance_id,
            "hub_anchored"
          )

      {:revoke_sovereignty, prev_alliance_id, reason} ->
        _ =
          Sovereignty.transfer_zone(
            state.sovereignty_server,
            hub.world_id,
            hub.zone_id,
            nil,
            Atom.to_string(reason)
          )

        if is_function(state.on_sovereignty_lost_fn, 4) do
          state.on_sovereignty_lost_fn.(hub.world_id, hub.zone_id, prev_alliance_id, reason)
        end

      _ ->
        :ok
    end)
  end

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
