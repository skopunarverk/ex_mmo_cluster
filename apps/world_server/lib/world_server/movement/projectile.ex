defmodule WorldServer.Movement.Projectile do
  @moduledoc """
  全局系统功能：投射物查询/身体交付的组合边界，经显式 Scene 路由访问当前 Player 和野怪 Runtime；不持有结构或身体真值。

  设计 §12.1 的两个 Harm 判定点：World 异步采样任务调 `poll/3`（本模块按 `CombatAccess` 只取施法者可伤的人物），
  目标 owner 接纳交付时 `receive_effect` 再复核一次；不另设第三处。
  """
  require Logger
  alias SceneServer.Movement.CombatAccess
  alias SceneServer.Movement.{Player, Scene}
  alias VoxelRegion.Magic.Semblance

  @doc """
  同轮物理弹共享候选快照。沿有效期和实步确认连续前缀，缺样区可能遮挡时返回原年龄，
  不消费本段。已冻结交付不依赖本轮候选，单独提交。
  """
  def poll(shots, clock, scope \\ :static) do
    snapshot =
      if Enum.any?(shots, fn {_, shot} -> not Map.has_key?(shot, :impact_delivery) end) do
        {targets, gaps} = all_contexts(scope)
        {targets, gaps, MmoContracts.ServerTime.server_us(clock)}
      end

    {results, _} =
      Enum.map_reduce(shots, %{}, fn {id, s}, cache ->
        {result, cache} =
          case s do
            %{impact_delivery: hit} -> {{:delivered, deliver(hit)}, cache}
            _ -> sample(s, snapshot, cache)
          end

        {{id, s.age_s, result}, cache}
      end)

    results
  end

  @doc "在 World 之外读取存活目标和当前许可，起手失败不产生前摇或扣费。"
  def track_target(world, actor, id, life, scope \\ :static) do
    {targets, gaps} = all_contexts(scope)

    matching = Enum.filter(targets, &Semblance.tracked?(%{id: id, life_generation: life}, &1))

    case matching do
      [] ->
        cond do
          Enum.any?(targets, &(&1.id == id)) -> {:error, :stale_life}
          gaps != [] -> {:error, :target_unavailable}
          true -> {:error, :no_target}
        end

      [%{admission: {:error, _} = error}] ->
        error

      [target] ->
        if CombatAccess.permitted?(world, actor, target, actor[:legality_resolver]),
          do: :ok,
          else: {:error, :combat_not_permitted}

      _ ->
        {:error, :target_unavailable}
    end
  end

  defp all_contexts(:static),
    do: sample_routes(Application.get_env(:world_server, :movement_routes, %{}))

  defp all_contexts({id, owner}) do
    case WorldServer.WorldManager.lookup_route_by_world(id) do
      {:ok, {scene_id, %{world_ref: ^owner} = route}} -> sample_routes(%{scene_id => route})
      :error -> {[], [nil]}
      {:ok, _} -> {[], [nil]}
    end
  end

  defp sample_routes(routes) do
    samples =
      Map.new(routes, fn {id, route} ->
        {id, safe_scene_call({id, fn -> Scene.projectile_targets(route.scene_ref) end})}
      end)

    targets =
      for {id, {:ok, ts}} <- Enum.sort(samples),
          t <- ts,
          t[:status] != :dead,
          do: Map.put(t, :scene_bounds, routes[id][:bounds])

    gaps = for {id, {:unavailable, _}} <- samples, do: routes[id][:bounds]
    {targets, gaps}
  end

  defp safe_scene_call({id, fun}) do
    case fun.() do
      :unavailable -> unavailable(id, :unavailable)
      {:unavailable, reason} -> unavailable(id, reason)
      result -> result
    end
  catch
    :exit, reason -> unavailable(id, reason)
  end

  defp unavailable(id, reason) do
    Logger.warning(fn ->
      Jason.encode!(%{
        event: :projectile_scene_unavailable,
        scene_id: id,
        reason: inspect(reason)
      })
    end)

    {:unavailable, reason}
  end

  # 缺样的 Scene 只能按权威域排除。已发布目标可进一步按 owner 的最大位移排除。
  defp intersects?(nil, _, _), do: true
  defp intersects?(bounds, box, r), do: Semblance.intersects?(bounds, box, r)

  defp sample(s, {targets, gaps, now}, cache) do
    from = s.t0_us + round(s.age_s * 1.0e6)
    stop = max(from, min(now, Map.get(s, :mech_end_us, now)))
    box = Semblance.flight_box(s, (stop - s.t0_us) / 1.0e6)

    if Enum.any?(gaps, &intersects?(&1, box, s.radius_m)) do
      {{:sample, s.age_s, s.projectile_source, nil, now, []}, cache}
    else
      actor = live_source(s.projectile_source, targets)

      possible =
        for target <- targets,
            target.valid_from_us < stop,
            target[:kind] == :vehicle or
              (actor != nil and target.id != actor.cid and
                 Map.get(target, :admission, :accept) == :accept),
            tracked?(s, target) or intersects?(target.scene_bounds, box, s.radius_m),
            do: target

      through =
        Enum.reduce(possible, stop, fn target, limit ->
          case Semblance.coverage(target.trajectory, target.valid_from_us, from, limit) do
            {:gap, cut, resume} ->
              Logger.warning(fn ->
                Jason.encode!(%{
                  event: :projectile_history_gap,
                  target: inspect(target.id),
                  from_us: cut,
                  next_us: resume
                })
              end)

              cut

            {:ok, cut} when cut < limit ->
              if tracked?(s, target),
                do: cut,
                else: safe_until(target, box, s.radius_m, cut, limit)

            {:ok, cut} ->
              cut
          end
        end)

      age = max(s.age_s, (through - s.t0_us) / 1.0e6)
      segments = Semblance.flight_segments(s, age)

      candidates =
        for target <- possible,
            target.valid_from_us < through,
            windows = Semblance.target_windows(segments, s.t0_us, s.radius_m, target),
            windows != [] or tracked?(s, target) or
              (s[:piercing] == true and along_path?(target, box, s.radius_m, from, through)),
            do: {target, windows}

      {eligible, cache} =
        Enum.map_reduce(candidates, cache, fn
          {%{kind: :vehicle}, _} = hull, cache ->
            {hull, cache}

          {target, _} = candidate, cache ->
            key = {actor, target.identity, target.id, target.life_generation}

            allowed =
              Map.get_lazy(cache, key, fn ->
                CombatAccess.permitted?(
                  target_world(target),
                  actor,
                  target,
                  actor[:legality_resolver]
                )
              end)

            {if(allowed, do: candidate), Map.put(cache, key, allowed)}
        end)

      eligible = Enum.reject(eligible, &is_nil/1)

      hit =
        case Semblance.first_target(eligible, s.radius_m, s.t0_us) do
          nil -> nil
          {t, target} -> {(t - s.age_s) / (age - s.age_s), target}
        end

      # 首触单独携带接触步，追踪和余程只拿截止姿态与原始轨迹，绝不按裸 id 替换。
      projected =
        for {target, _} <- eligible,
            do: if(tracked?(s, target), do: Semblance.at_time(target, through), else: target)

      {{:sample, age, actor, hit, now, projected}, cache}
    end
  end

  # 每轴距离给出最早可能进入包络的时刻。只证明此前不相交，不预测任何未来位置。
  defp safe_until(
         %{reach_mps: speed, trajectory: [{_, stop, _, p} | _]} = target,
         {lo, hi},
         r,
         cut,
         limit
       )
       when speed > 0 and is_number(speed) do
    distance =
      Enum.max(for i <- 0..2, do: max(elem(lo, i) - elem(p, i), elem(p, i) - elem(hi, i)))

    clearance = distance - r - Semblance.extent(target)
    first = stop + floor(clearance * 1.0e6 / speed)
    min(limit, max(cut, first))
  end

  defp safe_until(_, _, _, cut, _), do: cut

  defp along_path?(target, box, r, from, through) do
    Enum.any?(target.trajectory, fn {a, b, p, q} ->
      a < through and b > from and intersects?({p, q}, box, r + Semblance.extent(target))
    end)
  end

  defp tracked?(s, target), do: Semblance.tracked?(s[:track_target], target)

  defp target_world(target) do
    case WorldServer.Movement.route(target.identity.scene_id) do
      {:ok, route} -> route[:world_ref]
      {:error, :scene_unavailable} -> nil
    end
  end

  defp live_source(nil, _), do: nil
  defp live_source(%{kind: :world} = source, _), do: source

  defp live_source(source, targets) do
    # 移交重叠期沿用 Movement.character_owner 的最新会话规则，不能跨生命归因。
    live =
      targets
      |> Enum.filter(&(&1.id == source.cid and &1.life_generation == source.life_generation))
      |> Enum.max_by(& &1.identity.session_epoch, fn -> nil end)

    case live do
      nil ->
        source

      %{position: {x, y, z}} ->
        source
        |> Map.merge(Map.take(live, [:guild_id, :nation_id]))
        |> Map.put(:controller, Map.get(live, :kind, :player))
        |> Map.put_new(:entity_epoch, live.entity_epoch)
        |> Map.merge(%{
          identity: live.identity,
          position: live.position,
          feet: {x, y - live.profile.half_height, z}
        })
    end
  end

  @doc "动量切片 3（E3）：异步收集全集群当前存活角色的实时上下文（位置、速度、质量、胶囊），供 World 裁决爆发冲击波。"
  def burst_candidates(scope \\ :static),
    do: Enum.reject(elem(all_contexts(scope), 0), &(&1[:kind] == :vehicle))

  @doc "冻结交付仅保留目标身份。野怪按身份内 Scene 与本地号路由，交同代 Runtime 接纳。"
  def deliver(hit) do
    case hit[:actor] do
      %{identity: %{scene_id: id}} when is_map_key(hit, :q_j) ->
        case WorldServer.Movement.route(id) do
          {:ok, route} -> deliver_target(Map.put(hit, :source_scene, route.scene_ref))
          {:error, _} -> deliver_target(hit)
        end

      _ ->
        deliver_target(hit)
    end
  end

  defp deliver_target(%{target: %{identity: %{mob: true, scene_id: scene_id, mob_id: id}}} = hit) do
    with {:ok, route} <- WorldServer.Movement.route(scene_id) do
      safe_scene_call({scene_id, fn -> Scene.receive_mob_effect(route.scene_ref, id, hit) end})
    end
    |> case do
      {:unavailable, _} ->
        mob_unavailable(hit.key)

      {:error, reason}
      when reason in [
             :timeout,
             :request_expired,
             :invalid_state,
             :unavailable,
             :scene_unavailable
           ] ->
        mob_unavailable(hit.key)

      result ->
        result
    end
  end

  defp deliver_target(hit) do
    target_scene =
      case hit.target.identity do
        %{scene_id: id} -> id
        _ -> nil
      end

    case safe_scene_call(
           {target_scene, fn -> WorldServer.Movement.character_owner(hit.target.id) end}
         ) do
      {:unavailable, _} ->
        {:retry, :target_unavailable}

      nil ->
        {:retry, :target_unavailable}

      target ->
        case Player.receive_effect(target.player, hit) do
          {:error, :invalid_state} -> {:retry, :target_unavailable}
          result -> result
        end
    end
  end

  # World 的爆发只投递一次，明确未交付才会退回预留能量。普通飞行体保留冻结重投。
  defp mob_unavailable({:burst_shockwave, _, _, _}), do: {:error, :target_unavailable}
  defp mob_unavailable(_), do: {:retry, :target_unavailable}

  @doc "最终 World 事务之后向双方当前匹配生命/会话发送相同收据（跳过无玩家身份的世界源）。"
  def notify(hit, seq) do
    with %{scene_id: id} <- hit.target.identity,
         {:ok, route} <- WorldServer.Movement.route(id) do
      send(
        route.scene_ref,
        {:combat_event, hit.position, [hit.actor.cid, hit.target.id],
         Scene.projectile_message(nil, hit, seq)}
      )
    end

    for {id, %{scene_id: scene_id} = identity, life} <- [
          {hit.actor.cid, hit.actor.identity, hit.actor.life_generation},
          {hit.target.id, hit.target.identity, hit.target.life_generation}
        ],
        not match?(%{mob: true}, identity) do
      with {:ok, route} <- WorldServer.Movement.route(scene_id) do
        send(route.scene_ref, {:projectile_receipt, id, identity, life, hit, seq})
      end
    end

    :ok
  end

  @doc "结构间无角色受害者，按所在区停火规则裁决，飞地由调用方在保护提交版本核对。"
  def structure_permitted?(world_id, xz) do
    zone = WorldServer.Sovereignty.inspect_zone(world_id, xz)

    not match?(
      {:blocked, _},
      MmoContracts.CombatLegality.evaluate(%{zone: zone, attacker: %{kind: :world}})
    )
  catch
    :exit, reason ->
      Logger.error("structure_zone_unavailable reason=#{inspect(reason)}")
      false
  end
end
