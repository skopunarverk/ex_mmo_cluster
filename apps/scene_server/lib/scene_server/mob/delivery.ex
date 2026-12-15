defmodule SceneServer.Mob.Delivery do
  @moduledoc "每次释放投递一次。等待超时不代表拒绝，已接纳的冲量可能随移交继续应用。"
  alias SceneServer.Mob.Geometry
  @timeout_ms 5_000

  @doc "同节点以单调毫秒比较截止期，跨节点以 ServerTime 统一原点。"
  def now_ms(peer) when node(peer) == node(), do: System.monotonic_time(:millisecond)
  def now_ms(_), do: div(MmoContracts.ServerTime.server_us(), 1000)

  @doc "限距后才查遮挡。查询可能等待世界，提交前以最新玩家脚点重判几何。"
  def settle(player, target_key, actor, key, spec, yaw, occluded) do
    sample = fn -> sample(player, target_key, actor.feet, spec, yaw) end

    with {:ok, _, foot} <- sample.(),
         false <- occluded.(actor.feet, foot),
         {:ok, target, _} <- sample.() do
      effect = %{
        key: key,
        actor: actor,
        target: target,
        part: :torso,
        request_id: elem(key, 4)
      }

      submit(player, payload(effect, spec, yaw), @timeout_ms)
    else
      true -> {:miss, :occluded}
      {:unavailable, reason} -> {:rejected, reason}
      other -> other
    end
  end

  # 热与机械伤害走同一个效果键，Player 的热作用入口使用向量冲量。
  defp payload(effect, %{heat_j: heat} = spec, yaw) when heat > 0 do
    mechanical = %{energy_j: spec.energy_j, contact_kind: spec.contact_kind, part: effect.part}
    hit = Map.merge(effect, %{q_j: heat, mechanical: mechanical})

    if spec.impulse_ns > 0 do
      impulse = {spec.impulse_ns * :math.cos(yaw), 0.0, spec.impulse_ns * :math.sin(yaw)}
      Map.merge(hit, %{impulse_ns: impulse, source_kind: 1})
    else
      hit
    end
  end

  defp payload(effect, spec, _) do
    Map.put(effect, :impact, Map.take(spec, [:energy_j, :impulse_ns, :contact_kind]))
  end

  @doc "通过 Player 的 receive_effect 接纳入口提交，明确区分拒绝、移交与未知结果。"
  def submit(player, effect, timeout_ms) do
    effect = Map.put(effect, :accept_deadline_ms, now_ms(player) + timeout_ms)

    case call(player, {:receive_effect, effect}, timeout_ms) do
      {:ok, {:cancelled, reason}} -> {:rejected, reason}
      {:ok, receipt} -> {:hit, receipt}
      result -> result
    end
  end

  # Player 的旧 target_call 将所有退出压成 invalid_state，这里需要保留退出语义。
  defp call(player, request, timeout_ms) do
    case GenServer.call(player, request, timeout_ms) do
      {:retry, :target_unavailable} -> :deferred_transfer
      {:error, :retry} -> :deferred_transfer
      {:error, reason} -> {:rejected, reason}
      {:ok, _} = ok -> ok
    end
  catch
    :exit, {:timeout, _} -> :timeout_unknown
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> :target_unavailable
    :exit, {{:shutdown, _}, _} -> :target_unavailable
  end

  defp sample(player, {id, _, life}, origin, spec, yaw) do
    with {:ok, t} <- call(player, {:hit_context, nil}, @timeout_ms) do
      {x, y, z} = t.position
      foot = {x, y - t.profile.half_height, z}

      cond do
        t.id != id ->
          {:rejected, :stale_owner}

        t.status != :alive or t.life_generation != life ->
          {:rejected, :stale_life}

        Geometry.distance(origin, foot) > spec.range_m ->
          {:miss, :out_of_range}

        :math.cos(Geometry.facing(origin, foot, yaw) - yaw) <
            :math.cos(spec.aim_max_deg * :math.pi() / 180) ->
          {:miss, :off_axis}

        true ->
          {:ok, t, foot}
      end
    end
  end
end
