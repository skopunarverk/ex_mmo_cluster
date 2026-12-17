defmodule MmoContracts.Consumables do
  @moduledoc "消耗品规格、同组刷新、在线倒计时和角色物性合成的纯契约。"
  alias MmoContracts.Session
  @limit 16
  @doc "Atwater 蛋白质热量系数，目录准入与身体入账共用。"
  def protein_atwater_j_per_g, do: 4 * 4186.8

  @doc "客户端 UTF-8 转换器不接纳 U+FFFE 与 U+FFFF。"
  def valid_text?(s),
    do: is_binary(s) and String.valid?(s) and not String.contains?(s, ["\uFFFE", "\uFFFF"])

  @doc "每角色最大持续效果数，线协议与存档共用。"
  def limit, do: @limit

  @ranges [
    duration_s: {0.0, 3600.0},
    cooldown_s: {0.0, 600.0},
    protein_g: {0.0, 100.0},
    energy_j: {0.0, 50_000_000.0},
    heal_rate_mult: {1.0, 4.0},
    warmth_clo_bonus: {0.0, 4.0},
    heat_resist_bonus_pct: {0.0, 50.0},
    armor_bonus: {0.0, 80.0},
    coherence_bonus: {0.0, 3.0}
  ]
  @doc "接纳目录中的消耗品行，统一转成原子字段与双精度秒数。"
  def compile!(row) when is_map(row) do
    spec = %{
      effect_id: row["effect_id"],
      effect_name: row["effect_name"],
      clear_daze: Map.get(row, "clear_daze", false),
      clear_weakness: Map.get(row, "clear_weakness", false)
    }

    unless valid_id?(spec.effect_id) and valid_name?(spec.effect_name) and
             is_boolean(spec.clear_daze) and is_boolean(spec.clear_weakness),
           do: raise(ArgumentError, "消耗品效果标识、名称或清除标志非法")

    result =
      Enum.reduce(@ranges, spec, fn {key, {lo, hi}}, acc ->
        value =
          Map.get(
            row,
            Atom.to_string(key),
            if(key in [:duration_s, :cooldown_s], do: nil, else: lo)
          )

        unless is_number(value) and value >= lo and value <= hi,
          do: raise(ArgumentError, "消耗品字段非法 #{key}")

        Map.put(acc, key, value / 1)
      end)

    if result.energy_j < result.protein_g * protein_atwater_j_per_g(),
      do: raise(ArgumentError, "消耗品总能量低于蛋白质能量")

    result
  end

  def compile!(_), do: raise(ArgumentError, "缺失消耗品规格")

  @doc "效果组标识为一至三十二字节的小写 ASCII 字母、数字或下划线。"
  def valid_id?(id),
    do: is_binary(id) and byte_size(id) in 1..32 and Regex.match?(~r/\A[a-z0-9_]+\z/, id)

  @doc "效果名按 UTF-8 字节限长。"
  def valid_name?(s),
    do: is_binary(s) and byte_size(s) in 1..64 and valid_text?(s) and String.trim(s) != ""

  @doc "冷加载校验冻结规格及离线暂停的计时器，不反查可变目录。"
  def validate_saved!(buffs, cooldowns) do
    if map_size(buffs) > @limit, do: raise(ArgumentError, "存档增益超限")

    Enum.each(buffs, fn {id, spec} ->
      raw = Map.delete(spec, :remaining_s)
      compiled = compile!(Map.new(raw, fn {k, v} -> {Atom.to_string(k), v} end))

      unless compiled === raw and id == spec.effect_id and is_float(spec.remaining_s) and
               spec.remaining_s > 0 and spec.remaining_s <= spec.duration_s,
             do: raise(ArgumentError, "存档增益非法")
    end)

    Enum.each(cooldowns, fn {id, t} ->
      unless valid_id?(id) and is_float(t) and t > 0 and t <= 600,
        do: raise(ArgumentError, "存档冷却非法")
    end)
  end

  @doc "容量只限制新增的持续效果。"
  def available?(active, id), do: map_size(active) < @limit or Map.has_key?(active, id)

  @doc "同组采用最新规格并重置剩余秒数。瞬时使用不占持续效果槽。"
  def apply_buff(active, spec) do
    cond do
      spec.duration_s == 0 ->
        active

      available?(active, spec.effect_id) ->
        Map.put(active, spec.effect_id, Map.put(spec, :remaining_s, spec.duration_s))

      true ->
        {:error, :too_many_effects}
    end
  end

  @doc "推进在线游戏秒，到期移除。"
  def tick(active, dt) when is_number(dt) and dt >= 0 do
    for {id, e} <- active,
        e.remaining_s > dt,
        into: %{},
        do: {id, %{e | remaining_s: e.remaining_s - dt}}
  end

  @doc "促愈倍率取最大值，其余增益按属性封顶。"
  def summarize(active) do
    entries = Map.values(active)
    sum = fn field, cap -> min(cap, Enum.reduce(entries, 0.0, &(Map.fetch!(&1, field) + &2))) end

    %{
      total_heal_rate_mult: Enum.reduce(entries, 1.0, &max(&1.heal_rate_mult, &2)),
      total_warmth_clo_bonus: sum.(:warmth_clo_bonus, 6.0),
      total_heat_resist_bonus_pct: sum.(:heat_resist_bonus_pct, 50.0),
      total_armor_bonus: sum.(:armor_bonus, 120.0),
      total_coherence_bonus: sum.(:coherence_bonus, 4.0)
    }
  end

  @doc "有序投影用于控制流；即时营养、冷却和清除标志不下行。"
  def state(identity, active) do
    entries = for {_, spec} <- Enum.sort(active), do: struct(Session.ActiveEffectEntry, spec)

    struct!(
      Session.ActiveEffectsState,
      Map.merge(summarize(active), %{
        identity: identity,
        request_id: 0,
        ok: 1,
        reason: "ok",
        effects: entries
      })
    )
  end

  @doc "不改变原装备；按三等份加甲，原伤害倍率 s=100/(100+A)，加甲后为 s/(1+s·增量/100)。"
  def combine(mods, active) when map_size(active) == 0, do: mods

  def combine(mods, active) do
    summary = summarize(active)

    %{
      mods
      | clothing_m2_k_per_w: mods.clothing_m2_k_per_w + 0.155 * summary.total_warmth_clo_bonus,
        contact_heat_factor:
          max(0.15, mods.contact_heat_factor - summary.total_heat_resist_bonus_pct / 100),
        part_damage_scales:
          Map.new(mods.part_damage_scales, fn {p, s} ->
            {p, s / (1 + s * summary.total_armor_bonus / 300)}
          end),
        coherence_bonus: mods.coherence_bonus + summary.total_coherence_bonus
    }
  end
end
