defmodule WorldServer.Movement.Projectile do
  @moduledoc """
  全局系统功能：投射物查询/身体交付的组合边界，经显式 Scene 路由访问当前 Player；不持有结构或身体真值。

  设计 §12.1 的两个 Harm 判定点：World 异步采样任务调 `poll/2`（本模块按 `Harm.permitted?/3` 只取施法者可伤的人物），
  Player 接纳交付时 `receive_effect` 再复核一次；不另设第三处。
  """
  alias MmoContracts.Harm
  alias SceneServer.Movement.{Player, Scene}
  alias VoxelRegion.Magic.Semblance

  @doc """
  在 World 异步工作中逐个处理飞行体：冻结交付 → `{:delivered, deliver/1 的结果}`；飞行体 → 采当前人物，
  `{:sample, 墙钟时长, 施法者（位置取当前）, {弦段内比例, 命中人物上下文} | nil, 采样时刻}`。返回 `[{id, 发出时的 age_s, 结果}]`。
  位置只归属这一实际采样时刻（World 的服务器时间线时钟）。
  """
  def poll(shots, clock) do
    Enum.map(shots, fn {id, s} ->
      result =
        case s do
          %{impact_delivery: hit} -> {:delivered, deliver(hit)}
          _ -> sample(s, clock)
        end

      {id, s.age_s, result}
    end)
  end

  # 沿全集群已部署 Scene 路由收集可命中候选人物（单区未启动时优雅跳过），解决跨 Scene 弹丸对邻区玩家隐身。
  defp all_contexts do
    routes = Application.get_env(:world_server, :movement_routes, %{})

    for {_scene_id, route} <- Enum.sort(routes),
        {:ok, players} <- [safe_scene_call(fn -> Scene.tool_candidates(route.scene_ref) end)],
        player <- players,
        {:ok, context} <- [Player.hit_context(player)] do
      context
    end
  end

  defp safe_scene_call(fun) do
    fun.()
  catch
    :exit, {:noproc, _} -> {:error, :scene_unavailable}
    :exit, {:nodedown, _} -> {:error, :scene_unavailable}
    :exit, {:normal, _} -> {:error, :scene_unavailable}
    :exit, {:shutdown, _} -> {:error, :scene_unavailable}
  end

  # 飞行体是 World 的结构形状（魔法 v2 切片 5，`VoxelRegion.World.Projectiles`）：施法者身份、弹道（origin、velocity、
  # massless）、t0、已推进时长与扫掠半径。没有寿命上限：飞行的终止（接触、衰竭、离开可读范围）都由 World 判定，
  # 这里只把墙钟时长推进到当前采样时刻。
  #
  # 规则口径：
  # - 已离膛的玩家物理弹丸不受施法者随后死亡或切区影响：施法者仍存活时刷新其当前位置，否则沿用发射时冻结的 `source.position`。
  # - 工坊轨道炮等世界源（`kind: :world, cid: 0, identity: nil`）按发射位置与目标 `Harm` 战斗域判定命中，不虚构玩家身份。
  defp sample(s, clock) do
    source = s.projectile_source
    targets = all_contexts()
    now = MmoContracts.ServerTime.server_us(clock)
    age = max(s.age_s, (now - s.t0_us) / 1.0e6)
    world_source? = Map.get(source, :kind) == :world

    live_actor =
      if world_source? do
        nil
      else
        Enum.find(
          targets,
          &(&1.id == source.cid and &1.identity == source.identity and
              &1.life_generation == source.life_generation and &1.status != :dead)
        )
      end

    actor_pos = if live_actor, do: live_actor.position, else: source.position
    actor = if live_actor, do: Map.put(source, :position, live_actor.position), else: source

    eligible_targets =
      for target <- targets,
          world_source? or target.id != source.cid,
          target.status != :dead,
          Harm.permitted?(target.scope, actor_pos, target.position) do
        target
      end

    hits =
      if age > s.age_s do
        for {t0, t1, a, b} <- Semblance.flight_segments(s, age),
            target <- eligible_targets,
            {:ok, t} <- [Semblance.segment_capsule(a, b, s.radius_m, target.position, target.profile)],
            do: {(t0 + (t1 - t0) * t - s.age_s) / (age - s.age_s), target}
      else
        []
      end

    hit = Enum.min_by(hits, fn {t, target} -> {t, target.id} end, fn -> nil end)
    {:sample, age, actor, hit, now, eligible_targets}
  end

  @doc "动量切片 3（E3）：异步收集全集群当前存活角色的实时上下文（位置、速度、质量、胶囊），供 World 裁决爆发冲击波。"
  def burst_candidates do
    routes = Application.get_env(:world_server, :movement_routes, %{})

    for {_scene_id, route} <- Enum.sort(routes),
        {:ok, players} <- [safe_scene_call(fn -> Scene.burst_candidates(route.scene_ref) end)],
        player <- players,
        {:ok, context} <- [Player.hit_context(player)],
        context.status != :dead do
      context
    end
  end

  @doc "持久目标只按原角色重新找当前 owner；Player 复核会话/生命，已经接纳的重投返回原收据。"
  def deliver(hit) do
    case WorldServer.Movement.character_owner(hit.target.id) do
      nil ->
        {:retry, :target_unavailable}

      target ->
        case Player.receive_effect(target.player, hit) do
          {:error, :invalid_state} -> {:retry, :target_unavailable}
          result -> result
        end
    end
  end

  @doc "最终 World 事务之后向双方当前匹配生命/会话发送相同收据（跳过无玩家身份的世界源）。"
  def notify(hit, seq) do
    for {id, %{scene_id: scene_id} = identity, life} <- [
          {hit.actor.cid, hit.actor.identity, hit.actor.life_generation},
          {hit.target.id, hit.target.identity, hit.target.life_generation}
        ] do
      with {:ok, route} <- WorldServer.Movement.route(scene_id) do
        send(route.scene_ref, {:projectile_receipt, id, identity, life, hit, seq})
      end
    end

    :ok
  end
end
