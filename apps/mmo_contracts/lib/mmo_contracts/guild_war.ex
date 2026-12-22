defmodule MmoContracts.GuildWar do
  @moduledoc """
  全局系统功能（Sov-6 / Factions.md §7.2）：公会 / 联盟正式宣战纯状态机。

  生命周期：
  - `:announced`（预告期，默认 24 h）→ 到点转 `:active` 并产出 `{:lock_hostile_standings, attacker_id, defender_id}`；
  - `:active`（交战期，每周期默认 7 天）→ 续费顺延 7 天；到期未续费、投降、撤回或战争总部被毁均转 `:ended`；
  - `:ended` → 产出 `{:unlock_hostile_standings, attacker_id, defender_id}` 并附带 7 天防重宣冷却（`cooldown_until`）。

  纯函数无 IO，所有时间推演显式传入 `now_utc`，确保单元可证伪与冷重启确定性自愈。
  """

  @default_notice_seconds 24 * 3600
  @default_cycle_seconds 7 * 86_400
  @default_cooldown_seconds 7 * 86_400

  @type war_state :: :announced | :active | :ended
  @type end_reason ::
          :upkeep_expired | :war_hq_destroyed | :surrendered | :retracted | :ineligible

  @doc "默认预告期（24 h）、单周期时长（7 天）与停战冷却（7 天）。"
  def defaults do
    %{
      notice_seconds: @default_notice_seconds,
      cycle_seconds: @default_cycle_seconds,
      cooldown_seconds: @default_cooldown_seconds
    }
  end

  @doc "构造一场进入预告期的正式宣战记录。"
  @spec declare(map(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def declare(attrs, %DateTime{} = now_utc, opts \\ []) when is_map(attrs) do
    attacker = Map.get(attrs, :attacker_org_id)
    defender = Map.get(attrs, :defender_org_id)
    world_id = Map.get(attrs, :war_hq_world_id)
    anchor = Map.get(attrs, :war_hq_anchor)
    weekly_fee = Map.get(attrs, :weekly_fee, 0)
    notice_s = Keyword.get(opts, :notice_seconds, @default_notice_seconds)

    with true <- (is_integer(attacker) and attacker > 0) || {:error, :invalid_attacker},
         true <- (is_integer(defender) and defender > 0) || {:error, :invalid_defender},
         true <- attacker != defender || {:error, :cannot_war_self},
         true <- (is_binary(world_id) and byte_size(world_id) > 0) || {:error, :invalid_war_hq},
         true <-
           match?({x, y, z} when is_integer(x) and is_integer(y) and is_integer(z), anchor) ||
             {:error, :invalid_war_hq},
         true <- (is_integer(weekly_fee) and weekly_fee >= 0) || {:error, :invalid_fee} do
      starts_at = DateTime.add(now_utc, notice_s, :second)

      {:ok,
       %{
         id: Map.get(attrs, :id),
         attacker_org_id: attacker,
         defender_org_id: defender,
         state: :announced,
         war_hq_world_id: world_id,
         war_hq_anchor: anchor,
         weekly_fee: weekly_fee,
         announced_at: now_utc,
         starts_at: starts_at,
         expires_at: nil,
         ended_at: nil,
         end_reason: nil,
         cooldown_until: nil
       }}
    end
  end

  @doc "将宣战状态机确定性推进到 `now_utc`，返回 `{updated_war, events}`。"
  @spec advance(map(), DateTime.t(), keyword()) :: {map(), [tuple()]}
  def advance(war, now_utc, opts \\ [])

  def advance(%{state: :announced} = war, %DateTime{} = now_utc, opts) do
    if DateTime.compare(now_utc, war.starts_at) != :lt do
      cycle_s = Keyword.get(opts, :cycle_seconds, @default_cycle_seconds)
      active = %{war | state: :active, expires_at: DateTime.add(war.starts_at, cycle_s, :second)}
      event = {:lock_hostile_standings, war.attacker_org_id, war.defender_org_id}
      {final, more_events} = advance(active, now_utc, opts)
      {final, [event | more_events]}
    else
      {war, []}
    end
  end

  def advance(%{state: :active, expires_at: %DateTime{} = exp} = war, %DateTime{} = now_utc, opts) do
    if DateTime.compare(now_utc, exp) != :lt do
      {:ok, ended, events} = end_war(war, :upkeep_expired, exp, opts)
      {ended, events}
    else
      {war, []}
    end
  end

  def advance(war, %DateTime{}, _opts), do: {war, []}

  @doc "为进行中的战争续缴下一周期费用，顺延 `expires_at`。"
  @spec renew(map(), DateTime.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def renew(war, now_utc, opts \\ [])

  def renew(%{state: :active, expires_at: %DateTime{} = exp} = war, %DateTime{} = now_utc, opts) do
    if DateTime.compare(now_utc, exp) == :lt do
      cycle_s = Keyword.get(opts, :cycle_seconds, @default_cycle_seconds)
      {:ok, %{war | expires_at: DateTime.add(exp, cycle_s, :second)}}
    else
      {:error, :war_already_expired}
    end
  end

  def renew(_war, _now_utc, _opts), do: {:error, :war_not_active}

  @doc "提前或到期终止战争，挂上防重宣冷却期，并在曾激活过敌对时产出解锁事件。"
  @spec end_war(map(), end_reason(), DateTime.t(), keyword()) ::
          {:ok, map(), [tuple()]} | {:error, atom()}
  def end_war(war, reason, now_utc, opts \\ [])

  def end_war(%{state: :ended}, _reason, _now_utc, _opts), do: {:error, :war_already_ended}

  def end_war(%{state: prev_state} = war, reason, %DateTime{} = now_utc, opts)
      when reason in [:upkeep_expired, :war_hq_destroyed, :surrendered, :retracted, :ineligible] do
    cooldown_s = Keyword.get(opts, :cooldown_seconds, @default_cooldown_seconds)

    ended = %{
      war
      | state: :ended,
        ended_at: now_utc,
        end_reason: reason,
        cooldown_until: DateTime.add(now_utc, cooldown_s, :second)
    }

    events =
      if prev_state == :active do
        [{:unlock_hostile_standings, war.attacker_org_id, war.defender_org_id}]
      else
        []
      end

    {:ok, ended, events}
  end

  @doc "判断已结束的战争在 `now_utc` 时刻是否仍处于防重宣冷却期。"
  @spec in_cooldown?(map(), DateTime.t()) :: boolean()
  def in_cooldown?(%{state: :ended, cooldown_until: %DateTime{} = until}, %DateTime{} = now_utc) do
    DateTime.compare(now_utc, until) == :lt
  end

  def in_cooldown?(_war, _now_utc), do: false
end
