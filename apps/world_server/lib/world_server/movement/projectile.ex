defmodule WorldServer.Movement.Projectile do
  @moduledoc """
  全局系统功能：投射物查询/身体交付的组合边界，经显式 Scene 路由访问当前 Player 和野怪 Runtime；不持有结构或身体真值。

  设计 §12.1 的两个 Harm 判定点：World 异步采样任务调 `poll/2`（本模块按 `CombatAccess` 只取施法者可伤的人物），
  目标 owner 接纳交付时 `receive_effect` 再复核一次；不另设第三处。
  """
  require Logger
  alias SceneServer.Movement.CombatAccess
  alias SceneServer.Movement.{Player, Scene}
  alias VoxelRegion.Magic.Semblance

  @doc """
  同轮所有飞行体共享一次候选快照与采样时刻。缺样区可能遮挡时返回原年龄，
  不消费本段。已冻结交付不依赖本轮候选，单独提交。
  """
  def poll(shots, clock) do
    snapshot =
      if Enum.any?(shots, fn {_, shot} -> not Map.has_key?(shot, :impact_delivery) end) do
        {targets, gaps} = all_contexts()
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
  def track_target(world, actor, id, life) do
    {targets, gaps} = all_contexts()

    case Enum.find(targets, &(&1.id == id)) do
      nil when gaps != [] ->
        {:error, :target_unavailable}

      nil ->
        {:error, :no_target}

      %{life_generation: ^life, admission: {:error, _} = error} ->
        error

      %{life_generation: ^life} = target ->
        if CombatAccess.permitted?(world, actor, target, actor[:legality_resolver]),
          do: :ok,
          else: {:error, :combat_not_permitted}

      _ ->
        {:error, :stale_life}
    end
  end

  defp all_contexts do
    routes = Application.get_env(:world_server, :movement_routes, %{})

    samples =
      Map.new(routes, fn {id, route} ->
        {id, safe_scene_call({id, fn -> Scene.projectile_targets(route.scene_ref) end})}
      end)

    targets = for {_, {:ok, ts}} <- Enum.sort(samples), t <- ts, t.status != :dead, do: t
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

  # bounds 必须覆盖全区可命中体积。无界信息时不能排除任何弦段。
  defp intersects?(nil, _, _), do: true

  defp intersects?({lo, hi}, segments, radius) do
    Enum.any?(segments, fn {_, _, a, b} ->
      Enum.all?(0..2, fn axis ->
        x = elem(a, axis)
        y = elem(b, axis)
        min(x, y) - radius <= elem(hi, axis) and max(x, y) + radius >= elem(lo, axis)
      end)
    end)
  end

  # 飞行体是 World 的结构形状（魔法 v2 切片 5，`VoxelRegion.World.Projectiles`）：施法者身份、弹道（origin、velocity、
  # massless）、t0、已推进时长与扫掠半径。没有寿命上限：飞行的终止（接触、衰竭、离开可读范围）都由 World 判定，
  # 这里只把墙钟时长推进到当前采样时刻。
  #
  # 规则口径：
  # - 已离膛的玩家物理弹丸不受施法者随后死亡或切区影响：施法者仍存活时刷新其当前位置，否则沿用发射时冻结的 `source.position`。
  # - 工坊轨道炮等世界源（`kind: :world, cid: 0, identity: nil`）按发射位置与目标 `Harm` 战斗域判定命中，不虚构玩家身份。
  defp sample(s, {targets, gaps, now}, cache) do
    # 缺少边界时不构造随暂停时长增长的弦段列表。
    age = if nil in gaps, do: s.age_s, else: max(s.age_s, (now - s.t0_us) / 1.0e6)
    segments = Semblance.flight_segments(s, age)

    if Enum.any?(gaps, &intersects?(&1, segments, s.radius_m)) do
      {{:sample, s.age_s, s.projectile_source, nil, now, []}, cache}
    else
      actor = live_source(s.projectile_source, targets)
      world_source? = Map.get(actor, :kind) == :world

      # 先判弦段包围与追踪绑定，再按同轮、同一来源和目标快照复用判词。最终接纳仍重新查询。
      candidates =
        for target <- targets,
            world_source? or target.id != actor.cid,
            Map.get(target, :admission, :accept) == :accept,
            get_in(s, [:track_target, :id]) == target.id or
              intersects?(
                {target.position, target.position},
                segments,
                s.radius_m + target.profile.half_height
              ),
            do: target

      {eligible, cache} =
        Enum.map_reduce(candidates, cache, fn target, cache ->
          key = {actor, target.identity, target.id, target.life_generation}

          case cache do
            %{^key => allowed} ->
              {if(allowed, do: target), cache}

            _ ->
              allowed =
                CombatAccess.permitted?(
                  target_world(target),
                  actor,
                  target,
                  actor[:legality_resolver]
                )

              {if(allowed, do: target), Map.put(cache, key, allowed)}
          end
        end)

      eligible = Enum.reject(eligible, &is_nil/1)

      hits =
        for {t0, t1, a, b} <- segments,
            target <- eligible,
            {:ok, t} <- [
              Semblance.segment_capsule(a, b, s.radius_m, target.position, target.profile)
            ],
            do: {(t0 + (t1 - t0) * t - s.age_s) / (age - s.age_s), target}

      hit = Enum.min_by(hits, fn {t, target} -> {t, target.id} end, fn -> nil end)
      {{:sample, age, actor, hit, now, eligible}, cache}
    end
  end

  defp target_world(target) do
    routes = Application.get_env(:world_server, :movement_routes, %{})
    get_in(routes, [target.identity.scene_id, :world_ref])
  end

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
  def burst_candidates, do: elem(all_contexts(), 0)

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
