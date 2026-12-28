defmodule SceneServer.Mob.Field do
  @moduledoc """
  单 Scene 野怪纯值场。grid 仅含活体，active_ids 包含所有非休眠活体，
  engaged 按完整目标身份索引威胁表成员。调用方提供同一 Scene 的时间与只读环境。
  """
  alias SceneServer.Mob.{Attack, Body, Geometry, Navigation, Species, Tactics, Threat}
  alias SceneServer.Movement.ToolHit
  import SceneServer.Mob.Geometry, only: [distance: 2]
  @cell_m 32
  @active_m 36
  @ambient_m 72
  @margin_m 4

  import Bitwise
  alias SceneServer.Mob.Spawner

  defstruct next_id: 1,
            scene_id: 0,
            species_catalog: Species.all(),
            loot_enabled: false,
            idle_wander_radius_m: 0.0,
            corpse_retain_ms: 15_000,
            corpses: :queue.new(),
            territories: %{},
            population: %{},
            mobs: %{},
            grid: %{},
            active_ids: MapSet.new(),
            engaged: %{},
            token_cursors: %{},
            pack_attack_at: %{},
            packs: %{},
            pending_calls: :queue.new(),
            tick_count: 0

  @type t :: %__MODULE__{}
  defguardp position(p)
            when is_tuple(p) and tuple_size(p) == 3 and is_number(elem(p, 0)) and
                   is_number(elem(p, 1)) and is_number(elem(p, 2))

  defguardp identity(k)
            when is_tuple(k) and tuple_size(k) == 3 and is_integer(elem(k, 0)) and elem(k, 0) >= 0 and
                   is_integer(elem(k, 1)) and elem(k, 1) >= 0 and is_integer(elem(k, 2)) and
                   elem(k, 2) > 0

  @doc "新建空场。"
  def new(opts \\ []) do
    f =
      struct!(
        __MODULE__,
        Keyword.take(opts, [
          :species_catalog,
          :scene_id,
          :corpse_retain_ms,
          :loot_enabled,
          :idle_wander_radius_m
        ])
      )

    if not is_integer(f.corpse_retain_ms) or f.corpse_retain_ms < 0,
      do: raise(ArgumentError, "无效倒地保留毫秒")

    f
  end

  @doc "安装已解析目录。移除物种不得破坏领地和存量个体，移除招式撤销对应前摇。"
  def put_species(%{species_catalog: catalog} = f, catalog), do: {:ok, f, []}

  def put_species(f, catalog) do
    referenced =
      Enum.find_value(f.territories, fn {_, entry} ->
        unless Map.has_key?(catalog, entry.spec.species_id), do: entry.spec.species_id
      end) ||
        Enum.find_value(f.mobs, fn {_, m} ->
          unless Map.has_key?(catalog, m.species_id), do: m.species_id
        end)

    if referenced do
      {:error, {:species_in_use, referenced}}
    else
      {mobs, events} =
        for {id, m} <- f.mobs,
            m.attack.phase == :windup or map_size(m.attack.cooldowns) > 0,
            reduce: {f.mobs, []} do
          {mobs, events} ->
            {m, events} = Attack.update_skills(m, catalog[m.species_id].attacks, events)
            {Map.put(mobs, id, m), events}
        end

      {:ok, %{f | mobs: mobs, species_catalog: catalog}, events}
    end
  end

  @doc "场内编号编码为全服实体编号。"
  def entity_id(f, id), do: 1 <<< 63 ||| f.scene_id <<< 32 ||| id

  @doc "在保护区外生成野怪。必须提供 protected_fn、yaw 与 now_ms，独居者不传 pack_id。"
  def spawn(f, _, _, _) when f.next_id > 0xFFFFFFFF or f.scene_id not in 0..0x7FFFFFFF,
    do: {:error, :mob_namespace_exhausted}

  def spawn(f, species_id, pos, opts) do
    with {:ok, s} <- Species.fetch(f.species_catalog, species_id),
         %{protected_fn: check, yaw: yaw, now_ms: now}
         when is_function(check, 1) and is_number(yaw) and is_integer(now) and position(pos) <-
           Map.new(opts),
         false <- check.(pos) do
      id = f.next_id
      territory = Keyword.get(opts, :territory_id)

      population =
        if is_nil(territory),
          do: f.population,
          else: Map.update(f.population, territory, 1, &(&1 + 1))

      pack = Keyword.get(opts, :pack_id)

      m = %{
        id: id,
        species_id: s.id,
        pack_id: pack,
        territory_id: territory,
        damage_by_cid: %{},
        last_attacker_cid: nil,
        died_at_ms: nil,
        pos: pos,
        home_pos: pos,
        velocity: {0.0, 0.0, 0.0},
        routes: %{},
        nav_status: nil,
        yaw: yaw,
        lod: :dormant,
        state: :dormant,
        last_action: :sleep,
        last_scores: %{},
        body: Body.new(s, Keyword.take(opts, [:life_generation])),
        threat: Threat.new(),
        ambient_due_ms: now,
        last_combat_contact_ms: nil,
        unreachable: nil,
        leash_reason: nil,
        slot_index: nil,
        wander_goal: nil,
        wander_due_ms: now + 600 + rem(id * 430, 1400),
        attack: Attack.new()
      }

      packs =
        if is_nil(pack),
          do: f.packs,
          else: Map.update(f.packs, pack, {1, 0}, fn {alive, dead} -> {alive + 1, dead} end)

      {:ok,
       %{
         f
         | next_id: id + 1,
           population: population,
           mobs: Map.put(f.mobs, id, m),
           grid: add(f.grid, cell(pos), id),
           packs: packs
       }, id}
    else
      true -> {:error, :protected_area}
      {:unavailable, _} = error -> error
      {:error, _} = error -> error
      _ -> {:error, :invalid_spawn}
    end
  end

  @doc "接纳离散作用。角色来源同时提供身份和坐标，环境省略二者。仅首次成功的回执携带新事件。"
  def apply_effect(f, id, e, now, authorize \\ fn _ -> :accept end)
  def apply_effect(_, _, _, now, _) when not is_integer(now), do: {:error, :invalid_time}

  def apply_effect(f, id, e, now, authorize) do
    with {:ok, m} <- Map.fetch(f.mobs, id),
         {:ok, source} <- source(e),
         s = Species.fetch!(f.species_catalog, m.species_id),
         {:ok, body, receipt} <-
           Body.apply_effect(
             m.body,
             s,
             e,
             fn -> with :accept <- admission(m), do: authorize.(m) end
           ) do
      changed = %{m | body: body}
      changed = if f.loot_enabled, do: credit(changed, e, receipt, s), else: changed

      {changed, interrupts} =
        if body.status != :dead and e.kind == :impact and match?(%{phase: :windup}, m.attack) and
             receipt.applied_delta > s.stagger_trauma_delta do
          Attack.cancel(changed, :stagger, [])
        else
          {changed, []}
        end

      {next, events} =
        cond do
          body.status == :dead ->
            die(f, changed, e.kind, now)

          is_nil(source) ->
            {save(f, %{changed | lod: :active}), []}

          true ->
            {key, pos} = source

            points =
              case e.kind do
                :impact ->
                  receipt.applied_delta * 100 +
                    abs(Map.get(e, :heat_j, 0)) / s.skin_heat_cap_j_k * 2.5

                :heat ->
                  abs(receipt.applied_delta) * 2.5
              end

            # 低于 Hill 起伤阈值的轻微蹭击不产生外伤，但仍记作最低挑衅仇恨，避免 Threat 拒绝 0 分。
            threat = Threat.add_damage_threat(m.threat, key, max(points, 1.0), pos, now)
            {engage(f, %{changed | last_combat_contact_ms: now}, threat, key, pos, :direct), []}
        end

      {:ok, next, Map.put(receipt, :events, interrupts ++ events)}
    else
      :error -> {:error, :not_found}
      {:duplicate, _, receipt} -> {:duplicate, f, Map.put(receipt, :events, [])}
      {:error, _} = error -> error
    end
  end

  # 先把接纳的外伤折回等效毫焦，再与热量按共同分母累计，避免拆分命中留下浮点尾差。
  @heat_per_trauma_mj 100_000_000
  defp credit(m, %{controller: :player} = e, r, s) do
    cid =
      case e do
        %{source_key: {cid, _, _}} -> cid
        _ -> e[:source_cid]
      end

    toughness_mj = round(s.toughness_j * 1000)
    trauma_mj = if e.kind == :impact, do: round(r.applied_delta * toughness_mj), else: 0
    heat_mj = round(max(Map.get(e, :heat_j, 0), 0) * 1000)
    points = trauma_mj * @heat_per_trauma_mj + heat_mj * toughness_mj

    if is_integer(cid) and cid > 0 and points > 0 do
      %{
        m
        | damage_by_cid: Map.update(m.damage_by_cid, cid, points, &(&1 + points)),
          last_attacker_cid: cid
      }
    else
      m
    end
  end

  defp credit(m, _, _, _), do: m

  defp source(%{source_key: k, source_pos: p}) when identity(k) and position(p), do: {:ok, {k, p}}

  defp source(e)
       when is_map(e) and not is_map_key(e, :source_key) and not is_map_key(e, :source_pos),
       do: {:ok, nil}

  defp source(_), do: {:error, :invalid_source}

  @doc "回巢免疫同时约束追踪预检和最终接纳。"
  def admission(%{state: :evade}), do: {:error, :evading}
  def admission(_), do: :accept

  defp fetch_mob(f, id) do
    case f.mobs[id] do
      nil -> {:error, :not_found}
      %{state: :dead} -> {:error, :dead}
      m -> {:ok, m}
    end
  end

  @doc "只向患者的交战者分摊实际治疗量。"
  def apply_heal_event(_, _, _, amount, _, _) when not is_number(amount) or amount <= 0,
    do: {:error, :invalid_amount}

  def apply_heal_event(f, healer, patient, amount, pos, now)
      when identity(healer) and identity(patient) and position(pos) and is_integer(now) do
    ids = Map.get(f.engaged, patient, MapSet.new())
    count = MapSet.size(ids)

    Enum.reduce(ids, f, fn id, acc ->
      m = acc.mobs[id]
      t = Threat.add_heal_threat(m.threat, healer, amount, count, now)
      save(acc, %{m | threat: t})
    end)
  end

  def apply_heal_event(_, _, _, _, _, _), do: {:error, :invalid_source}

  @doc "锁定嘲讽者，换目标立即作废原追逐计时与许可。"
  def taunt(f, id, key, pos, lock, now)
      when identity(key) and position(pos) and is_integer(lock) and lock > 0 and is_integer(now) do
    with {:ok, m} <- fetch_mob(f, id), :accept <- admission(m) do
      t = Threat.taunt(m.threat, key, lock, now)
      f = maybe_call(f, m, :direct, key, pos)
      {updated, events} = set_threat(m, t, :taunt, [])
      {:ok, save(f, %{updated | lod: :active}), Enum.reverse(events)}
    end
  end

  def taunt(_, _, _, _, _, _), do: {:error, :invalid_taunt}

  # 目标变更时立即撤销旧目标的动作与许可，防止惯性跨目标传播。
  defp set_threat(m, t, reason, events) do
    from = m.threat.current_target
    to = t.current_target

    if from == to do
      {%{m | threat: t}, events}
    else
      why = if is_nil(to), do: :target_lost, else: reason
      {m, events} = Attack.cancel(m, why, events)

      updated = %{
        m
        | threat: t,
          routes: %{},
          last_action: :hold_position,
          last_scores: %{},
          slot_index: nil,
          unreachable: nil
      }

      {updated, [{:mob_target_changed, m.id, from, to, reason} | events]}
    end
  end

  # 只由首次自主进战排队。受援路径本身没有转发权。
  defp engage(f, m, t, key, pos, origin) do
    f = maybe_call(f, m, origin, key, pos)
    save(f, %{m | threat: t, lod: :active})
  end

  defp maybe_call(f, _, :assisted, _, _), do: f

  defp maybe_call(f, m, :direct, key, pos) do
    radius = Species.fetch!(f.species_catalog, m.species_id).assist_radius_m

    if radius > 0 and not Threat.engaged?(m.threat) do
      %{f | pending_calls: :queue.in({m.id, m.pos, radius, key, pos}, f.pending_calls)}
    else
      f
    end
  end

  defp dispatch(f, players, now) do
    Enum.reduce(
      :queue.to_list(f.pending_calls),
      {%{f | pending_calls: :queue.new()}, []},
      fn {caller, center, r, key, pos}, acc ->
        sender = f.mobs[caller]

        if sender.state == :dead or not Map.has_key?(players, key) do
          acc
        else
          for id <- Enum.sort(nearby(f.grid, center, r)), id != caller, reduce: acc do
            {field, events} ->
              m = field.mobs[id]

              group =
                m.species_id == sender.species_id or
                  (sender.pack_id != nil and sender.pack_id == m.pack_id)

              if group and m.state != :evade and not Threat.engaged?(m.threat) and
                   distance(m.pos, center) <= r do
                t = Threat.assist(m.threat, key, now)

                {engage(field, m, t, key, pos, :assisted),
                 [{:call_for_help_accepted, caller, id, key} | events]}
              else
                {field, events}
              end
          end
        end
      end
    )
  end

  @doc "推进一个 Scene 时间步，返回新场和按发生顺序排列的事件。"
  def step(_, _, _, _, dt) when not is_number(dt) or dt <= 0, do: {:error, :invalid_dt}

  def step(f, list, env, now, dt) do
    if is_list(list) and valid_context?(env) and Enum.all?(list, &player?/1) and is_integer(now) do
      players = Map.new(list, &{&1.key, &1})

      if map_size(players) == length(list),
        do: advance(f, players, env, now, dt),
        else: {:error, :duplicate_player}
    else
      {:error, :invalid_context}
    end
  end

  defp player?(%{key: k, pos: p, hostile?: h, noise_level: n, casting?: c})
       when identity(k) and position(p) and is_boolean(h) and is_boolean(c) and is_number(n) and
              n >= 0,
       do: true

  defp player?(_), do: false

  defp valid_context?(
         %{
           air_k: a,
           wind_mps: w,
           visibility: v,
           occluded_fn: o,
           heat_sources: sources
         } = env
       )
       when is_number(a) and a >= 0 and is_number(w) and w >= 0 and is_number(v) and v >= 0 and
              v <= 1 and is_function(o, 2) and (is_list(sources) or is_map(sources)) do
    (is_function(env[:grid_fn], 1) or is_function(env[:grid_fn], 2)) and
      is_integer(env[:max_nodes]) and env.max_nodes > 0 and is_map_key(env, :revision)
  end

  defp valid_context?(_), do: false

  @doc "热源输入的坐标、温度和作用半径是否有效。"
  def valid_heat_sources?(sources) do
    is_list(sources) and
      Enum.all?(sources, fn
        %{pos: p, temp_k: k, radius_m: radius}
        when position(p) and is_number(k) and k >= 0 and is_number(radius) and radius > 0 ->
          true

        _ ->
          false
      end)
  end

  @doc "按 XYZ 建立热源中心索引。网格宽度覆盖最大影响半径与非休眠邻域。"
  def index_heat_sources([]), do: []

  def index_heat_sources(sources) when is_list(sources) do
    width = Enum.max_by(sources, & &1.radius_m).radius_m + @ambient_m + @margin_m + 0.5
    cells = Enum.group_by(Enum.with_index(sources), fn {src, _} -> heat_cell(src.pos, width) end)
    %{width: width, cells: cells, count: length(sources)}
  end

  defp heat_cell({x, y, z}, width), do: {floor(x / width), floor(y / width), floor(z / width)}

  defp local_sources([], _), do: []

  defp local_sources(%{cells: cells, width: w}, pos) do
    {x, y, z} = heat_cell(pos, w)

    # 保留输入顺序，避免相邻格切换改变同时畏惧多个火源时的逃跑方向。
    for i <- (x - 1)..(x + 1),
        j <- (y - 1)..(y + 1),
        k <- (z - 1)..(z + 1),
        bucket = cells[{i, j, k}],
        {src, n} <- bucket,
        d = distance(pos, src.pos),
        d <= src.radius_m + @ambient_m + @margin_m + 0.5,
        do: {n, src, d}
  end

  @escape_boost 1.25
  defp advance(f, players, env, now, dt) do
    # 纯值调用可传原始列表。Runtime 在接纳热源时已经建好索引。
    sources =
      if is_list(env.heat_sources),
        do: index_heat_sources(env.heat_sources),
        else: env.heat_sources

    env = Map.merge(env, %{now: now, heat_sources: sources})
    {f, calls} = dispatch(f, players, now)

    # 只合并邻格与非休眠集合。遍历顺序固定，不让 Map 的内部顺序决定呼救优先级。
    nearby_players =
      for {_, p} <- players,
          id <- nearby(f.grid, p.pos, @ambient_m + @margin_m),
          d = distance(f.mobs[id].pos, p.pos),
          d <= @ambient_m + @margin_m or tracked?(f.mobs[id].threat, p.key),
          reduce: %{} do
        acc -> Map.update(acc, id, [{p, d}], &[{p, d} | &1])
      end

    ids = Enum.sort(MapSet.union(f.active_ids, MapSet.new(Map.keys(nearby_players))))

    {f, sensed, events} =
      Enum.reduce(ids, {f, [], calls}, fn id, {field, frames, events} ->
        m = field.mobs[id]
        local = Map.get(nearby_players, id, [])

        case lod(field, m, local) do
          :dormant when m.lod == :dormant ->
            {field, frames, events}

          :dormant ->
            sleep = %{
              m
              | state: :dormant,
                routes: %{},
                velocity: {0.0, 0.0, 0.0},
                lod: :dormant,
                last_action: :sleep,
                threat: Threat.new(),
                last_scores: %{}
            }

            {save(field, sleep), frames, transition(events, m, sleep, :sleep)}

          # 未到下个环境步且层级未变，无须把同一只个体重新写回三个索引。
          :ambient when m.lod == :ambient and now < m.ambient_due_ms ->
            {field, frames, events}

          :ambient when now < m.ambient_due_ms ->
            {save(field, %{m | lod: :ambient}), frames, events}

          level ->
            {local_env, events} = local_weather(env, m.pos, events)
            sense(field, %{m | lod: level}, local, players, local_env, now, dt, frames, events)
        end
      end)

    # 死亡与群落损失已全部确定，冻结可战集合后才发证。
    {frames, events} =
      Enum.map_reduce(Enum.reverse(sensed), events, fn frame, events ->
        m = frame.mob

        broken =
          case f.packs[m.pack_id] do
            nil -> false
            {alive, dead} -> dead >= alive
          end

        {state, reason, clock} =
          Tactics.classify(frame, broken, now, dt)

        {m, events} =
          Attack.advance(m, state, now, events, %{
            grid_fn: env.grid_fn,
            melee_range_m: frame.species.melee_range_m,
            step_height_m: frame.species.step_height_m,
            height_m: frame.species.height_m
          })

        {m, wander_goal} = step_idle_wander(m, frame.species, state, f.idle_wander_radius_m, now)

        {Map.merge(frame, %{
           mob: m,
           state: state,
           reason: reason,
           unreachable: clock,
           wander_goal: wander_goal
         }), events}
      end)

    {grants, cursors, pack_attack_at} =
      Tactics.assign_slots_and_tokens(
        frames,
        f.token_cursors,
        f.tick_count,
        now,
        f.pack_attack_at
      )

    f = %{f | token_cursors: cursors, pack_attack_at: pack_attack_at}

    {next, events} =
      Enum.reduce(frames, {f, events}, fn frame, {field, events} ->
        execute(field, frame, grants[frame.mob.id], env, dt, events)
      end)

    retire(%{next | tick_count: next.tick_count + 1}, now, events)
  end

  # 场时间单调，队首未到期时不遍历个体。回执和路径随个体一起释放。
  defp retire(f, now, events) do
    with {:value, id} <- :queue.peek(f.corpses),
         m = f.mobs[id],
         true <- now >= m.died_at_ms + f.corpse_retain_ms do
      packs =
        case f.packs[m.pack_id] do
          nil -> f.packs
          {0, 1} -> Map.delete(f.packs, m.pack_id)
          {alive, lost} -> Map.put(f.packs, m.pack_id, {alive, lost - 1})
        end

      next = %{f | mobs: Map.delete(f.mobs, id), packs: packs, corpses: :queue.drop(f.corpses)}
      retire(next, now, [{:mob_retired, id, entity_id(f, id)} | events])
    else
      _ -> {f, Enum.reverse(events)}
    end
  end

  defp lod(f, m, local) do
    busy =
      Threat.engaged?(m.threat) or m.attack.phase != :idle or
        m.state in [:alert, :combat, :flee, :evade] or
        Body.exposed?(m.body, Species.fetch!(f.species_catalog, m.species_id))

    if busy, do: :active, else: proximity(m.lod, local)
  end

  defp proximity(_, []), do: :dormant

  defp proximity(previous, local) do
    {_, d} = Enum.min_by(local, &elem(&1, 1))
    active = if previous == :active, do: @active_m + @margin_m, else: @active_m
    ambient = if previous == :dormant, do: @ambient_m, else: @ambient_m + @margin_m

    cond do
      d <= active -> :active
      d <= ambient -> :ambient
      true -> :dormant
    end
  end

  defp local_weather(env, pos, events) do
    case env[:weather_fn] && env.weather_fn.(pos) do
      nil -> {env, events}
      :unavailable -> missing_weather(env, events, :sample_missing)
      {:unavailable, reason} -> missing_weather(env, events, reason)
      sample -> {Map.merge(env, sample), [:mob_weather_sampled | events]}
    end
  end

  defp missing_weather(env, events, reason) do
    {%{env | air_k: nil, wind_mps: nil, visibility: nil},
     [{:mob_weather_unavailable, reason} | events]}
  end

  defp sense(f, m, local, players, env, now, dt, frames, events) do
    m = Attack.finish_recovery(m, now)
    s = Species.fetch!(f.species_catalog, m.species_id)
    {heat, zones} = heat_at(m.pos, s, env)

    body =
      if m.state == :evade do
        m.body
      else
        Body.step_thermo(m.body, s, dt, %{
          air_k: env.air_k,
          wind_mps: env.wind_mps,
          external_heat_w: if(heat, do: max(0.0, (heat - 320) * 18), else: 0.0),
          natural_heal?: m.state == :idle and not Threat.engaged?(m.threat)
        })
      end

    if body.status == :dead do
      {field, death} = die(f, %{m | body: body}, :thermal, now)
      {field, frames, Enum.reverse(death, events)}
    else
      case perceive(f, m, s, local, players, env, now, dt, zones, events) do
        {{:unavailable, _} = status, m, events} ->
          {m, events} = Attack.cancel(m, :sight_unavailable, events)

          held = %{
            m
            | body: body,
              nav_status: status,
              velocity: {0.0, 0.0, 0.0},
              last_action: :hold_position,
              slot_index: nil,
              last_scores: %{}
          }

          {save(f, held), frames, events}

        {m, target, f, events} ->
          danger = Enum.find(zones, fn z -> distance(m.pos, z.pos) < z.radius_m end)
          updated = %{m | body: body, ambient_due_ms: now + 500}

          # Phase 3 幼龙有限热通路：局部环境被冷阱压至 <= 268.15K (-5°C) 或表皮失温 (<285K) 时阻断喷火吐息。
          thermal_pathway_ok? =
            (is_nil(heat) or heat > 268.15) and Body.skin_k(body, s) >= 285.0

          frame = %{
            mob: updated,
            species: s,
            step_m: s.move_speed_mps * Body.movement_factor(body, s) * dt,
            target: target,
            danger: danger,
            zones: zones,
            thermal_pathway_ok?: thermal_pathway_ok?,
            weather_missing?: is_nil(env.air_k),
            # 已锁定目标时只有胆怯物种逃跑还需另选警戒点。
            alert_pos:
              if(is_nil(target) or s.temperament == :timid, do: Threat.alert_pos(m.threat))
          }

          {f, [frame | frames], events}
      end
    end
  end

  defp tracked?(threat, key),
    do: is_map_key(threat.entries, key) or is_map_key(threat.awareness, key)

  defp candidates(m, s, local, players) do
    # 邻格已有距离。只补格外仍在场的记忆对象，不重算同一身份的几何和遮挡。
    nearby =
      for {p, d} <- local,
          d <= max(s.vision_range_m, s.hearing_range_m) or tracked?(m.threat, p.key),
          into: %{},
          do: {p.key, Map.put(p, :distance_m, d)}

    for key <- Map.keys(m.threat.entries) ++ Map.keys(m.threat.awareness),
        not is_map_key(nearby, key),
        p = players[key],
        reduce: nearby do
      acc ->
        Map.put_new_lazy(acc, key, fn -> Map.put(p, :distance_m, distance(m.pos, p.pos)) end)
    end
  end

  defp observations(candidates, m, s, env) do
    limit = max(s.vision_range_m, s.max_attack_range_m)

    Enum.reduce_while(candidates, %{}, fn {key, p}, acc ->
      case p.distance_m > limit or env.occluded_fn.(m.pos, p.pos) do
        {:unavailable, _} = error ->
          {:halt, error}

        blocked when is_boolean(blocked) ->
          {:cont,
           Map.put(acc, key, Map.merge(p, %{visibility: env.visibility, occluded?: blocked}))}
      end
    end)
  end

  defp perceive(f, %{state: :evade} = m, _, _, _, _, _, _, _, events), do: {m, nil, f, events}

  defp perceive(f, m, s, local, players, env, now, dt, zones, events) do
    # 人员身份和距离取自同拍存活投影。遮挡 I/O 失败只取消新增感知，不阻断清退和衰减。
    alive = candidates(m, s, local, players)
    sight = observations(alive, m, s, env)

    sensed =
      case sight do
        {:unavailable, _} -> m.threat
        observed -> Threat.sense(m.threat, s, m.pos, m.yaw, observed, now, dt)
      end

    threat = Threat.tick(sensed, s, alive, now, dt)
    {updated, events} = set_threat(m, threat, :threat, events)

    case sight do
      {:unavailable, _} = status ->
        {status, updated, events}

      _ when is_nil(threat.current_target) ->
        {updated, nil, f, events}

      observed ->
        p = Map.fetch!(observed, threat.current_target)
        f = maybe_call(f, m, :direct, p.key, p.pos)
        {updated, point} = waypoint(updated, s, p, :target, env)

        target =
          Map.merge(p, %{
            nav_status: updated.nav_status,
            waypoint: point,
            fire_blocked?: crosses_fire?(zones, updated.pos, p.pos)
          })

        {updated, target, f, events}
    end
  end

  # 局部温升依赖实测空气温度，缺样时不以静态值估算。
  defp heat_at(_, _, %{air_k: nil}), do: {nil, []}

  defp heat_at(pos, s, env) do
    nearby = local_sources(env.heat_sources, pos) |> Enum.sort()

    Enum.reduce(nearby, {env.air_k, []}, fn {_, src, d}, {peak, zones} ->
      rise = src.temp_k - env.air_k
      local = env.air_k + rise * max(0.0, 1 - d / src.radius_m)
      # 将畏热等温面外扩半米。逃离与下一步接近共用同一个边界。
      if src.temp_k >= s.heat_fear_k and rise > 0 do
        r = min(src.radius_m, src.radius_m * (src.temp_k - s.heat_fear_k) / rise) + 0.5
        {max(peak, local), [%{pos: src.pos, radius_m: r} | zones]}
      else
        {max(peak, local), zones}
      end
    end)
  end

  defp crosses_fire?(zones, a, b),
    do: Enum.any?(zones, &Geometry.crosses?(a, b, &1.pos, &1.radius_m))

  defp execute(f, frame, grant, env, dt, events) do
    {action, goal, scores} = Tactics.decide(frame, grant)
    {frame, action, goal, scores, events} = route(frame, action, goal, scores, env, dt, events)

    m = frame.mob

    {m, events} =
      case frame.species.attacks[action] do
        nil ->
          {m, events}

        spec when m.attack.phase == :idle ->
          Attack.start(m, action, spec, frame.target, env.now, events)

        _ ->
          {m, events}
      end

    {pos, yaw} =
      cond do
        m.attack.phase != :idle and frame.state == :combat ->
          {m.pos, m.yaw}

        goal != nil ->
          boost =
            cond do
              action in [:return_home, :flee_threat, :flee_heat] -> @escape_boost
              action == :idle_wander -> 0.38
              true -> 1.0
            end

          limit = frame.step_m * boost

          d =
            if frame.target && goal == frame.target.pos,
              do: frame.target.distance_m,
              else: distance(m.pos, goal)

          Geometry.advance(m.pos, goal, m.yaw, limit, d)

        frame.target != nil ->
          {m.pos, Geometry.facing(m.pos, frame.target.pos, m.yaw)}

        true ->
          {m.pos, m.yaw}
      end

    # 短追后可在原地痊愈，不一定经过回巢状态。持续灼烧不算痊愈。
    recovered =
      frame.state == :idle and m.last_attacker_cid != nil and
        not Threat.engaged?(m.threat) and not Body.exposed?(m.body, frame.species) and
        Body.lethal_level(m.body, frame.species) == 1.0

    m =
      if frame.reason == :home_reached or recovered do
        %{m | damage_by_cid: %{}, last_attacker_cid: nil}
      else
        m
      end

    evade = frame.state == :evade

    {m, events} =
      if evade and m.state != :evade,
        do: set_threat(m, Threat.new(), :evade, events),
        else: {m, events}

    origin_pos = f.mobs[m.id].pos

    # 实际推进或发起有效招式时清除阻断计时；无槽轮休停步只暂停累计，不归零。
    progressed? =
      pos != origin_pos or match?(%{phase: :windup}, m.attack)

    unreachable = if progressed?, do: nil, else: frame.unreachable

    updated = %{
      m
      | pos: pos,
        yaw: yaw,
        velocity: velocity(origin_pos, pos, dt),
        routes: remaining_routes(m, goal, frame.species),
        state: frame.state,
        last_action: action,
        last_scores: scores,
        lod: if(frame.state == :idle, do: m.lod, else: :active),
        unreachable: unreachable,
        leash_reason: if(evade, do: frame.reason),
        slot_index: grant && grant.slot_index
    }

    {save(f, updated), transition(events, m, updated, frame.reason)}
  end

  # 偏离某条路的首段后不能从侧面接入旧路点。近战对目标只查连通性，实际走槽位或近身点。
  defp remaining_routes(m, nil, _), do: m.routes
  defp remaining_routes(%{routes: routes}, _, _) when map_size(routes) == 0, do: routes

  defp remaining_routes(m, goal, s) do
    ranged = Tactics.ranged?(s)

    Map.reject(m.routes, fn
      {:target, _} when not ranged -> false
      {_, %{path: [next | _]}} -> next != goal
      _ -> false
    end)
  end

  defp velocity({x, y, z}, {a, b, c}, dt), do: {(a - x) / dt, (b - y) / dt, (c - z) / dt}

  defp waypoint(m, species, p, slot, env, opts \\ []) do
    {result, cache} =
      Navigation.next(m.routes[slot], m.pos, p.pos, species, env, env.now, opts)

    m = put_in(m.routes[slot], cache)

    case result do
      {:ok, point} -> {%{m | nav_status: :ok}, point}
      error -> {%{m | nav_status: error}, nil}
    end
  end

  defp route(frame, action, nil, scores, _, _, events), do: {frame, action, nil, scores, events}

  defp route(frame, action, goal, scores, env, dt, events) do
    m = frame.mob

    cond do
      action == :return_home and frame.weather_missing? ->
        obstructed(frame, action, env, dt, events, :weather_unavailable)

      action == :approach ->
        if crosses_fire?(frame.zones, m.pos, frame.target.waypoint),
          do: obstructed(frame, action, env, dt, events, :fire_boundary),
          else: {frame, action, frame.target.waypoint, scores, events}

      action != :flee_heat and crosses_fire?(frame.zones, m.pos, goal) ->
        obstructed(frame, action, env, dt, events, :fire_boundary)

      true ->
        # 漫游、逃跑、后撤与侧槽只给出水平方向/槽位，按物种步高自动匹配目标列的可达地表高度。
        nav_opts =
          if action in [:idle_wander, :flee_threat, :flee_heat, :kite_back, :flank_slot],
            do: [match_y: false],
            else: []

        {m, point} = waypoint(m, frame.species, %{pos: goal}, :move, env, nav_opts)
        frame = %{frame | mob: m}

        # 回巢免疫以实际进展为限。追逐时暂不可判只停步，不能当成无路。
        case m.nav_status do
          {:unavailable, reason} when action == :return_home ->
            obstructed(frame, action, env, dt, events, reason)

          {:unavailable, _} ->
            {frame, :hold_position, nil, %{}, events}

          :no_path ->
            obstructed(frame, action, env, dt, events, :unreachable)

          :ok ->
            cond do
              action != :flee_heat and crosses_fire?(frame.zones, m.pos, point) ->
                obstructed(frame, action, env, dt, events, :fire_boundary)

              action == :flank_slot and
                  not within_target_step_band?(
                    route_final_goal(m, :move, point),
                    frame.target,
                    frame.species
                  ) ->
                obstructed(frame, action, env, dt, events, :elevation_mismatch)

              true ->
                {frame, action, point, scores, events}
            end
        end
    end
  end

  defp obstructed(frame, :return_home, _, dt, events, reason) do
    m = %{frame.mob | leash_reason: frame.reason}
    {state, why, clock} = Tactics.blocked(m, frame.species, :home, dt)

    events =
      if why == :evade_aborted, do: [{:mob_evade_aborted, m.id, reason} | events], else: events

    {%{frame | state: state, reason: why, unreachable: clock}, :hold_position, nil, %{}, events}
  end

  defp obstructed(frame, :flank_slot, env, dt, events, reason) do
    m = frame.mob
    t = frame.target
    reach = Tactics.melee_reach(frame.species)

    if t.distance_m <= reach do
      {frame, :hold_position, nil, %{}, events}
    else
      # 该点在已确认不穿越热区的目标连线上，仍需单独核准落点且不得落到远离目标楼层的高度。
      near = Geometry.approach(m.pos, t, reach)

      {m, point} = waypoint(m, frame.species, %{pos: near}, :near, env, match_y: false)
      frame = %{frame | mob: m}

      near_on_target_floor? =
        point != nil and
          within_target_step_band?(route_final_goal(m, :near, point), t, frame.species)

      elevation_fallback? =
        reason == :elevation_mismatch or (point != nil and not near_on_target_floor?)

      cond do
        match?({:unavailable, _}, m.nav_status) ->
          {frame, :hold_position, nil, %{}, events}

        near_on_target_floor? and not crosses_fire?(frame.zones, m.pos, point) ->
          {frame, :approach, point, %{}, events}

        elevation_fallback? and t.nav_status == :ok and t.waypoint != nil and
            not crosses_fire?(frame.zones, m.pos, t.waypoint) ->
          {frame, :approach, t.waypoint, %{}, events}

        true ->
          {state, why, clock} = Tactics.blocked(m, frame.species, t.key, dt)

          {%{frame | state: state, reason: why, unreachable: clock}, :hold_position, nil, %{},
           events}
      end
    end
  end

  defp obstructed(frame, :idle_wander, _, _, events, _) do
    m = %{frame.mob | wander_goal: nil, wander_due_ms: frame.mob.ambient_due_ms + 1_200}
    {%{frame | mob: m, wander_goal: nil}, :hold_position, nil, %{}, events}
  end

  defp obstructed(frame, _, _, _, events, _), do: {frame, :hold_position, nil, %{}, events}

  defp route_final_goal(%{routes: routes}, slot, fallback) do
    case routes do
      %{^slot => %{final_goal: final_goal}} -> final_goal
      _ -> fallback
    end
  end

  defp within_target_step_band?({_, py, _}, %{pos: {_, ty, _}}, s),
    do: abs(py - ty) <= max(0.5, floor(s.step_height_m) + 0.5)

  defp within_target_step_band?(_, _, _), do: true

  # 自然待机漫游：非战斗状态绕巢点小范围慢走并短暂停留张望，避免野怪如木桩般静止。
  defp step_idle_wander(m, s, :idle, radius_m, now) when radius_m > 0.0 do
    goal = Map.get(m, :wander_goal)
    due = Map.get(m, :wander_due_ms, 0)

    cond do
      goal != nil and Geometry.planar_distance(m.pos, goal) > 0.4 ->
        {m, goal}

      goal != nil ->
        pause = 1_400 + rem(:erlang.phash2({m.id, now}), 1_800)
        {%{m | wander_goal: nil, wander_due_ms: now + pause}, nil}

      now >= due ->
        r_max = min(radius_m, s.leash_radius_m * 0.25)
        h = :erlang.phash2({m.id, div(now, 100)})
        angle = rem(h, 628) / 100.0
        dist = r_max * (0.35 + rem(div(h, 628), 65) / 100.0)
        {hx, hy, hz} = m.home_pos
        next_goal = {hx + dist * :math.cos(angle), hy, hz + dist * :math.sin(angle)}
        {%{m | wander_goal: next_goal}, next_goal}

      true ->
        {m, nil}
    end
  end

  defp step_idle_wander(m, _, _, _, _), do: {%{m | wander_goal: nil}, nil}

  defp transition(events, %{state: state}, %{state: state}, _), do: events

  defp transition(events, m, next, reason),
    do: [{:mob_state_changed, m.id, m.state, next.state, reason} | events]

  defp die(f, m, cause, now) do
    {m, events} = Attack.cancel(m, :dead, [])

    dead = %{
      m
      | lod: :dormant,
        state: :dead,
        died_at_ms: now,
        routes: %{},
        last_action: :dead,
        last_scores: %{},
        threat: Threat.new(),
        unreachable: nil,
        leash_reason: nil,
        slot_index: nil,
        attack: %{Attack.new() | seq: m.attack.seq}
    }

    packs =
      if is_nil(m.pack_id),
        do: f.packs,
        else: Map.update!(f.packs, m.pack_id, fn {alive, lost} -> {alive - 1, lost + 1} end)

    f =
      if is_nil(m.territory_id) do
        f
      else
        id = m.territory_id

        population =
          case f.population[id] do
            1 -> Map.delete(f.population, id)
            n -> Map.put(f.population, id, n - 1)
          end

        Spawner.lost(%{f | population: population}, id, now)
      end

    life = m.body.life_generation
    events = events ++ [{:mob_died, m.id, life, cause}]

    events =
      case Enum.max_by(
             m.damage_by_cid,
             fn {cid, score} -> {score, cid == m.last_attacker_cid, -cid} end,
             fn -> nil end
           ) do
        nil ->
          events

        {cid, _} ->
          events ++
            [
              {:mob_loot_eligible, m.id, m.species_id, m.territory_id, life, cid, m.pos,
               Map.keys(m.damage_by_cid)}
            ]
      end

    {save(%{f | packs: packs, corpses: :queue.in(m.id, f.corpses)}, dead), events}
  end

  # 唯一更新入口同步派生索引。死亡保留可观察记录，退出空间与交战集合。
  defp save(f, m) do
    id = m.id
    old = f.mobs[id]

    grid =
      cond do
        m.state == :dead -> remove(f.grid, cell(old.pos), id)
        cell(old.pos) == cell(m.pos) -> f.grid
        true -> f.grid |> remove(cell(old.pos), id) |> add(cell(m.pos), id)
      end

    active =
      case {old.lod, m.lod} do
        {same, same} -> f.active_ids
        {_, :dormant} -> MapSet.delete(f.active_ids, id)
        _ -> MapSet.put(f.active_ids, id)
      end

    before = old.threat.entries
    after_entries = m.threat.entries

    {engaged, cursors, pack_attack_at} =
      for key <- Map.keys(before),
          not is_map_key(after_entries, key),
          reduce: {f.engaged, f.token_cursors, f.pack_attack_at} do
        {acc, cursors, packs} ->
          acc = remove(acc, key, id)

          if is_map_key(acc, key) do
            {acc, cursors, packs}
          else
            {acc, Map.delete(cursors, key),
             Map.reject(packs, fn {pack_key, _} -> elem(pack_key, 0) == key end)}
          end
      end

    engaged =
      for key <- Map.keys(after_entries), not is_map_key(before, key), reduce: engaged do
        acc -> add(acc, key, id)
      end

    %{
      f
      | mobs: Map.put(f.mobs, id, m),
        grid: grid,
        active_ids: active,
        engaged: engaged,
        token_cursors: cursors,
        pack_attack_at: pack_attack_at
    }
  end

  defp add(index, key, id), do: Map.update(index, key, MapSet.new([id]), &MapSet.put(&1, id))

  defp remove(index, key, id) do
    rest = MapSet.delete(Map.fetch!(index, key), id)
    if MapSet.size(rest) == 0, do: Map.delete(index, key), else: Map.put(index, key, rest)
  end

  defp cell({x, y, z}), do: {floor(x / @cell_m), floor(y / @cell_m), floor(z / @cell_m)}

  @doc "唯一野怪脚点转胶囊中心入口，供工具、复制与主动作用共用。"
  def center(%{pos: {x, y, z}}, s), do: {x, y + s.height_m / 2, z}

  @doc "球检与工具命中共用同一物种胶囊。"
  def profile(s), do: %{mass_kg: s.mass_kg, radius: s.radius_m, half_height: s.height_m / 2}

  @doc "普通移动的最高追逃速度。突进可跨高差，不能以普通速度排除其相关性。"
  def reach_mps(s) do
    unless Enum.any?(s.attacks, fn {_, attack} -> attack.pattern == :gap_closer end),
      do: s.move_speed_mps * @escape_boost
  end

  @doc "返回与查询球相交的活体，包含相切。"
  def in_range(f, {x, y, z} = point, radius) do
    # 网格存脚点。相交胶囊的脚高在 y - radius - 2h 到 y + radius，横向最多外扩 h。
    h = Species.max_half_height(f.species_catalog)

    for id <- nearby(f.grid, {x, y - h, z}, radius + h),
        m = f.mobs[id],
        s = Species.fetch!(f.species_catalog, m.species_id),
        # 零位移球扫掠只判初始重叠。
        match?({:ok, _}, ToolHit.sweep(point, point, radius, center(m, s), profile(s))),
        do: m
  end

  defp nearby(grid, {x, y, z}, r) do
    {x0, y0, z0} = cell({x - r, y - r, z - r})
    {x1, y1, z1} = cell({x + r, y + r, z + r})

    for i <- x0..x1, j <- y0..y1, k <- z0..z1, ids = grid[{i, j, k}], reduce: MapSet.new() do
      acc -> MapSet.union(acc, ids)
    end
  end

  @doc "仅由玩家确认的主动命中更新接触时间，不改变当前目标或下一招。"
  def confirm_hit(f, id, target_key, release_ms) do
    case f.mobs[id] do
      %{state: :combat, body: %{status: :alive}, threat: %{current_target: ^target_key}} = m ->
        contact = max(m.last_combat_contact_ms || 0, release_ms)
        {put_in(f.mobs[id].last_combat_contact_ms, contact), true}

      _ ->
        {f, false}
    end
  end

  @doc "按需遍历全场导出状态与调度统计。"
  def observe(f) do
    mobs = Map.values(f.mobs)

    %{
      total_mobs: map_size(f.mobs),
      occupied_cells: map_size(f.grid),
      lod_counts: Enum.frequencies_by(mobs, & &1.lod),
      state_counts: Enum.frequencies_by(mobs, & &1.state),
      nav_counts: Enum.frequencies_by(mobs, & &1.nav_status),
      tick_count: f.tick_count
    }
  end

  @doc "查看单只野怪的生命、决策、交战和追逐信息。"
  def observe_mob(f, id) do
    case f.mobs[id] do
      nil ->
        {:error, :not_found}

      m ->
        s = Species.fetch!(f.species_catalog, m.species_id)

        view =
          Map.take(m, [
            :id,
            :species_id,
            :territory_id,
            :died_at_ms,
            :pos,
            :home_pos,
            :state,
            :lod,
            :slot_index,
            :attack,
            :leash_reason,
            :nav_status,
            :last_combat_contact_ms
          ])

        {:ok,
         Map.merge(view, %{
           taxonomy: s.taxonomy,
           traits: s.traits,
           has_attack_token?: match?(%{phase: :windup}, m.attack),
           attack_phase: m.attack.phase,
           action_seq: m.attack.seq,
           cooldowns: m.attack.cooldowns,
           action: m.last_action,
           utility_scores: m.last_scores,
           skin_k: Body.skin_k(m.body, s),
           burn_dose: m.body.burn_dose,
           frost_dose: m.body.frost_dose,
           life: Body.life(m.body, s),
           body_status: m.body.status,
           movement_factor: Body.movement_factor(m.body, s),
           current_target: m.threat.current_target,
           threat_top: Threat.top_entries(m.threat),
           max_awareness: Threat.max_awareness(m.threat),
           unreachable_ms: if(m.unreachable, do: elem(m.unreachable, 1), else: 0)
         })}
    end
  end
end
