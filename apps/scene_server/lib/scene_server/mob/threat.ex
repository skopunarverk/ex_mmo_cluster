defmodule SceneServer.Mob.Threat do
  @moduledoc "感知、威胁衰减与选敌。身份包含实体、纪元和生命代次，时间由 Scene 提供。"

  defstruct awareness: %{},
            entries: %{},
            current_target: nil,
            last_switch_ms: nil,
            forced_target: nil

  @type target_key :: {non_neg_integer(), non_neg_integer(), pos_integer()}
  @type t :: %__MODULE__{
          current_target: target_key() | nil,
          entries: %{target_key() => map()},
          awareness: %{target_key() => %{score: float(), pos: {number(), number(), number()}}}
        }

  @doc "无目标、无警戒的初态。"
  def new, do: %__MODULE__{}
  @doc "按强度及身份确定达到警戒线的来源坐标。"
  def alert_pos(t) do
    case strongest(t) do
      %{score: score, pos: pos} when score >= 40 -> pos
      _ -> nil
    end
  end

  defp strongest(t) do
    case Enum.max_by(t.awareness, fn {key, v} -> {v.score, key} end, fn -> nil end) do
      nil -> nil
      {_, v} -> v
    end
  end

  @doc "最大警戒值。"
  def max_awareness(t) do
    case strongest(t) do
      nil -> 0.0
      v -> v.score
    end
  end

  @doc "已产生仇恨，包含尚未选敌的本步受击。"
  def engaged?(t), do: map_size(t.entries) > 0

  @doc "输入本步感官范围内及有记忆的存活身份投影。只更新确实感知的位置，静默目标只衰减分数。"
  def sense(_, _, _, _, _, _, dt) when not is_number(dt) or dt <= 0, do: {:error, :invalid_dt}

  def sense(t, s, pos, yaw, observations, now, dt) do
    # 同一身份的分数与最后一次真实感知位置一起更新、衰减和移除。
    Enum.reduce(observations, %{t | awareness: %{}}, fn {key, o}, acc ->
      gain = signal(s, pos, yaw, o, o.distance_m)
      previous = t.awareness[key]

      cond do
        gain > 0 ->
          value = min(100.0, if(previous, do: previous.score, else: 0.0) + gain * dt)
          acc = put_in(acc.awareness[key], %{score: value, pos: o.pos})

          cond do
            Map.has_key?(acc.entries, key) ->
              put_in(acc.entries[key].last_seen_ms, now)

            value >= 100 and s.temperament != :timid and o.hostile? ->
              put_score(acc, key, 10.0, now)

            true ->
              acc
          end

        previous != nil and previous.score > 14 * dt ->
          put_in(acc.awareness[key], %{previous | score: previous.score - 14 * dt})

        true ->
          acc
      end
    end)
  end

  defp signal(s, {x, _, z}, yaw, o, d) do
    {tx, _, tz} = o.pos
    dx = tx - x
    dz = tz - z
    facing = dx * :math.cos(yaw) + dz * :math.sin(yaw)
    range = if o.visibility, do: s.vision_range_m * o.visibility, else: 0.0

    visible =
      range > 0 and not o.occluded? and d <= range and
        facing >=
          :math.sqrt(dx * dx + dz * dz) * :math.cos(s.vision_half_angle_deg * :math.pi() / 180)

    vision = if visible, do: 28 + 92 * (1 - d / range), else: 0.0

    hearing =
      if d < s.hearing_range_m,
        do: 65 * o.noise_level * (1 - d / s.hearing_range_m),
        else: 0.0

    # 近距侧后方存在感感知：仅补盲区（正面未看见且非浓雾/无遮挡、4.5 m 内），不叠加正面视觉增益。
    presence =
      if not visible and not o.occluded? and is_number(o.visibility) and o.visibility > 0.0 and
           d < 4.5,
         do: 45.0 * o.visibility * (1.0 - d / 4.5),
         else: 0.0

    vision + hearing + presence
  end

  @doc "正伤害立即建立威胁。"
  def add_damage_threat(t, key, amount, pos, now) when is_number(amount) and amount > 0 do
    put_score(put_in(t.awareness[key], %{score: 100.0, pos: pos}), key, amount * 1.0, now)
  end

  def add_damage_threat(_, _, _, _, _), do: {:error, :invalid_amount}

  @doc "治疗威胁由患者的交战者均分。"
  def add_heal_threat(t, key, amount, count, now)
      when is_number(amount) and amount > 0 and is_integer(count) and count > 0,
      do: put_score(t, key, amount * 0.5 / count, now)

  def add_heal_threat(_, _, _, _, _), do: {:error, :invalid_amount}

  @doc "受援者获得初始威胁。"
  def assist(t, key, now), do: put_score(t, key, 8.0, now)

  defp put_score(t, key, delta, now) do
    entry = %{score: delta, last_seen_ms: now}

    %{
      t
      | entries:
          Map.update(t.entries, key, entry, fn old -> %{entry | score: old.score + delta} end)
    }
  end

  @doc "嘲讽立即置顶并锁定到指定时刻。"
  def taunt(t, key, lock, now) do
    top = Enum.reduce(t.entries, 0.0, fn {_, e}, v -> max(v, e.score) end)
    entry = %{score: top * 1.1 + 1, last_seen_ms: now}

    %{
      t
      | entries: Map.put(t.entries, key, entry),
        current_target: key,
        last_switch_ms: now,
        forced_target: {key, now + lock}
    }
  end

  @doc "用当步存活身份与距离清退失联者，逐个筛掉未过门槛的挑战者再选最高分。"
  def tick(_, _, _, _, dt) when not is_number(dt) or dt <= 0, do: {:error, :invalid_dt}

  def tick(t, s, alive, now, dt) do
    decay = :math.pow(0.5, dt / 8)

    entries =
      for {key, e} <- t.entries,
          is_map_key(alive, key),
          age = now - e.last_seen_ms,
          age <= 12_000,
          into: %{} do
        score = if age > 2000, do: e.score * decay, else: e.score
        {key, %{e | score: score}}
      end

    forced =
      case t.forced_target do
        {key, until} when until > now and is_map_key(entries, key) -> {key, until}
        _ -> nil
      end

    valid = %{
      t
      | entries: entries,
        awareness: Map.take(t.awareness, Map.keys(alive)),
        forced_target: forced
    }

    key = select(valid, s, alive, now)

    if key == t.current_target,
      do: valid,
      else: %{valid | current_target: key, last_switch_ms: now}
  end

  defp select(%{entries: entries}, _, _, _) when map_size(entries) == 0, do: nil
  defp select(%{forced_target: {key, _}}, _, _, _), do: key

  defp select(t, s, alive, now) do
    current = t.entries[t.current_target]

    if current && now - t.last_switch_ms < 1500 do
      t.current_target
    else
      candidates =
        for {key, e} <- t.entries,
            threshold = if(alive[key].distance_m <= s.melee_range_m + 0.8, do: 110, else: 130),
            is_nil(current) or e.score * 100 > current.score * threshold,
            do: {e.score, key}

      {_, key} = Enum.max(candidates, fn -> {nil, t.current_target} end)
      key
    end
  end

  @doc "按分数降序导出前 k 项。"
  def top_entries(t, k \\ 3) do
    t.entries
    |> Enum.sort_by(fn {key, e} -> {e.score, key} end, :desc)
    |> Enum.take(k)
    |> Enum.map(fn {key, e} -> {key, Float.round(e.score, 2)} end)
  end
end
