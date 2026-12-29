defmodule VoxelRegion.World.Projectiles do
  @moduledoc """
  全局系统功能（魔法 v2 切片 5）：飞行中结构的墙钟飞行驱动——50 ms 投射物拍逐段求地形、对 `ends_on_contact` 结构采样人物、
  在投射物提交点结算接触，并交付冻结的人物命中。

  决策稿 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md` §5 与 §14 切片 5 答复；设计 TheWorldBook
  `docs/2026-11-19-glyph-composition-game-design.md` §5.1（飞行终点）、§5.4（〈遇〉在投射物拍命中端点求值）、§5.8（飞行沿用
  墙钟合同 `cast-phases-2026-10-05.md`）、§12.1（Harm 判定点）。

  ## 飞行规则（用户已定）

  - 所有投掷结构都不设射程终点（用户 2026-11-26 批准，覆盖决策稿早先的“路程达 `limits.range_m`”）：无质量结构
    （`flags` 第 1 位）直线匀速、有质量结构按弹道，直到接触（〈遇〉→〈散〉，live 2）、落地（之后作为静止结构接入热内核）
    或在飞行中衰竭（热拍判定，live 3）。不在端点悬停。射程与距离衰减都由能量账推导；`limits.range_m` 只作施法域。
  - 显式单包用墙钟推进传输与解码，免人物采样，不走机械碰撞。普通飞行中的维持照常在热提交拍步进（`World.Structures.tick/3`，跳过热内核）；位置取本驱动已推进到的墙钟飞行时长。
  - 施放时的读取闭包按报价推导的预计飞行时长预装走廊（`corridor_keys/2`）；之后的弦段由本驱动的页闸按段装入。

  ## 每拍（`:projectile_tick`，50 ms，经 World 的 `Clock`）

  ```mermaid
  sequenceDiagram
    participant W as World
    participant T as 异步采样任务
    participant B as 采样后端（WorldServer.Movement.Projectile）
    W->>T: poll：飞行体（t0、已推进时长、弹道）与冻结交付
    T->>B: 物理弹采样船体，有伤害来源才采人物（Harm 判定点 1）
    B-->>T: {:sample, 墙钟时长, 施法者, 命中人物 | nil, 采样时刻}；冻结交付 → Player 接纳（判定点 2）
    T-->>W: {任务引用, 结果}（过页闸：弦段两端的页先驻留）
    W->>W: accept：逐弦段求地形（含可读范围检查）→ 最早的 人物 / 地形 / 越界
    W->>W: Structures.land / hit_body / dissipate / deliver（投射物提交点，一笔事务）
  ```

  - 同一时刻只有一个任务；没有后端的飞行体或波包在任务里只读服务器时间线求墙钟时长。地形与人物沿同一组 0.05 s
    弦段（`Magic.Semblance.flight_segments/2`）。没有接触的拍只改内存里的飞行进度（随下一笔带 `thermal` 的事务落盘），
    不发事务：客户端在飞行位置位时按 t0、初速自行外推。
  - 积压达 mid/hard 或模拟装页失败时不开始新的拍（与热、液体同一冻结语义）。

  ## 离开可读范围（显式终止规则；已定：实现决策，见决策稿 §11.3 #14）

  投掷结构没有射程终点，理论上可以飞很远。每段求交前，World 先确认这段弦两端所在的全部 L0 region 都能从权威 canonical 来源读出
  （`Canonical.decoded/3`：区域基底或 baseline 源）；读不出（`:missing` 等）就在这段起点以 live 3 就地散解（释放落不进格，
  全部计入辐射账），日志 `voxel_structure_flight phase=out_of_domain reason=…`。理由：canonical 求交在缺失 region 上没有
  真值，把缺失当空气会违反“不得把缺失当空气”（AGENTS 铁律 3）；也不能让飞行停在边界悬停（用户已定不悬停）。

  ## 恢复（W5-5）

  World 冷重启时仍在飞行的结构以 live 3 就地散解（一笔事务），不再采样：飞行以墙钟与当时人物为准，停机间隙不可追溯，
  恢复时 Scene 也未接入（沿 v1 `settle_restored`）。已冻结的人物命中交付照常重投同一目标（不可变收据，Player 去重）。
  """
  require Logger
  alias VoxelRegion.{Damage, ShardBounds}
  alias VoxelRegion.World.{Halo, Meteor}
  alias VoxelRegion.Magic.Semblance
  alias VoxelRegion.World.{Clock, HeatCommit, Mechanisms, PageLoad, Pages, Structures, Supply}
  import VoxelRegion.World.Canonical, only: [decoded: 3, region_of: 1]

  # 投射物拍（ms）：设计 §5.4“投射物拍（50 ms）”。
  @beat_ms 50
  # 驻留预取（s）：飞行体未来这段弦段所在的页由本 owner 保有，避免逐拍退休再装。
  @lookahead_s 1.0

  @doc "有飞行体或（有后端时）冻结交付时排一个投射物拍；没有对象即休眠。"
  def wake(state) do
    if PageLoad.failure(state) == nil and state.projectile_timer == nil and
         state.projectile_task == nil and
         work?(state) do
      %{state | projectile_timer: Clock.send_after(state, self(), :projectile_tick, @beat_ms)}
    else
      state
    end
  end

  defp work?(state),
    do:
      Structures.flights(state) != [] or
        (state.projectile_backend != nil and Structures.deliveries(state) != [])

  @doc """
  开始一轮采样（异步任务）：物理飞行体由后端统一采样船体，有来源才采人物。波包独立读取服务器时间线。任务结果经页闸回到
  `accept/2`。已有任务在途时不重叠。
  """
  def poll(%{projectile_task: nil} = state) do
    backend = state.projectile_backend
    clock = state.server_clock

    flights = Structures.flights(state)

    {sampled, local} =
      Enum.split_with(flights, fn {_, e} ->
        backend != nil and not is_map_key(e.body, :infowave)
      end)

    delivered = if backend, do: Structures.deliveries(state), else: []

    if sampled == [] and local == [] and delivered == [] do
      state
    else
      now = MmoContracts.ServerTime.server_us(clock)

      shots =
        for({id, e} <- sampled, do: {id, shot(state, e.body, now)}) ++
          for({id, e} <- delivered, do: {id, delivery_shot(e)})

      local = for {id, e} <- local, do: {id, shot(state, e.body, now)}

      bounds = state[:shard_bounds]
      peers = %{halo: %{peers: get_in(state, [:halo, :peers])}}

      spheres =
        for {id, %{body: %{shape: 0} = b}} <- flights,
            bounds != nil,
            terrain_radius(b) > 0,
            not is_map_key(b, :infowave),
            into: %{},
            do: {id, b}

      scope = scope(state)

      task =
        Task.async(fn ->
          results =
            if(shots == [], do: [], else: backend.poll(shots, clock, scope)) ++
              local_results(local, clock)

          fronts =
            for {id, _, result} <- results,
                body = spheres[id],
                {:ok, age} <- [sample_age(result)],
                {segments, _} = trajectory(body, age, bounds),
                into: %{},
                do: {id, Halo.frontier(bounds, segments, terrain_radius(body))}

          {results, {fronts, Halo.sample_borders(peers, fronts)}}
        end)

      %{state | projectile_task: task}
    end
  end

  def poll(state), do: state

  @doc "城市弹道仅查询同一代 World 的动态路由，其余使用静态分区拓扑。"
  def scope(%{world_profile: %{template: {:city_bundle, _}}, world_id: id}), do: {id, self()}
  def scope(_), do: :static

  # 交给后端的飞行体：v2 结构形状（施法者身份、弹道、已推进时长、无质量位、扫掠半径取包围盒最大半尺寸）。
  defp shot(_state, %{flight: nil, infowave: _}, _now), do: %{age_s: :decoding}

  defp shot(_state, %{flight: f, infowave: _, t0_us: t}, _now),
    do: %{age_s: f.age_s, t0_us: t, mech_end_us: :infinity}

  defp shot(state, body, now) do
    from = body.t0_us + round(body.flight.age_s * 1.0e6)

    %{
      mech_end_us: Mechanisms.projectile_limit(state, from, now),
      piercing: piercing?(body),
      projectile_source:
        body.flight.source && Map.put(body.flight.source, :combat_scope, body.combat_scope),
      track_target: Map.get(body.flight, :track_target),
      origin: body.origin,
      velocity: body.velocity,
      t0_us: body.t0_us,
      age_s: body.flight.age_s,
      massless: body.massless,
      radius_m: body.half |> Tuple.to_list() |> Enum.max()
    }
  end

  defp piercing?(body),
    do: :conduct in body.coupling and is_number(body.mass_g) and body.mass_g > 0

  defp delivery_shot(%{body: body, delivery: d}),
    do: %{age_s: body.flight_s, impact_delivery: receipt(d)}

  @doc "冻结交付的收据（Player `receive_effect` 与 kind14 回执的输入，沿 v1 形状；动量切片 3 携带物理冲量与机械耗散）。"
  def receipt(d) do
    base = %{
      key: d.key,
      actor: d.actor,
      target: d.target,
      q_j: d.q_mj / 1000,
      position: d.position
    }

    case Map.get(d, :impulse_ns) do
      {jx, jy, jz} = j when jx * jx + jy * jy + jz * jz > 0.0 ->
        mech_j = Map.get(d, :mech_loss_j, 0.0)

        base
        |> Map.merge(%{impulse_ns: j, source_kind: 2, impact_time_us: d.impact_time_us})
        |> then(fn m ->
          if mech_j > 0.0,
            do: Map.put(m, :mechanical, %{energy_j: mech_j, contact_kind: :blunt, part: :torso}),
            else: m
        end)

      _ ->
        base
    end
  end

  # 无后端的物理弹受机构实步限制，波包只求墙钟时长（服务器时间线，`MmoContracts.ServerTime`），不早于已推进的时长。
  defp local_results(shots, clock) do
    now = MmoContracts.ServerTime.server_us(clock)

    for {id, s} <- shots do
      case s.age_s do
        :decoding ->
          {id, :decoding, {:decode, now}}

        age ->
          {id, age,
           {:sample, max(age, (min(now, s.mech_end_us) - s.t0_us) / 1.0e6), nil, nil, now}}
      end
    end
  end

  @doc """
  投射物提交点（任务结果过页闸后）：只接纳仍存在、且飞行进度与发出时相同的结果（期间已终止或已推进的旧结果丢弃）。
  每个飞行体逐弦段求地形，与人物命中比先后，取最早的接触结算；无接触只推进飞行进度。
  """
  def accept(state, results) when is_list(results), do: accept(state, {results, {%{}, %{}}})

  def accept(state, {results, {fronts, occupancy}}) do
    entries = Structures.all(state)

    {waves, ordinary} =
      Enum.split_with(results, fn {id, _, _} -> match?(%{body: %{infowave: _}}, entries[id]) end)

    wave = List.first(waves)

    # 混合批次沿用波包时刻，纯投掷取首个采样，只有交付时无需快照。
    timestamp = fn
      {_, _, {:decode, now}} -> now
      {_, _, {:sample, _, _, _, now}} -> now
      {_, _, {:sample, _, _, _, now, _}} -> now
      {_, _, {:delivered, _}} -> nil
    end

    now = if wave, do: timestamp.(wave), else: Enum.find_value(results, timestamp)
    absorbers = if now, do: Supply.absorbers(entries, now), else: []
    context = if wave, do: Structures.wave_context(state, now, absorbers)

    state =
      Enum.reduce(ordinary, state, fn {id, from, result}, state ->
        entry = Map.get(Structures.all(state), id)

        cond do
          entry == nil or is_map_key(entry, :handoff) ->
            state

          Map.has_key?(entry, :delivery) and match?({:delivered, _}, result) ->
            delivered(state, id, entry, result)

          Map.has_key?(entry, :delivery) ->
            state

          match?(%{flight: %{age_s: ^from}}, entry.body) ->
            # 任务过页闸期间机构历史可能已退休。此时整段停裁，不复用旧命中比例。
            {:ok, age} = sample_age(result)
            start = entry.body.t0_us + round(from * 1.0e6)
            stop = entry.body.t0_us + round(age * 1.0e6)

            if stop > start and Mechanisms.projectile_limit(state, start, stop) == stop,
              do: flown(state, id, entry.body, result, absorbers, {fronts[id], occupancy}),
              else: state

          true ->
            state
        end
      end)

    case Structures.advance_waves(state, waves, context) do
      {st, extra} when map_size(extra) > 0 -> wake(commit({st, extra}))
      {st, _} -> wake(st)
    end
  end

  defp delivered(state, _id, _entry, {:delivered, {:retry, :target_unavailable}}), do: state

  defp delivered(state, id, entry, {:delivered, result}) do
    {state, extra, accepted} = Structures.deliver(state, id, result)
    next = HeatCommit.thermal_commit(state, [], extra)
    if accepted, do: state.projectile_backend.notify(receipt(entry.delivery), next.seq)
    next
  end

  @doc """
  战斗重构 Phase 2：同一飞行段内多候选接触的唯一优先级裁决。
  时刻最早者胜出；等时严格遵守 `盾 > 地形 > 胶囊`（命中前一拍立墙/开盾有效拦阻，命中后一拍不回溯）。
  """
  def select_earliest_contact(shield_hit, terrain, person) do
    terrain_t = if terrain, do: elem(terrain, 1), else: :infinity
    shield_t = if shield_hit, do: elem(shield_hit, 1), else: :infinity

    person_valid =
      case person do
        {t, _target} when t < terrain_t and t < shield_t -> {:person, person}
        _ -> nil
      end

    cond do
      person_valid != nil ->
        person_valid

      shield_hit != nil and shield_t <= terrain_t ->
        shield_hit

      terrain != nil ->
        terrain

      true ->
        nil
    end
  end

  defp flown(state, id, body, {:sample, age, actor, hit, sampled_us}, absorbers, proof),
    do: flown(state, id, body, {:sample, age, actor, hit, sampled_us, nil}, absorbers, proof)

  defp flown(
         state,
         id,
         body,
         {:sample, age, actor, hit, sampled_us, candidates},
         absorbers,
         {front, occupancy}
       ) do
    from = body.flight.age_s
    # 受击规则和释放共用提交时刻，几何只读各弦自己的时间窗。
    pose_now_us = MmoContracts.ServerTime.server_us(state.server_clock)

    {segments, cut} = trajectory(body, age, state.shard_bounds)
    until_s = if cut, do: elem(cut, 0), else: age

    {terrain, state} = walk(segments, body, state)

    # 动量切片 3b（C3 结构 ↔ 结构）：沿同一组弦段求与开启 `cpl.contact` 运行中结构的最早接触。
    shield_hit =
      Structures.walk_structures(
        segments,
        body.half,
        Structures.contact_targets(state, id, MapSet.new(), pose_now_us),
        body.t0_us
      )

    person =
      case hit do
        {fraction, target} when age > from ->
          t = from + (age - from) * fraction
          if t <= until_s, do: {t, target}

        _ ->
          nil
      end

    # 只有无本地接触且可完整移交的弦段，才能冻结等待目标准备时核实超时的前缘。
    {border, verify} =
      case front && Halo.border_hit(state, front, occupancy, cut) do
        {:verify, _, prefix} when terrain == nil and shield_hit == nil and person == nil ->
          {nil, prefix}

        {:verify, t, _} ->
          {{:domain, t, :missing_halo}, []}

        hit ->
          {hit, []}
      end

    terrain =
      if border != nil and (terrain == nil or elem(border, 1) < elem(terrain, 1)),
        do: border,
        else: terrain

    earliest = select_earliest_contact(shield_hit, terrain, person)

    # 仅处理真实命中之前的弦段，不允许隔墙采样。
    stop =
      case earliest do
        {:person, {t, _}} -> t
        nil -> until_s
        hit -> elem(hit, 1)
      end

    {state, absorbed?} =
      Supply.projectile(state, id, segments, stop, sampled_us, absorbers)

    age = until_s
    through_us = body.t0_us + round(age * 1.0e6)

    case earliest do
      nil when cut != nil ->
        {t, cell} = cut

        {state, t_eff, _, extra} =
          pre_contact_viscous(state, id, from, t, age, through_us, pose_now_us)

        state = Structures.advance(state, id, t_eff)
        state = if absorbed? or map_size(extra) > 0, do: commit({state, extra}), else: state
        Halo.transfer(state, id, cell, verify)

      {:person, {t, %{kind: :vehicle} = hull}} ->
        {state, t_eff, _, damp_extra} =
          pre_contact_viscous(state, id, from, t, age, through_us, pose_now_us)

        {state, extra} =
          Structures.land(state, id, t_eff, hull.impact_point, :vehicle, pose_now_us)

        commit({state, merge_viscous_extra(damp_extra, extra)})

      {:person, {t, target}} ->
        {state, t_eff, _rem_age, damp_extra} =
          pre_contact_viscous(state, id, from, t, age, through_us, pose_now_us)

        point = target.impact_point

        {state, hit_extra} =
          Structures.hit_body(state, id, t_eff, point, %{
            actor: actor,
            target: target,
            impact_time_us: target.impact_time_us,
            sampled_us: sampled_us,
            pose_now_us: pose_now_us
          })

        commit({state, merge_viscous_extra(damp_extra, hit_extra)})

      {:structure, t, target_id, point, normal} ->
        {state, t_eff, rem_age, damp_extra} =
          pre_contact_viscous(state, id, from, t, age, through_us, pose_now_us)

        {state, hit_extra} =
          if piercing?(body) do
            Structures.pierce_structure(state, id, target_id, t_eff, point, normal, rem_age, %{
              actor: actor,
              hit: hit,
              candidates: candidates,
              through_us: through_us,
              sampled_us: sampled_us,
              pose_now_us: pose_now_us
            })
          else
            Structures.hit_structure(state, id, target_id, t_eff, point, normal, pose_now_us)
          end

        commit({state, merge_viscous_extra(damp_extra, hit_extra)})

      {:terrain, t, point, target} ->
        {state, t_eff, rem_age, damp_extra} =
          pre_contact_viscous(state, id, from, t, age, through_us, pose_now_us)

        {state, hit_extra} =
          if target not in [:mechanism, :halo] and piercing?(body) do
            Structures.pierce_terrain(state, id, t_eff, point, target, rem_age, %{
              actor: actor,
              hit: hit,
              candidates: candidates,
              through_us: through_us,
              sampled_us: sampled_us,
              pose_now_us: pose_now_us
            })
          else
            Structures.land(state, id, t_eff, point, target, pose_now_us)
          end

        extra = merge_viscous_extra(damp_extra, hit_extra)

        if is_map_key(body, :meteor) and target not in [:mechanism, :halo] do
          Meteor.impact(state, id, point, body.meteor, extra)
        else
          commit({state, extra})
        end

      {:domain, t, reason} ->
        Logger.warning(
          "voxel_structure_out_of_domain sid=#{inspect(id)} t_s=#{t} reason=#{inspect(reason)}"
        )

        state |> Structures.advance(id, t) |> Structures.dissipate(id, :out_of_domain) |> commit()

      nil ->
        dt = max(0.0, age - from)

        # 动量切片 3b（C3-C）：未碰撞时先检查黏滞减速场，再执行 `move.track` 物理跟踪转向。
        case Structures.apply_viscous_damping(
               state,
               id,
               age,
               dt,
               through_us,
               pose_now_us
             ) do
          {next_state, damp_extra, true} ->
            case Structures.apply_homing_steering(next_state, id, 0.0, dt, through_us, candidates) do
              {steered_state, steer_extra, true} ->
                commit({steered_state, merge_viscous_extra(damp_extra, steer_extra)})

              {steered_state, _steer_extra, false} ->
                commit({steered_state, damp_extra})
            end

          {next_state, _extra, false} ->
            case Structures.apply_homing_steering(next_state, id, age, dt, through_us, candidates) do
              {steered_state, steer_extra, true} ->
                commit({steered_state, steer_extra})

              {steered_state, _steer_extra, false} ->
                next_state = Structures.advance(steered_state, id, age)

                # 无碰撞时，只有发生实际能量转移才需要把飞行进度、双方储能与签名立即一并持久化。
                if absorbed?, do: commit({next_state, %{}}), else: next_state
            end
        end
    end
  end

  # C8 (#09)：同拍先穿黏滞场再命中时，先结算 `[from, t_hit]` 场内阻尼，再让接触与续飞消费同一剩余速度与动能。
  defp pre_contact_viscous(state, id, from, t_hit, age, sampled_us, pose_now_us) do
    dt_before = max(0.0, t_hit - from)

    if dt_before > 1.0e-9 do
      case Structures.apply_viscous_damping(state, id, t_hit, dt_before, sampled_us, pose_now_us) do
        {next_state, extra, true} ->
          {next_state, 0.0, max(0.0, age - t_hit), extra}

        {next_state, _extra, false} ->
          {next_state, t_hit, age, %{}}
      end
    else
      {state, t_hit, age, %{}}
    end
  end

  defp merge_viscous_extra(damp_extra, hit_extra) when map_size(damp_extra) == 0, do: hit_extra

  defp merge_viscous_extra(damp_extra, hit_extra) do
    Map.merge(damp_extra, hit_extra, fn
      :structures, a, b -> Map.merge(a, b)
      :bursts, a, b -> Map.merge(a, b)
      _k, _a, b -> b
    end)
  end

  @doc "贴墙零时有初速发射的即时接触结算：复走统一穿甲/落地接触出口，不绕过地形伤害与〈遇〉规则。"
  def settle_zero_flight(state, id, target, actor) do
    entry = Map.fetch!(Structures.all(state), id)
    body = entry.body
    now_us = MmoContracts.ServerTime.server_us(state.server_clock)

    if piercing?(body) do
      sampled_body =
        Structures.sampled(%{body | contact: nil, flight: %{age_s: 0.0, source: nil}}, actor)

      state =
        update_in(state.thermal.structures[id], fn e ->
          %{e | body: sampled_body}
        end)

      commit(
        Structures.pierce_terrain(state, id, 0.0, body.rest, target, 0.0, %{
          actor: actor,
          hit: nil,
          candidates: nil,
          sampled_us: now_us,
          pose_now_us: now_us
        })
      )
      |> wake()
    else
      commit(Structures.land(state, id, 0.0, body.rest, target, now_us))
    end
  end

  defp commit({state, extra}) do
    {e3_jobs, extra} = Map.pop(extra, :_e3_jobs, [])

    next =
      case Map.pop(extra, :_voxel_damage) do
        {nil, clean} ->
          HeatCommit.thermal_commit(state, [], clean)

        {%{rows: rows, dead: []}, clean} ->
          HeatCommit.thermal_commit(state, rows, clean)

        {%{rows: rows, dead: dead}, clean} ->
          rows = Enum.map(rows, fn t -> if t.hp == 0.0, do: %{t | flags: 1}, else: t end)

          state = %{
            state
            | damage:
                Enum.reduce(rows, state.damage, fn t, all ->
                  Map.put(all, VoxelRegion.Damage.key(t), t)
                end)
          }

          macros = for t <- dead, t.granularity == 0, do: {VoxelRegion.Damage.macro(t), 0}

          dead_g1_fine =
            for t <- dead,
                t.granularity == 1,
                Map.has_key?(t, :fine_brick),
                do: %{
                  micro: t.micro,
                  owner: t.owner,
                  material: t.material,
                  fine_brick: t.fine_brick
                }

          dead_g1_micros =
            for t <- dead, t.granularity == 1, not Map.has_key?(t, :fine_brick), do: t.micro

          {pruned_micros, pruned_fine} =
            VoxelRegion.World.DebrisPruner.prune_after_removals(
              state,
              :system,
              dead_g1_micros,
              dead_g1_fine
            )

          removed_micros = Enum.uniq(dead_g1_micros ++ Enum.map(pruned_micros, & &1.micro))
          fine_removed_bricks = dead_g1_fine ++ pruned_fine
          owners = MapSet.new(for t <- dead, t.granularity == 2, do: t.owner)
          attachments = MapSet.new(for t <- dead, t.granularity == 3, do: t.incarnation)

          settlement =
            %{property_states: rows}
            |> Map.merge(clean)
            |> then(
              &if(removed_micros != [],
                do: Map.put(&1, :removed_micros, removed_micros),
                else: &1
              )
            )
            |> then(
              &if(fine_removed_bricks != [],
                do: Map.put(&1, :fine_removed_bricks, fine_removed_bricks),
                else: &1
              )
            )

          {:ok, next} =
            VoxelRegion.World.Liquids.commit_liquid(
              state,
              :system,
              %{},
              settlement,
              macros,
              owners,
              attachments
            )

          next
      end

    Enum.each(e3_jobs, & &1.())
    next
  end

  @doc "初段和穿甲余程共用可读域及实占用扫掠；余程排除本次已击穿格。"
  def walk(segments, body, state, broken \\ MapSet.new())
  def walk([], _body, state, _broken), do: {nil, state}

  def walk([{t0, t1, a, b} | rest], body, state, broken) do
    radius = terrain_radius(body)

    case readable_regions(state, owned_regions(state[:shard_bounds], a, b, radius)) do
      {:error, reason, state} ->
        {{:domain, t0, reason}, state}

      {:ok, state} ->
        shape = if body.shape == 0, do: radius, else: body.half
        mechanism = Mechanisms.projectile_contact(state, {t0, t1, a, b}, shape, body.t0_us)
        {hit, state} = Structures.sweep(a, b, shape, state, broken)

        case hit do
          nil when mechanism == nil ->
            walk(rest, body, state, broken)

          nil ->
            {mechanism, state}

          {f, _, _} when mechanism != nil and elem(mechanism, 1) < t0 + (t1 - t0) * f ->
            {mechanism, state}

          {f, point, target} ->
            {{:terrain, t0 + (t1 - t0) * f, point, target}, state}
        end
    end
  end

  defp terrain_radius(%{shape: 0, half: {r, _, _}}), do: r
  defp terrain_radius(_), do: 0

  @doc "按走廊顺序读取 L0 页，遇到不可读页立即返回区域与原因。"
  def readable_regions(state, regions) do
    Enum.reduce_while(regions, {:ok, state}, fn region, {:ok, state} ->
      case decoded(state, 0, region) do
        {:ok, _payload, state} -> {:cont, {:ok, state}}
        {:error, reason, state} -> {:halt, {:error, {region, reason}, state}}
      end
    end)
  end

  defp corridor_regions({{_, _, a, b}}), do: Damage.segment_regions(a, b)

  # 多个出发点界定连续的局部形成域，逐时段包住其间所有可能的平移弦段。
  defp corridor_regions(chords) do
    rs = for {_, _, a, b} <- Tuple.to_list(chords), page <- Damage.segment_regions(a, b), do: page
    [xs, ys, zs] = for i <- 0..2, do: Enum.map(rs, &elem(&1, i))

    for x <- Enum.min(xs)..Enum.max(xs),
        y <- Enum.min(ys)..Enum.max(ys),
        z <- Enum.min(zs)..Enum.max(zs),
        do: {x, y, z}
  end

  @doc "预测止于本片首个出口。重力只改变 Y，XZ 匀速，整段裁剪与逐弦交接时刻一致。"
  def prediction_horizon(nil, _, _, horizon), do: horizon

  def prediction_horizon(bounds, start, velocity, horizon) do
    if ShardBounds.owns_cell?(bounds, Semblance.macro(start)) do
      finish = Semblance.position(start, velocity, horizon, true)
      {[{_, t, _, _}], _} = ShardBounds.cut(bounds, [{0.0, horizon, start, finish}])
      t
    else
      0.0
    end
  end

  @doc """
  读取闭包的飞行走廊（魔法 v2 切片 5b）：`Structures.flight_plan/6` 的计划 → 精确 L0 页键。对每个出发点按
  `Magic.Semblance.flight_segments/2` 切出 0 … 预计飞行时长 T 的弦段，单起点沿弦枚举，多起点取同一时段的局部包围范围，
  全部合并。弹道预测（`readable_regions/2`）只读 L0 canonical，不写粗层也不读邻页 ring，因此不附带 L1–L5 粗层祖页。
  T 由报价推导（`Structures.flight_horizon_s/4`），与施放时预测同一上界；T 之后的飞行由本模块的页闸按段装入，
  读不出 canonical 时按显式规则散解，所以走廊不必覆盖整个飞行。
  """
  def corridor_keys(
        %{starts: starts, velocity: velocity, massless: massless, horizon_s: horizon},
        bounds \\ nil
      ) do
    # 多起点包围盒不能用最早出口截短所有路径，按页裁掉片外部分。
    horizon =
      case starts do
        [start] -> prediction_horizon(bounds, start, velocity, horizon)
        _ -> horizon
      end

    starts
    |> Enum.map(
      &Semblance.flight_segments(
        %{origin: &1, velocity: velocity, age_s: 0.0, massless: massless},
        horizon
      )
    )
    |> Enum.zip()
    |> Enum.flat_map(&corridor_regions/1)
    |> Enum.uniq()
    |> Enum.filter(&ShardBounds.owns_l0_region?(bounds, &1))
    |> Enum.map(&{0, &1})
  end

  @doc "本轮采样所需的全部 L0 页，兼容本地五元与带候选六元采样。"
  def result_keys(state, results) do
    {impact, reads} = result_pages(state, results)
    Enum.uniq(impact ++ reads)
  end

  @doc "分别返回可能破坏地形的实体弦段页、只读的波包与追踪视线页。"
  def result_pages(state, {results, _evidence}), do: result_pages(state, results)

  def result_pages(state, results) do
    all = Structures.all(state)

    flights =
      for {id, from, result} <- results,
          {:ok, age} <- [sample_age(result)],
          %{body: %{flight: %{age_s: ^from}} = body} <- [all[id]],
          do: {body, age}

    {impact, waves} = flight_pages(flights, state[:shard_bounds])

    homing =
      for {id, from, {:sample, age, _, _, _, eligible}} <- results,
          is_list(eligible),
          %{body: %{flight: %{age_s: ^from}} = body} <- [all[id]],
          {pos, dir, range} <- [Structures.homing_ray(body, age, eligible)],
          region <- Damage.los_regions(pos, dir, range),
          do: {0, region}

    landing =
      for {id, from, result} <- results,
          %{body: %{infowave: wave} = body} = entry <- [all[id]],
          not wave.anchor_lost,
          landing?(body, from, result),
          cell <- Structures.wave_landing_cells(entry, state.magic),
          do: {0, region_of(cell)}

    {impact, Enum.uniq(waves ++ homing ++ landing)}
  end

  defp landing?(%{flight: nil}, :decoding, {:decode, _}), do: true

  defp landing?(%{flight: %{age_s: from}, flight_s: finish}, from, {:sample, age, _, _, _}),
    do: age >= finish

  defp landing?(_, _, _), do: false

  defp flight_pages(flights, bounds) do
    {waves, shots} = Enum.split_with(flights, fn {body, _} -> is_map_key(body, :infowave) end)
    keys = for {body, age} <- waves, page <- wave_regions(body, age), uniq: true, do: {0, page}
    {chord_keys(shots, bounds), keys}
  end

  defp wave_regions(body, age) do
    {origin, dir, range, until_s} = Structures.infowave_ray(body, age)
    pages = Damage.ray_regions(origin, dir, range)

    # 落点复验可能发现失锚，同拍剩余段从实际抵达位置重新起算。
    if until_s < age do
      next = body |> put_in([:flight, :age_s], until_s) |> put_in([:infowave, :anchor_lost], true)
      pages ++ wave_regions(next, age)
    else
      pages
    end
  end

  defp trajectory(body, age, bounds) do
    shot = %{
      origin: body.origin,
      velocity: body.velocity,
      age_s: body.flight.age_s,
      massless: body.massless
    }

    ShardBounds.cut(bounds, Semblance.flight_segments(shot, age))
  end

  defp owned_regions(bounds, a, b, radius) do
    Enum.filter(Semblance.sphere_regions(a, b, radius), &ShardBounds.owns_l0_region?(bounds, &1))
  end

  @doc "发射只预热未来一个驻留窗口的 L0 走廊，不做命中预测。"
  def preheat(bounds, launch) do
    {segments, _} =
      ShardBounds.cut(
        bounds,
        Semblance.flight_segments(Map.put(launch, :age_s, 0.0), @lookahead_s)
      )

    for {_, _, a, b} <- segments,
        page <- owned_regions(bounds, a, b, launch.radius_m),
        uniq: true,
        do: {0, page}
  end

  defp chord_keys(flights, bounds) do
    for {body, age} <- flights,
        {segments, _} = trajectory(body, age, bounds),
        radius =
          if(is_map_key(body, :meteor),
            do: max(body.meteor.radius, terrain_radius(body)),
            else: terrain_radius(body)
          ),
        {_, _, a, b} <- segments,
        region <- owned_regions(bounds, a, b, radius),
        uniq: true,
        do: {0, region}
  end

  defp sample_age({:sample, age, _, _, _}), do: {:ok, age}
  defp sample_age({:sample, age, _, _, _, _}), do: {:ok, age}
  defp sample_age(_), do: :none

  @doc "驻留未来一秒弦段，实体弹道保留祖页，波包只读 L0。"
  def residency_dependencies(state) do
    flights =
      for {_, %{body: %{flight: %{age_s: age}} = body}} <- Structures.flights(state),
          do: {body, age + @lookahead_s}

    {impact, waves} = flight_pages(flights, state[:shard_bounds])
    {:ok, {Pages.with_ancestors(impact), waves, []}}
  end

  @doc "可观测：每个飞行体已推进的飞行时长、墙钟应到时长、落后量与等待原因；冻结交付单列。"
  def progress(state) do
    now = MmoContracts.ServerTime.server_us(state.server_clock)

    reason =
      cond do
        PageLoad.failure(state) != nil -> :page_io_failed
        state.page_store.level in [:mid, :hard] -> :writeback
        state.projectile_task != nil -> :sampling
        true -> :timer
      end

    flights =
      for {id, %{body: body}} <- Structures.flights(state) do
        {phase, elapsed, target, remaining} =
          case body.flight do
            nil ->
              wave = body.infowave
              elapsed = wave.decode_sampled_us - wave.decode_start_us
              goal = min(now, wave.decode_end_us) - wave.decode_start_us

              {:decoding, elapsed / 1.0e6, max(goal, elapsed) / 1.0e6,
               max(0, wave.decode_end_us - now)}

            flight ->
              phase = if is_map_key(body, :infowave), do: :transmitting, else: :flying
              {phase, flight.age_s, max((now - body.t0_us) / 1.0e6, flight.age_s), nil}
          end

        %{
          id: inspect(id),
          phase: phase,
          remaining_us: remaining,
          simulated_through_s: elapsed,
          target_through_s: target,
          lag_s: target - elapsed,
          wait_reason: reason,
          sampled:
            body.flight != nil and not is_map_key(body, :infowave) and
              state.projectile_backend != nil
        }
      end

    deliveries =
      for {id, %{delivery: d}} <- Structures.deliveries(state),
          do: %{id: inspect(id), target: d.target.id, q_mj: d.q_mj}

    %{flights: flights, deliveries: deliveries}
  end

  @doc """
  World 恢复时（W5-5）：仍在飞行的结构以 live 3 就地散解，一笔事务；冻结交付保留，之后照常重投。
  """
  def settle_restored(state) do
    case Structures.flights(state) do
      [] ->
        state

      flights ->
        {state, extra} =
          Enum.reduce(flights, {state, %{}}, fn {id, entry}, {state, extra} ->
            {state, more} =
              if Map.has_key?(entry.body, :infowave),
                do: Structures.advance_infowave(state, entry, :restored),
                else: Structures.dissipate(state, id, :restored)

            # 同名键（终止记录、能量爆发）都是按 id 的增量，逐键合并。
            {state, Map.merge(extra, more, fn _key, a, b -> Map.merge(a, b) end)}
          end)

        next = HeatCommit.thermal_commit(state, [], extra)

        Logger.info(
          "voxel_projectile_restored_dissipated world_seq=#{next.seq} structures=#{inspect(Enum.map(flights, &elem(&1, 0)))}"
        )

        next
    end
  end
end
