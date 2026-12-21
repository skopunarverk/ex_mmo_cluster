defmodule SceneServer.Movement.AOI do
  @moduledoc """
  Replication 独占的不可变 AOI 派生状态；32m 三维候选格与 30/34m 滞回。
  输入仅含已到 origin 的步后实体值，输出为 C1 生命周期和绝对快照。
  每个观察者用单调计数器分配关系 generation；离开即删关系，断线即删观察者。
  """
  alias MmoContracts.{Session, Movement, Relation}

  @cell_m 32
  @enter_m 30
  @leave_m 34

  # 水平扩展 D5（Slice 5）：百人同屏 AOI 距离/密度分级降频、静止抑制与单观察者每拍实体预算（60 Hz tick 基准，20 Hz publish = 3 tick）。
  # 小规模场景（可见邻居 ≤ 12）保持 20 Hz 全量无降频，保证小队/切磋零额外抖动；进入人群密度后自动启用 Interest LOD 与预算调度。
  @crowd_lod_threshold 12
  @dense_crowd_threshold 24
  @default_max_records_per_tick 16
  @stationary_pos_eps2 0.0001
  @stationary_vel_eps2 0.0025
  @stationary_keepalive_ticks 30

  @doc "创建空关系状态；不拥有进程、时钟或物理世界。"
  def new, do: %{}

  @doc """
  接收含 identity、entity ID/epoch、state、simulation_tick、collision_revision 的只读值与公共 tick。
  返回 `{新状态, 可靠 Enter/Leave 列表, Snapshot 列表}`；调用者先发送全部生命周期。
  """
  def update(aoi, entities, tick, opts \\ []) do
    frame = frame(entities)
    update_frame(aoi, frame, tick, Map.new(entities, &{&1.identity, true}), opts)
  end

  @doc "一次构造全部目标的不可变空间索引，供各观察者分组共用。"
  def frame(entities) do
    # 同一 incarnation 的本地结果、邻区帧和移交桥接只能形成一个目标；新会话代际优先。
    by_key =
      Enum.reduce(entities, %{}, fn entity, values ->
        Map.update(values, key(entity), entity, fn previous ->
          if {entity.identity.session_epoch, entity.simulation_tick} >
               {previous.identity.session_epoch, previous.simulation_tick},
             do: entity,
             else: previous
        end)
      end)

    # 目标键是 {entity_id, entity_epoch}：同 id 的两代可能同帧，按完整键排序，不落回 map 遍历次序。
    entities = by_key |> Map.values() |> Enum.sort_by(&key/1)
    grid = Enum.group_by(entities, &cell(&1.state.position))
    # 同格观察者复用排好序的候选集；关系顺序只在进入/离开时重建。
    candidates =
      Map.new(grid, fn {coord, _} ->
        {coord, candidates(grid, coord) |> Enum.sort_by(&key/1)}
      end)

    %{entities: entities, by_key: by_key, candidates: candidates}
  end

  @doc "只推进所给观察者的关系；目标来自完整帧，分组不改变代际和实际 tick。"
  def update_frame(
        aoi,
        %{entities: entities, by_key: by_key, candidates: candidates},
        tick,
        observers,
        opts \\ []
      ) do
    entities = Enum.filter(entities, &Map.has_key?(observers, &1.identity))
    max_records = Keyword.get(opts, :max_records_per_tick, @default_max_records_per_tick)

    # 目标 join 与首个 Player 结果之间可能有复制机会；已接管的观察者关系等待其值到达。
    retained_observers = Map.take(aoi, Map.keys(observers))

    {next, lifecycle, snapshots} =
      Enum.reduce(entities, {retained_observers, [], []}, fn observer,
                                                             {next, lifecycle, snapshots} ->
        {generation, visible, ordered} = Map.get(aoi, observer.identity, {0, %{}, []})

        # 保留关系仍在 34 米滞回区内时也要检查名牌，不能只检查 30 米进入候选。
        {retained, leaves} =
          Enum.reduce(ordered, {{generation, visible, []}, []}, fn target,
                                                                   {{gen, seen, updates} = acc,
                                                                    events} ->
            entity = by_key[target]

            if entity && visible?(observer.state.position, entity.state.position, true) do
              {track(observer, entity, target, acc), events}
            else
              {old, seen} = Map.pop!(seen, target)

              {{gen, seen, updates},
               [leave(observer.identity, target, old.generation, tick) | events]}
            end
          end)

        {generation, visible, enters} =
          Enum.reduce(candidates[cell(observer.state.position)], retained, fn entity,
                                                                              {_, seen, _} = acc ->
            target = key(entity)

            if entity.entity_id != observer.entity_id and not Map.has_key?(seen, target) and
                 visible?(observer.state.position, entity.state.position, false) do
              track(observer, entity, target, acc)
            else
              acc
            end
          end)

        ordered =
          if leaves == [] and enters == [],
            do: ordered,
            else: visible |> Map.keys() |> Enum.sort()

        {visible, selected} =
          select_snapshot_targets(observer, ordered, visible, by_key, tick, max_records)

        groups =
          Enum.reduce(selected, %{}, fn target, groups ->
            entity = Map.fetch!(by_key, target)

            record = %Movement.SnapshotRecord{
              entity_id: entity.entity_id,
              entity_epoch: entity.entity_epoch,
              interest_generation: visible[target].generation,
              collision_revision: entity.collision_revision,
              state: entity.state,
              life_generation: entity.life_generation,
              body_status: entity.body_status
            }

            Map.update(groups, entity.simulation_tick, [record], &[record | &1])
          end)

        messages =
          for {simulation_tick, records} <- Enum.sort(groups) do
            %Movement.Snapshot{
              identity: observer.identity,
              server_tick: simulation_tick,
              records: Enum.reverse(records)
            }
          end

        {Map.put(next, observer.identity, {generation, visible, ordered}),
         [Enum.reverse(leaves) ++ Enum.reverse(enters) | lifecycle], [messages | snapshots]}
      end)

    {next, lifecycle |> Enum.reverse() |> List.flatten(),
     snapshots |> Enum.reverse() |> List.flatten()}
  end

  @doc "立即清理断线实体/观察者；只给仍在场的观察者返回本代 Leave。"
  def remove(aoi, identity, entity_id, entity_epoch, tick) do
    target = {entity_id, entity_epoch}

    aoi
    |> Map.delete(identity)
    |> Enum.sort()
    |> Enum.reduce({new(), []}, fn {observer, {generation, visible, ordered}}, {next, events} ->
      {old, visible} = Map.pop(visible, target)
      leaves = if old == nil, do: [], else: [leave(observer, target, old.generation, tick)]

      {Map.put(next, observer, {generation, visible, List.delete(ordered, target)}),
       [leaves | events]}
    end)
    |> then(fn {state, events} -> {state, events |> Enum.reverse() |> List.flatten()} end)
  end

  @doc "只读关系/代际值，供 Scene observe 和自动化记录；不包含角色物理状态。"
  def observe(aoi) do
    aoi
    |> Enum.sort()
    |> Enum.map(fn {identity, {generation, visible, ordered}} ->
      %{
        identity: identity,
        last_generation: generation,
        visible:
          Enum.map(ordered, fn {id, epoch} = key ->
            %{
              entity_id: id,
              entity_epoch: epoch,
              interest_generation: Map.fetch!(visible, key).generation
            }
          end)
      }
    end)
  end

  # 档案是不可变值。稳定帧直接复用上次解析，权限变化而显示不变时只更新输入。
  defp track(observer, entity, target, {gen, seen, events} = acc) do
    viewer = Map.get(observer, :profile, Relation.blank())
    profile = Map.get(entity, :profile, Relation.blank())
    old = seen[target]

    if old && old.viewer == viewer && old.profile == profile do
      acc
    else
      {relation, source} = Relation.resolve(observer.entity_id, viewer, entity.entity_id, profile)

      label = %{
        name: profile.name || "",
        guild_name: org_name(profile.guild),
        nation_name: org_name(profile.nation),
        relation: Relation.code(relation),
        relation_source: source
      }

      if old && old.label == label do
        {gen, Map.put(seen, target, %{old | viewer: viewer, profile: profile}), events}
      else
        # RemoteStore 仅接纳观察者单调递增的 Enter，后续绝对快照与 Leave 必须使用新代次。
        gen = gen + 1

        pair =
          %{
            generation: gen,
            viewer: viewer,
            profile: profile,
            label: label,
            last_sent_tick: if(old, do: Map.get(old, :last_sent_tick), else: nil),
            last_fp: if(old, do: Map.get(old, :last_fp), else: nil),
            last_gen: if(old, do: Map.get(old, :last_gen), else: nil),
            last_stationary: if(old, do: Map.get(old, :last_stationary, false), else: false)
          }

        event =
          struct!(
            Session.EntityEnter,
            Map.merge(label, %{
              identity: observer.identity,
              entity_id: entity.entity_id,
              entity_epoch: entity.entity_epoch,
              interest_generation: gen,
              server_tick: entity.simulation_tick,
              state: entity.state,
              kind: entity.kind,
              life_generation: entity.life_generation,
              body_status: entity.body_status
            })
          )

        {gen, Map.put(seen, target, pair), [event | events]}
      end
    end
  end

  defp leave(identity, {id, epoch}, generation, tick),
    do: %Session.EntityLeave{
      identity: identity,
      entity_id: id,
      entity_epoch: epoch,
      interest_generation: generation,
      server_tick: tick
    }

  defp key(entity), do: {entity.entity_id, entity.entity_epoch}
  defp org_name(nil), do: ""
  defp org_name(org), do: org.name
  defp cell({x, y, z}), do: {floor(x / @cell_m), floor(y / @cell_m), floor(z / @cell_m)}

  defp candidates(grid, {x, y, z}) do
    for dx <- -1..1,
        dy <- -1..1,
        dz <- -1..1,
        entity <- Map.get(grid, {x + dx, y + dy, z + dz}, []),
        do: entity
  end

  @doc "角色与载具共用三维可见距离和滞回边界。"
  def visible?({ax, ay, az}, {bx, by, bz}, was_visible) do
    radius = if was_visible, do: @leave_m, else: @enter_m
    dist2({ax, ay, az}, {bx, by, bz}) <= radius * radius
  end

  defp dist2({ax, ay, az}, {bx, by, bz}) do
    dx = ax - bx
    dy = ay - by
    dz = az - bz
    dx * dx + dy * dy + dz * dz
  end

  # ---- 水平扩展 D5（Slice 5）：距离/密度 Interest LOD + 静止抑制 + 饥饿累加器实体预算调度 ----

  defp select_snapshot_targets(_observer, [], visible, _by_key, _tick, _max_records),
    do: {visible, []}

  defp select_snapshot_targets(_observer, ordered, visible, by_key, tick, _max_records)
       when length(ordered) <= @crowd_lod_threshold do
    visible =
      Enum.reduce(ordered, visible, fn target, acc ->
        entity = Map.fetch!(by_key, target)
        entry = Map.fetch!(acc, target)
        fp = entity_fingerprint(entity)
        Map.put(acc, target, stamp_sent(entry, tick, fp, zero_velocity?(entity.state.velocity)))
      end)

    {visible, ordered}
  end

  defp select_snapshot_targets(observer, ordered, visible, by_key, tick, max_records) do
    visible_count = length(ordered)
    obs_pos = observer.state.position

    {visible, candidates} =
      Enum.reduce(ordered, {visible, []}, fn target, {vis_acc, cand_acc} ->
        entity = Map.fetch!(by_key, target)
        entry = Map.fetch!(vis_acc, target)
        fp = entity_fingerprint(entity)
        last_tick = Map.get(entry, :last_sent_tick)

        if last_tick == nil do
          # 人群场景下首次入场已由可靠 EntityEnter 携带完整初始状态，记作初始同步基线，避免入场瞬时 UDP 洪峰。
          seeded = stamp_sent(entry, tick, fp, zero_velocity?(entity.state.velocity))
          {Map.put(vis_acc, target, seeded), cand_acc}
        else
          last_fp = Map.get(entry, :last_fp)
          last_gen = Map.get(entry, :last_gen)
          last_stationary = Map.get(entry, :last_stationary, false)

          discrete_change? = last_gen != entry.generation or discrete_changed?(last_fp, fp)
          stationary? = not discrete_change? and stationary_state?(last_fp, fp)
          motion_onset? = last_stationary and not stationary?

          {tier, period, weight} =
            cond do
              discrete_change? or motion_onset? ->
                {2, 1, 10.0}

              stationary? ->
                {0, @stationary_keepalive_ticks, 0.5}

              true ->
                moving_tier(dist2(obs_pos, entity.state.position), visible_count)
            end

          elapsed = max(1, tick - last_tick)

          if tier == 2 or elapsed >= period do
            # 饥饿累加器：未选中目标的 elapsed/period 逐拍单调增长，确保任何远端目标必在有界拍内胜出且零饿死。
            score = weight * (elapsed / period)
            {id, epoch} = target
            cand = {{tier, score, -id, -epoch}, target, fp, stationary?}
            {vis_acc, [cand | cand_acc]}
          else
            {vis_acc, cand_acc}
          end
        end
      end)

    chosen =
      if length(candidates) <= max_records do
        candidates
      else
        candidates
        |> Enum.sort_by(&elem(&1, 0), :desc)
        |> Enum.take(max_records)
      end

    visible =
      Enum.reduce(chosen, visible, fn {_, target, fp, stationary?}, acc ->
        Map.update!(acc, target, &stamp_sent(&1, tick, fp, stationary?))
      end)

    # 保持组内按完整 target 键升序，确保每条 Snapshot.records 严格按 entity_id 升序。
    selected = chosen |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    {visible, selected}
  end

  defp moving_tier(d2, visible_count) when visible_count <= @dense_crowd_threshold do
    cond do
      d2 <= 144.0 -> {1, 3, 1.8}
      d2 <= 484.0 -> {1, 6, 1.0}
      true -> {1, 12, 1.0}
    end
  end

  defp moving_tier(d2, _visible_count) do
    cond do
      d2 <= 64.0 -> {1, 3, 1.8}
      d2 <= 256.0 -> {1, 15, 1.0}
      true -> {1, 30, 1.0}
    end
  end

  defp entity_fingerprint(entity) do
    s = entity.state

    {s.position, s.velocity, s.grounded, s.yaw, s.wall_kick_used, s.mantle_phase,
     s.mantle_ticks_left, entity.collision_revision, entity.life_generation, entity.body_status}
  end

  defp discrete_changed?(nil, _fp), do: true

  defp discrete_changed?(
         {_, _, _, _, _, _, _, rev1, life1, body1},
         {_, _, _, _, _, _, _, rev2, life2, body2}
       ) do
    rev1 != rev2 or life1 != life2 or body1 != body2
  end

  defp stationary_state?(nil, _fp), do: false

  defp stationary_state?(
         {pos1, _v1, g1, y1, wk1, mp1, mt1, _, _, _},
         {pos2, v2, g2, y2, wk2, mp2, mt2, _, _, _}
       ) do
    g1 == g2 and y1 == y2 and wk1 == wk2 and mp1 == mp2 and mt1 == mt2 and
      zero_velocity?(v2) and dist2(pos1, pos2) < @stationary_pos_eps2
  end

  defp zero_velocity?({vx, vy, vz}), do: vx * vx + vy * vy + vz * vz < @stationary_vel_eps2

  defp stamp_sent(entry, tick, fp, stationary?) do
    Map.merge(entry, %{
      last_sent_tick: tick,
      last_fp: fp,
      last_gen: entry.generation,
      last_stationary: stationary?
    })
  end
end
