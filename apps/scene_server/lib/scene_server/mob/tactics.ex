defmodule SceneServer.Mob.Tactics do
  @moduledoc "先判定硬状态，再按本帧目标分配近战槽位和共享令牌，最后对合法行为评分。"
  alias SceneServer.Mob.{Body, Geometry}
  import SceneServer.Mob.Geometry, only: [distance: 2]
  @slots 6
  @tokens 2

  @doc "冻结本步状态、原因和按目标累计的不可达时间。"
  def classify(
        %{mob: m, species: s, target: target, danger: danger, alert_pos: alert_pos},
        pack_broken?,
        now,
        dt
      ) do
    home = distance(m.home_pos, m.pos)

    cond do
      m.state == :evade and home <= 1.5 ->
        {:idle, :home_reached, nil}

      m.state == :evade ->
        {:evade, m.leash_reason, m.unreachable}

      danger != nil ->
        {:flee, :heat, nil}

      s.temperament == :timid and (target != nil or alert_pos != nil) ->
        {:flee, :timid, nil}

      target != nil ->
        combat(m, s, target, home, pack_broken?, now, dt)

      m.state in [:combat, :flee] and home > s.leash_radius_m * 0.4 ->
        {:evade, :no_targets, nil}

      alert_pos != nil ->
        {:alert, :alert, nil}

      true ->
        {:idle, :idle, nil}
    end
  end

  defp combat(m, s, t, home, pack_broken?, now, dt) do
    life = Body.life(m.body, s)

    cond do
      home > s.leash_radius_m and
          (is_nil(m.last_combat_contact_ms) or now - m.last_combat_contact_ms >= s.leash_grace_ms) ->
        {:evade, :distance, nil}

      match?({:unavailable, _}, t.nav_status) ->
        {:combat, :waiting, m.unreachable}

      t.fire_blocked? or (t.nav_status == :no_path and not ranged?(s, t)) ->
        blocked(m, s, t.key, dt)

      life <= s.flee_life_threshold or (s.cowardice >= 0.5 and pack_broken? and life <= 60) ->
        {:flee, :morale, nil}

      true ->
        # 仅保留同一目标已有阻断计时，无槽轮休时暂停累计而不清零；换目标立即归零。
        same_clock =
          case m.unreachable do
            {key, _} = clock when key == t.key -> clock
            _ -> nil
          end

        {:combat, :ready, same_clock}
    end
  end

  @doc "连续阻断只对同一个目标或回巢生效。任何成功推进都会清除上一次阻断。"
  def blocked(m, s, destination, dt) do
    ms =
      case m.unreachable do
        {^destination, elapsed} -> elapsed + dt * 1000
        _ -> dt * 1000
      end

    expired = ms >= s.unreachable_timeout_ms

    case {destination, expired} do
      {:home, true} -> {:idle, :evade_aborted, nil}
      {:home, false} -> {:evade, m.leash_reason, {:home, ms}}
      {_, true} -> {:evade, :unreachable, nil}
      {_, false} -> {:combat, :blocked, {destination, ms}}
    end
  end

  @doc "先保留前摇令牌。仅实际新发证推进该目标游标，空转步不改变攻击顺序。"
  def assign_slots_and_tokens(frames, cursors, tick, now) do
    frames
    |> Enum.filter(&(&1.reason == :ready or &1.mob.attack.phase == :windup))
    |> Enum.group_by(& &1.target.key)
    |> Enum.reduce({%{}, cursors}, fn {key, group}, {assignments, cursors} ->
      cursor = Map.get(cursors, key, 0)

      # 出手按实际获证者轮转。剩余走位者独立轮用侧槽，即使无人能出手也要让远处同伴接近。
      {fighters, movers} =
        group
        |> Enum.sort_by(& &1.mob.id)
        |> Enum.map(&{&1, candidates(&1, now)})
        |> Enum.split_with(fn {f, attacks} -> f.mob.attack.phase == :windup or attacks != [] end)

      {busy, ready} = Enum.split_with(fighters, fn {f, _} -> f.mob.attack.phase == :windup end)
      {before_cursor, after_cursor} = Enum.split_while(ready, fn {f, _} -> f.mob.id <= cursor end)
      ordered = busy ++ after_cursor ++ before_cursor ++ rotate_movers(movers, tick)

      initial = {assignments, Enum.to_list(0..(@slots - 1)), @tokens, nil}
      {assignments, _, _, last} = Enum.reduce(ordered, initial, &assign/2)
      {assignments, if(last, do: Map.put(cursors, key, last), else: cursors)}
    end)
  end

  defp rotate_movers([], _), do: []

  defp rotate_movers(movers, tick) do
    {front, back} = Enum.split(movers, rem(tick, length(movers)))
    back ++ front
  end

  defp candidates(%{mob: %{attack: %{phase: :idle, cooldowns: cooldowns}}} = f, now) do
    for {name, spec} <- f.species.attacks,
        not is_map_key(cooldowns, name) or cooldowns[name] <= now,
        f.target.distance_m <= spec.range_m,
        legal?(name, f.target),
        do: name
  end

  defp candidates(_, _), do: []

  defp assign({%{mob: %{attack: %{phase: :windup}} = m}, _}, {map, slots, left, last}) do
    {Map.put(map, m.id, %{slot_index: m.slot_index}), List.delete(slots, m.slot_index), left - 1,
     last}
  end

  defp assign({f, candidates}, {map, slots, left, last}) do
    ranged = is_map_key(f.species.attacks, :ranged_cast)

    {index, pos, free} =
      if ranged or slots == [] do
        {nil, nil, slots}
      else
        i = Enum.min_by(slots, &distance(f.mob.pos, slot(f.target.pos, &1)))
        {i, slot(f.target.pos, i), List.delete(slots, i)}
      end

    attacks = if left > 0 and (ranged or index != nil), do: candidates, else: []

    # 只有实际胜出的攻击才占证，后撤等移动选择把本步机会留给下一位。
    {action, _, _} = decision = choose(f, pos, attacks)
    info = %{slot_index: index, decision: decision}
    map = Map.put(map, f.mob.id, info)
    if action in attacks, do: {map, free, left - 1, f.mob.id}, else: {map, free, left, last}
  end

  defp slot({x, y, z}, i) do
    a = 2 * :math.pi() * i / @slots
    {x + 2 * :math.cos(a), y, z + 2 * :math.sin(a)}
  end

  @doc "返回动作、移动目的地和候选评分。攻击本身不发起追逐。"
  def decide(%{mob: %{attack: %{phase: :windup, name: name}}}, _), do: {name, nil, %{}}

  def decide(_, %{decision: decision}), do: decision

  def decide(f, nil), do: movement(f)

  defp choose(%{mob: %{attack: %{phase: :recovery}}}, _, _), do: {:hold_position, nil, %{}}

  defp choose(f, slot_pos, attacks) do
    s = f.species
    t = f.target

    {move, goal, weight} =
      cond do
        t.nav_status != :ok ->
          {:hold_position, nil, 0.15}

        is_map_key(s.attacks, :ranged_cast) and t.distance_m < 5 ->
          {:kite_back, Geometry.away(f.mob.pos, t.pos), 0.92 - 0.06 * t.distance_m}

        slot_pos != nil and distance(f.mob.pos, slot_pos) > 0.1 ->
          {:flank_slot, slot_pos, 0.55}

        is_map_key(s.attacks, :ranged_cast) and t.distance_m > s.preferred_range_m ->
          {:approach, t.pos, 0.55}

        true ->
          {:hold_position, nil, 0.15}
      end

    # 将移动作为首个候选。逐招比较并保留可观察的同一份评分。
    last = f.mob.last_action
    weight = weighted(move, weight, last)

    {{_, action}, scores} =
      Enum.reduce(attacks, {{weight, move}, %{move => weight}}, fn a, {best, scores} ->
        value = weighted(a, score(a, s, t), last)
        {max(best, {value, a}), Map.put(scores, a, value)}
      end)

    {action, if(action == move, do: goal), scores}
  end

  defp weighted(a, value, a), do: value * 1.15
  defp weighted(_, value, _), do: value

  defp movement(f) do
    m = f.mob

    {action, goal} =
      case f.state do
        :evade ->
          {:return_home, m.home_pos}

        :flee ->
          source =
            cond do
              f.reason == :heat -> f.danger.pos
              f.reason == :timid and f.alert_pos != nil -> f.alert_pos
              true -> f.target.pos
            end

          {if(f.reason == :heat, do: :flee_heat, else: :flee_threat),
           Geometry.away(m.pos, source)}

        :alert ->
          {:investigate, f.alert_pos}

        :combat ->
          {:hold_position, nil}

        :idle ->
          {:hold_position, nil}
      end

    {action, goal, %{}}
  end

  defp ranged?(s, t),
    do:
      is_map_key(s.attacks, :ranged_cast) and not t.occluded? and
        t.distance_m <= s.max_attack_range_m

  defp legal?(_, %{occluded?: true}), do: false
  defp legal?(:interrupt_cast, t), do: t.casting?
  defp legal?(:ranged_cast, _), do: true
  defp legal?(:melee_attack, t), do: t.nav_status == :ok
  defp legal?(a, t) when a in [:charge, :pounce], do: t.nav_status == :ok and t.distance_m >= 3.5

  defp score(:interrupt_cast, _, _), do: 0.96
  defp score(:ranged_cast, _, t), do: if(t.distance_m >= 5, do: 0.82, else: 0.35)

  defp score(:melee_attack, s, _),
    do: if(is_map_key(s.attacks, :ranged_cast), do: 0.55, else: 0.85)

  defp score(:charge, _, _), do: 0.84
  defp score(:pounce, _, t), do: if(t.casting?, do: 0.90, else: 0.78)
end
