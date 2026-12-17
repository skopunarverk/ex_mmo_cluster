defmodule MmoContracts.SovereigntyHub do
  @moduledoc """
  全局系统功能（Sov-4）：零安实体主权核心（SovHub / 界碑）纯状态机与燃料后勤公式（SSOT）。

  依据：`docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md` §5.2 B
  （借鉴 EVE Online Equinox 实体主权核心 + 物资/能量维护 + 固定攻防时段）。

  设计不变量：
  - 纯函数、零数据库、零系统时钟依赖，全部时间推进由显式 `now_utc` 驱动，停服任意时长后一次 `advance/3`
    即可确定性推演到终态，杜绝幽灵主权；
  - 燃料消耗严格采用整数阶梯公式，同联盟控制的片区越多单座能耗越高，自然限制寡头圈地；
  - 修改易伤时段需经 48h 公示延迟生效，防止临战秒改窗口逃避攻防。
  """

  @type hub_state :: :anchoring | :active | :low_fuel | :contested | :transferring | :expired
  @type window :: %{start_hour_utc: 0..23, duration_hours: 1..6}
  @type event ::
          {:activate_sovereignty, pos_integer()}
          | :entered_low_fuel
          | {:revoke_sovereignty, pos_integer(), :fuel_exhausted | :core_destroyed}
          | :contest_defended
          | :window_updated

  @anchoring_seconds 24 * 3_600
  @low_fuel_grace_seconds 72 * 3_600
  @window_change_notice_seconds 48 * 3_600
  @default_base_hourly_fuel 100
  @default_window %{start_hour_utc: 12, duration_hours: 2}

  @doc "按 32 米行政单元数区分小型前哨、标准领地和核心大领。"
  def territory_scale_tier(n) when is_integer(n) and n >= 0 do
    cond do
      n < 200 -> :outpost
      n <= 360 -> :domain
      true -> :heartland
    end
  end

  @doc "每小时固定基座加每八格一单位；无格数时沿用默认账单。"
  def base_hourly_fuel_for_units(0), do: @default_base_hourly_fuel
  def base_hourly_fuel_for_units(n) when is_integer(n) and n > 0, do: 24 + div(n + 7, 8)

  @doc "只有锚定中、断供或争夺中的核心允许物理破坏。"
  def core_vulnerable?(%{state: state}), do: state in [:anchoring, :low_fuel, :contested]

  @doc "核心使用 priv/voxim_materials.json 的实体石材 stone（阻挡移动）。"
  def core_voxel_material, do: 11

  @doc "默认攻防易伤窗口（UTC 12:00 起 2 小时 = 北京时间 20:00–22:00）。"
  @spec default_window() :: window()
  def default_window, do: @default_window

  @doc """
  边际递增每小时燃料维护成本（整数计算，零浮点漂移）：
  - 第 1 座：`1.00 × base`
  - 每多控制 1 座：`+0.25 × base`（第 5 座 `2.00 × base`，第 9 座 `3.00 × base`）
  """
  @spec hourly_fuel_cost(pos_integer(), pos_integer()) :: pos_integer()
  def hourly_fuel_cost(alliance_hub_count, base_cost \\ @default_base_hourly_fuel)
      when is_integer(alliance_hub_count) and alliance_hub_count >= 1 and is_integer(base_cost) and
             base_cost > 0 do
    multiplier_pct = 100 + 25 * (alliance_hub_count - 1)
    div(base_cost * multiplier_pct, 100)
  end

  @doc "校验易伤窗口配置合法性（`start_hour_utc: 0..23`, `duration_hours: 1..6`）。"
  @spec valid_window?(term()) :: boolean()
  def valid_window?(%{start_hour_utc: s, duration_hours: d})
      when is_integer(s) and s >= 0 and s <= 23 and is_integer(d) and d >= 1 and d <= 6,
      do: true

  def valid_window?(_), do: false

  @doc "判定给定 UTC 时刻是否处于易伤窗口内（精确支持跨午夜窗口，如 23:00 持续 2 小时）。"
  @spec in_vulnerability_window?(window(), DateTime.t()) :: boolean()
  def in_vulnerability_window?(
        %{start_hour_utc: start_h, duration_hours: dur_h},
        %DateTime{} = dt
      )
      when is_integer(start_h) and is_integer(dur_h) do
    sec_of_day = dt.hour * 3_600 + dt.minute * 60 + dt.second
    start_sec = start_h * 3_600
    dur_sec = dur_h * 3_600
    end_sec = start_sec + dur_sec

    if end_sec <= 86_400 do
      sec_of_day >= start_sec and sec_of_day < end_sec
    else
      sec_of_day >= start_sec or sec_of_day < end_sec - 86_400
    end
  end

  @doc "构造一座处于 `:anchoring` 锚定公示期的新主权核心记录。"
  @spec new(map()) :: map()
  def new(attrs) when is_map(attrs) do
    now = Map.get(attrs, :now_utc) || DateTime.utc_now()
    anchor_sec = Map.get(attrs, :anchoring_seconds, @anchoring_seconds)
    window = normalize_window(Map.get(attrs, :vulnerability_window, @default_window))

    %{
      id: Map.get(attrs, :id),
      world_id: Map.fetch!(attrs, :world_id),
      zone_id: Map.fetch!(attrs, :zone_id),
      alliance_id: Map.fetch!(attrs, :alliance_id),
      anchor: Map.fetch!(attrs, :anchor),
      state: :anchoring,
      fuel_units: max(Map.get(attrs, :fuel_units, 0), 0),
      fuel_remainder: 0,
      base_hourly_fuel: Map.get(attrs, :base_hourly_fuel, @default_base_hourly_fuel),
      fuel_updated_at: now,
      next_transition_at: DateTime.add(now, anchor_sec, :second),
      vulnerability_window: window,
      pending_window: nil,
      window_effective_at: nil,
      contest_attacker_id: nil
    }
  end

  @doc """
  确定性推进主权核心状态到 `now_utc`（自动处理公示易伤窗口生效、锚定激活、边际燃料扣除、
  断供预警与 72h 到期失效、以及攻防窗口期满守方胜出），返回 `{updated_hub, events}`。
  """
  @spec advance(map(), DateTime.t(), pos_integer()) :: {map(), [event()]}
  def advance(hub, %DateTime{} = now_utc, alliance_hub_count)
      when is_map(hub) and is_integer(alliance_hub_count) and alliance_hub_count >= 1 do
    {hub, win_events} = apply_pending_window(hub, now_utc)
    do_advance(hub, now_utc, alliance_hub_count, win_events)
  end

  @doc "按当前联盟规模把本段终点收窄到下一次状态变化。只在本段内构造燃尽时间，避免超长库存越过日期上界。"
  @spec segment_end(map(), pos_integer(), DateTime.t()) :: DateTime.t()
  def segment_end(%{state: :active} = hub, count, limit) do
    seconds = depletion_seconds(hub, hourly_fuel_cost(count, hub.base_hourly_fuel))

    if seconds <= DateTime.diff(limit, hub.fuel_updated_at, :second),
      do: DateTime.add(hub.fuel_updated_at, seconds, :second),
      else: limit
  end

  def segment_end(%{state: :contested, fuel_units: 0} = hub, _, limit) do
    Enum.min([limit, hub.next_transition_at, low_fuel_deadline(hub)], DateTime)
  end

  def segment_end(%{state: state, next_transition_at: %DateTime{} = due}, _, limit)
      when state in [:anchoring, :low_fuel, :contested], do: Enum.min([due, limit], DateTime)

  def segment_end(_, _, limit), do: limit

  defp depletion_seconds(hub, rate),
    do: div(hub.fuel_units * 3_600 - hub.fuel_remainder + rate - 1, rate)

  defp low_fuel_deadline(hub),
    do: DateTime.add(hub.fuel_updated_at, @low_fuel_grace_seconds, :second)

  @doc "向主权核心补充燃料；若当前处于 `:low_fuel` 断供预警且补充后余量 > 0，立即恢复 `:active`。"
  @spec refuel(map(), pos_integer(), DateTime.t()) :: {:ok, map()} | {:error, atom()}
  def refuel(%{state: :expired}, _amount, _now), do: {:error, :hub_expired}

  def refuel(hub, amount, %DateTime{} = now_utc)
      when is_integer(amount) and amount > 0 do
    new_fuel = hub.fuel_units + amount

    updated =
      case hub.state do
        :low_fuel ->
          %{
            hub
            | state: :active,
              fuel_units: new_fuel,
              fuel_updated_at: now_utc,
              next_transition_at: nil
          }

        _ ->
          %{hub | fuel_units: new_fuel}
      end

    {:ok, updated}
  end

  def refuel(_hub, _amount, _now), do: {:error, :invalid_fuel_amount}

  @doc "预约修改攻防易伤窗口（须提前 48h 公示生效，防临战逃避攻城）。"
  @spec schedule_window_change(map(), window(), DateTime.t()) :: {:ok, map()} | {:error, atom()}
  def schedule_window_change(%{state: :expired}, _window, _now), do: {:error, :hub_expired}

  def schedule_window_change(hub, new_window, %DateTime{} = now_utc) do
    if valid_window?(new_window) do
      {:ok,
       %{
         hub
         | pending_window: new_window,
           window_effective_at: DateTime.add(now_utc, @window_change_notice_seconds, :second)
       }}
    else
      {:error, :invalid_vulnerability_window}
    end
  end

  @doc "敌对联盟在易伤窗口内发起主权争夺（切换 `:contested`，窗口期满未被毁则守方胜出）。"
  @spec start_contest(map(), pos_integer(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def start_contest(hub, attacker_alliance_id, now_utc, opts \\ [])

  def start_contest(%{alliance_id: same}, same, _now, _opts),
    do: {:error, :cannot_contest_own_hub}

  def start_contest(%{state: state} = hub, attacker_alliance_id, %DateTime{} = now_utc, opts)
      when state in [:active, :low_fuel] and is_integer(attacker_alliance_id) and
             attacker_alliance_id > 0 do
    if in_vulnerability_window?(hub.vulnerability_window, now_utc) do
      contest_sec =
        Keyword.get(opts, :contest_seconds, hub.vulnerability_window.duration_hours * 3_600)

      {:ok,
       %{
         hub
         | state: :contested,
           contest_attacker_id: attacker_alliance_id,
           next_transition_at: DateTime.add(now_utc, contest_sec, :second)
       }}
    else
      {:error, :outside_vulnerability_window}
    end
  end

  def start_contest(%{state: :contested}, _attacker, _now, _opts),
    do: {:error, :already_contested}

  def start_contest(_hub, _attacker, _now, _opts), do: {:error, :hub_not_contestable}

  @doc "主权核心体素结构被物理摧毁时的权威结算：立即转 `:expired` 并发出主权剥夺事件（含锚定期）。"
  @spec destroy_core(map(), pos_integer() | nil, DateTime.t()) ::
          {:ok, map(), [event()]} | {:error, atom()}
  def destroy_core(%{state: :expired}, _destroyer, _now), do: {:error, :hub_expired}

  def destroy_core(hub, _destroyer, %DateTime{} = now_utc) do
    updated = %{
      hub
      | state: :expired,
        fuel_units: 0,
        fuel_remainder: 0,
        fuel_updated_at: now_utc,
        next_transition_at: nil,
        contest_attacker_id: nil
    }

    {:ok, updated, [{:revoke_sovereignty, hub.alliance_id, :core_destroyed}]}
  end

  defp apply_pending_window(%{pending_window: nil} = hub, _now), do: {hub, []}

  defp apply_pending_window(
         %{pending_window: win, window_effective_at: eff} = hub,
         now_utc
       ) do
    if eff != nil and DateTime.compare(now_utc, eff) != :lt do
      {%{hub | vulnerability_window: win, pending_window: nil, window_effective_at: nil},
       [:window_updated]}
    else
      {hub, []}
    end
  end

  defp do_advance(%{state: :expired} = hub, _now, _count, events), do: {hub, Enum.reverse(events)}

  defp do_advance(%{state: :anchoring, next_transition_at: due} = hub, now_utc, count, events) do
    if due != nil and DateTime.compare(now_utc, due) != :lt do
      if hub.fuel_units > 0 do
        next_hub = %{
          hub
          | state: :active,
            fuel_updated_at: due,
            next_transition_at: nil
        }

        do_advance(next_hub, now_utc, count, [{:activate_sovereignty, hub.alliance_id} | events])
      else
        next_hub = %{
          hub
          | state: :low_fuel,
            fuel_updated_at: due,
            next_transition_at: DateTime.add(due, @low_fuel_grace_seconds, :second)
        }

        do_advance(
          next_hub,
          now_utc,
          count,
          [:entered_low_fuel, {:activate_sovereignty, hub.alliance_id} | events]
        )
      end
    else
      {hub, Enum.reverse(events)}
    end
  end

  defp do_advance(%{state: :active} = hub, now_utc, count, events) do
    elapsed = max(DateTime.diff(now_utc, hub.fuel_updated_at, :second), 0)
    hourly = hourly_fuel_cost(count, hub.base_hourly_fuel)

    total = hub.fuel_remainder + elapsed * hourly
    consumed = div(total, 3_600)

    if consumed < hub.fuel_units do
      # 时钟只跨过完整秒，亚秒留在时间轴上；已计费的分子余数始终按旧费率保留。
      updated = %{
        hub
        | fuel_units: hub.fuel_units - consumed,
          fuel_remainder: rem(total, 3_600),
          fuel_updated_at: DateTime.add(hub.fuel_updated_at, elapsed, :second)
      }

      {updated, Enum.reverse(events)}
    else
      depleted_at = DateTime.add(hub.fuel_updated_at, depletion_seconds(hub, hourly), :second)

      depleted = %{
        hub
        | state: :low_fuel,
          fuel_units: 0,
          fuel_remainder: 0,
          fuel_updated_at: depleted_at,
          next_transition_at: DateTime.add(depleted_at, @low_fuel_grace_seconds, :second)
      }

      do_advance(depleted, now_utc, count, [:entered_low_fuel | events])
    end
  end

  defp do_advance(%{state: :low_fuel, next_transition_at: due} = hub, now_utc, _count, events) do
    if due != nil and DateTime.compare(now_utc, due) != :lt do
      expired = %{
        hub
        | state: :expired,
          fuel_units: 0,
          fuel_remainder: 0,
          fuel_updated_at: due,
          next_transition_at: nil
      }

      {expired, Enum.reverse([{:revoke_sovereignty, hub.alliance_id, :fuel_exhausted} | events])}
    else
      {hub, Enum.reverse(events)}
    end
  end

  defp do_advance(%{state: :contested, next_transition_at: due} = hub, now_utc, count, events) do
    grace = low_fuel_deadline(hub)
    out = hub.fuel_units == 0

    if DateTime.compare(now_utc, due) != :lt or (out and DateTime.compare(now_utc, grace) != :lt) do
      defended = %{
        hub
        | state: if(out, do: :low_fuel, else: :active),
          contest_attacker_id: nil,
          fuel_updated_at: if(out, do: hub.fuel_updated_at, else: due),
          next_transition_at: if(out, do: grace)
      }

      do_advance(defended, now_utc, count, [:contest_defended | events])
    else
      {hub, Enum.reverse(events)}
    end
  end

  defp do_advance(hub, _now, _count, events), do: {hub, Enum.reverse(events)}

  defp normalize_window(%{start_hour_utc: s, duration_hours: d} = w)
       when is_integer(s) and is_integer(d) do
    if valid_window?(w), do: w, else: @default_window
  end

  defp normalize_window(%{"start_hour_utc" => s, "duration_hours" => d}) do
    normalize_window(%{start_hour_utc: s, duration_hours: d})
  end

  defp normalize_window(_), do: @default_window
end
