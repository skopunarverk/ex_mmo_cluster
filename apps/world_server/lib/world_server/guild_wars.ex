defmodule WorldServer.GuildWars do
  @moduledoc """
  全局系统功能（Sov-6 / Factions.md §7.2）：公会 / 联盟正式宣战编排器与定时状态机服务。

  职责与边界：
  - 校验宣战者持有 `:declare_war` 权限，双方均为 `"guild"` / `"alliance"`（绝不允许对 `"order"` 公共行会或 `"nation"` 系统帝国宣战），且无进行中战争或防重宣冷却（总部被毁 14 天，其余默认 7 天）；
  - 宣战费与周期续费经 `DataService.Economy.post/4` 原子扣入 `{:system, :sink}` 回收口，保持全服复式账本零和；
  - 预告期满自动进入 `:active` 并写入双向锁定敌对立场（`source: "guild_war"`），停战/总部被毁/到期未续费自动解锁立场并向双方在线成员热推送最新档案。
  """
  use GenServer
  require Logger

  alias DataService.{Economy, Orgs, Repo}
  alias DataService.GuildWars, as: WarStore
  alias DataService.Schema.Org
  alias MmoContracts.{GuildWar, OrgPermissions}
  alias WorldServer.Sovereignty.CoreVoxels
  alias WorldServer.Orgs, as: WorldOrgs

  @default_tick_ms 60_000
  @war_standing_source "guild_war"

  defstruct auto_tick_ms: @default_tick_ms,
            sync_opts: [],
            world_resolver: nil,
            core_table: nil,
            core_material: MmoContracts.SovereigntyHub.core_voxel_material()

  @doc "启动正式宣战状态机服务。"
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

  @doc "发起正式公会/联盟宣战（校验 `:declare_war`、扣宣战费入回收口、落库进入 24 h 预告期）。"
  @spec declare_war(GenServer.server(), map(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def declare_war(server \\ __MODULE__, actor, params, opts \\ []) do
    GenServer.call(server, {:declare_war, actor, params, opts}, :infinity)
  end

  @doc "为进行中的战争续缴下一周期费用。"
  @spec renew_war(GenServer.server(), map(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def renew_war(server \\ __MODULE__, actor, war_id, opts \\ []) do
    GenServer.call(server, {:renew_war, actor, war_id, opts})
  end

  @doc "战争总部体素结构被物理摧毁时的权威回调：立即停战、解锁立场并开启 14 天冷却。"
  @spec report_war_hq_destroyed(GenServer.server(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def report_war_hq_destroyed(server \\ __MODULE__, war_id, opts \\ []) do
    GenServer.call(server, {:end_war, war_id, :war_hq_destroyed, opts})
  end

  @doc "显式推进全部未结束战争到 `now_utc`。"
  @spec tick(GenServer.server(), DateTime.t()) :: :ok
  def tick(server \\ __MODULE__, %DateTime{} = now_utc \\ DateTime.utc_now()) do
    GenServer.call(server, {:tick, now_utc})
  end

  @doc "只读检查两个组织之间当前是否处于生效（`:active`）的正式宣战期。"
  @spec active_war?(pos_integer(), pos_integer()) :: boolean()
  def active_war?(org_a, org_b), do: WarStore.active_between?(org_a, org_b)

  @doc "按提交时命中的总部身份通知战争权威，避免 World 同步回入。"
  def handle_voxels_committed(server \\ __MODULE__, world, edits, principal, opts \\ []) do
    CoreVoxels.notify(server, world, edits, principal, opts)
  end

  @impl true
  def handle_cast({:core_change, key, material, seq, _principal, opts}, state) do
    for id <- CoreVoxels.destroyed_ids(state, key, material, seq) do
      case finish_war(state, id, :war_hq_destroyed, opts) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.error("war_hq_destroy_failed war_id=#{id} reason=#{inspect(reason)}")
      end
    end

    {:noreply, state}
  end

  @impl true
  def init(opts) do
    auto_tick_ms = Keyword.get(opts, :auto_tick_ms, @default_tick_ms)

    state = %__MODULE__{
      core_table: CoreVoxels.new(Keyword.get(opts, :name, __MODULE__), :bag),
      core_material: CoreVoxels.material(opts),
      world_resolver: opts[:world_resolver],
      auto_tick_ms: auto_tick_ms,
      sync_opts: Keyword.get(opts, :sync_opts, [])
    }

    if Process.whereis(DataService.Repo) do
      run_tick(state, Keyword.get(opts, :initial_tick_now_utc) || DateTime.utc_now(), true)
    end

    schedule_tick(auto_tick_ms)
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

  def handle_call({:declare_war, actor, params, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())
    attacker_id = Map.get(params, :attacker_org_id) || Map.get(actor, :guild_id)
    defender_id = Map.get(params, :defender_org_id)
    weekly_fee = Map.get(params, :weekly_fee, 0)

    reply =
      with :ok <- authorize_war_actor(actor, attacker_id),
           :ok <- verify_war_target_orgs(attacker_id, defender_id),
           false <-
             WarStore.in_cooldown?(attacker_id, defender_id, now_utc) &&
               {:error, :war_cooldown_active},
           {:ok, draft} <-
             GuildWar.declare(
               Map.merge(params, %{attacker_org_id: attacker_id, defender_org_id: defender_id}),
               now_utc,
               opts
             ),
           :ok <- CoreVoxels.validate_anchor(draft.war_hq_anchor),
           {:ok, saved} <-
             Repo.transact(
               fn ->
                 with {:ok, saved} <- WarStore.insert_war(draft),
                      :ok <-
                        charge_war_fee("guild_war:declare:#{saved.id}", attacker_id, weekly_fee) do
                   CoreVoxels.place(state, saved, actor, WarStore)
                 end
               end,
               timeout: :infinity
             ) do
        Logger.info(
          "guild_war_declared war_id=#{saved.id} attacker=#{attacker_id} defender=#{defender_id} fee=#{weekly_fee} starts_at=#{DateTime.to_iso8601(saved.starts_at)}"
        )

        {:ok, saved}
      else
        {:error, reason} = err ->
          Logger.warning(
            "war_declare_failed attacker=#{attacker_id} defender=#{defender_id} reason=#{inspect(reason)}"
          )

          err
      end

    {:reply, reply, state}
  end

  def handle_call({:renew_war, actor, war_id, opts}, _from, state) do
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())

    reply =
      with %{} = war <- WarStore.get_war(war_id) || {:error, :war_not_found},
           :ok <- authorize_war_actor(actor, war.attacker_org_id),
           {:ok, renewed} <- GuildWar.renew(war, now_utc, opts),
           :ok <-
             charge_war_fee(
               "guild_war:renew:#{war.id}:#{DateTime.to_unix(renewed.expires_at)}",
               war.attacker_org_id,
               war.weekly_fee
             ),
           {:ok, saved} <- WarStore.update_war(renewed) do
        Logger.info(
          "guild_war_renewed war_id=#{saved.id} attacker=#{saved.attacker_org_id} expires_at=#{DateTime.to_iso8601(saved.expires_at)}"
        )

        {:ok, saved}
      end

    {:reply, reply, state}
  end

  def handle_call({:end_war, war_id, reason, opts}, _from, state) do
    {:reply, finish_war(state, war_id, reason, opts), state}
  end

  def handle_call({:tick, now_utc}, _from, state) do
    run_tick(state, now_utc)
    {:reply, :ok, state}
  end

  defp finish_war(state, war_id, reason, opts) do
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())

    opts =
      if reason == :war_hq_destroyed,
        do: Keyword.put_new(opts, :cooldown_seconds, 14 * 86400),
        else: opts

    with %{} = war <- WarStore.get_war(war_id) || {:error, :war_not_found},
         {:ok, ended, events} <- GuildWar.end_war(war, reason, now_utc, opts),
         {:ok, saved} <- persist_transition(state, ended, events) do
      Logger.info(
        "guild_war_ended war_id=#{saved.id} attacker=#{saved.attacker_org_id} defender=#{saved.defender_org_id} reason=#{reason} cooldown_until=#{DateTime.to_iso8601(saved.cooldown_until)}"
      )

      {:ok, saved}
    end
  end

  defp run_tick(state, now_utc, boot \\ false) do
    wars = WarStore.list_open_wars()
    if boot, do: Enum.each(wars, &CoreVoxels.sync(state, &1))
    %{missing: gone, live: live} = CoreVoxels.classify(state, wars)

    for {war, _seq} <- gone do
      case finish_war(state, war.id, :war_hq_destroyed, now_utc: now_utc) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.error("war_hq_reconcile_failed war_id=#{war.id} reason=#{inspect(reason)}")
      end
    end

    Enum.each(live, fn war ->
      {updated, events} = GuildWar.advance(war, now_utc)

      if updated != war do
        {:ok, saved} = persist_transition(state, updated, events)

        Logger.info(
          "guild_war_transition war_id=#{saved.id} from=#{war.state} to=#{saved.state} reason=#{inspect(saved.end_reason)}"
        )
      end
    end)
  end

  # 战争状态与双向强制立场共事务；在线档案推送只读已提交结果。
  defp persist_transition(state, war, events) do
    result =
      Repo.transact(fn ->
        with {:ok, saved} <- WarStore.update_war(war) do
          Enum.each(events, fn
            {:lock_hostile_standings, a, b} ->
              {:ok, _} = Orgs.put_standing(a, b, :hostile, true, @war_standing_source)
              {:ok, _} = Orgs.put_standing(b, a, :hostile, true, @war_standing_source)

            {:unlock_hostile_standings, a, b} ->
              :ok = Orgs.delete_standing(a, b, @war_standing_source)
              :ok = Orgs.delete_standing(b, a, @war_standing_source)

            _ ->
              :ok
          end)

          {:ok, saved}
        end
      end)

    with {:ok, saved} <- result do
      CoreVoxels.sync(state, saved)

      for {op, a, b} <- events,
          op in [:lock_hostile_standings, :unlock_hostile_standings],
          do: sync_war_members(state, a, b)

      {:ok, saved}
    end
  end

  defp sync_war_members(state, org_a, org_b) do
    cids = Orgs.member_cids(org_a) ++ Orgs.member_cids(org_b)
    _ = WorldOrgs.sync_online_members(cids, state.sync_opts)
    :ok
  end

  defp authorize_war_actor(actor, org_id)
       when is_map(actor) and is_integer(org_id) and org_id > 0 do
    perms = Map.get(actor, :guild_permissions, [])

    cond do
      not OrgPermissions.has?(perms, :declare_war) ->
        {:error, :declare_war_permission_required}

      Map.get(actor, :guild_id) != org_id and Map.get(actor, :nation_id) != org_id ->
        {:error, :not_org_member}

      true ->
        :ok
    end
  end

  defp authorize_war_actor(_, _), do: {:error, :declare_war_permission_required}

  defp verify_war_target_orgs(attacker_id, defender_id)
       when is_integer(attacker_id) and is_integer(defender_id) do
    case {Repo.get(Org, attacker_id), Repo.get(Org, defender_id)} do
      {%Org{kind: ak}, %Org{kind: dk}}
      when ak in ["guild", "alliance"] and dk in ["guild", "alliance"] ->
        :ok

      _ ->
        {:error, :invalid_war_target}
    end
  end

  defp verify_war_target_orgs(_, _), do: {:error, :invalid_war_target}

  defp charge_war_fee(_key, _org_id, 0), do: :ok

  defp charge_war_fee(key, org_id, fee) when is_integer(fee) and fee > 0 do
    case Economy.post(
           key,
           "guild_war_fee",
           [{{:org, org_id}, -fee}, {{:system, :sink}, fee}],
           %{org_id: org_id}
         ) do
      {:ok, _tx} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp schedule_tick(:disabled), do: :ok

  defp schedule_tick(ms) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :auto_tick, ms)
    :ok
  end
end
