defmodule VoxelRegion.World.Volley do
  @moduledoc """
  有限连施的时空计划。施法者取得一次目标后逐次构造同一主体，结构不持有再次生成的能力。
  只在本次 World、当前角色的施法会话中存活。不提前扣后续费用，也不为离线时段补发。
  """
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.Magic.Semblance
  alias VoxelRegion.World.Clock

  @doc "连施使用世界竖直向下方向，其他锚点使用原始准星方向。"
  def direction(%{form_anchor: %{id: "anchor.volley"}}, _), do: {0.0, -1.0, 0.0}
  def direction(_, direction), do: direction

  @doc "锁定权威目标宏格的顶面中心；整个生成圆盘及目标均须落在施法域内。"
  def lock(target, distance, eye, params) do
    {x, y, z} = cell = Damage.macro(target)
    center = {x + 0.5, y + 1 + params["height_mm"] / 1000, z + 0.5}
    radius = params["radius_mm"] / 1000

    %{
      kind: :structure,
      ground: target,
      center: center,
      target_cell: cell,
      radius: radius,
      interval_ms: params["interval_cs"] * 10,
      count: params["count"]
    }
    |> measure(distance, eye)
    |> position(0)
  end

  @doc "从当前眼点复核锁定目标和圆盘的最远距离。"
  def measure(%{center: {cx, cy, cz}, radius: radius} = effect, distance, {ex, ey, ez}) do
    far = :math.sqrt((ex - cx) ** 2 + (ez - cz) ** 2) + radius
    Map.put(effect, :formation_distance_m, max(distance, :math.sqrt(far ** 2 + (ey - cy) ** 2)))
  end

  # 首发在中心，后续按等面积半径和黄金角分布。无需维护另一份点表。
  defp position(%{center: {x, y, z}} = effect, i) do
    angle = :math.pi() * (3 - :math.sqrt(5)) * i
    r = effect.radius * :math.sqrt(i / effect.count)
    origin = {x + r * :math.cos(angle), y, z + r * :math.sin(angle)}
    formation = Semblance.macro(origin)

    Map.merge(effect, %{
      index: i,
      target: origin,
      formation: formation,
      cells: [effect.target_cell, formation]
    })
  end

  @doc "连施锁定地面格的顶面中心。"
  def target(%{target_cell: {x, y, z}}), do: {x + 0.5, y + 1.0, z + 0.5}

  @doc "首发和后继的结构与驻留变化属于同一笔提交，普通施法不影响连施。"
  def delta(%{index: i, count: n} = effect, pending) when i + 1 < n do
    %{live: 1, t0_us: pending.record.t0_us, target: target(effect), sky: effect.center,
      radius_m: effect.radius, emitted: i + 1, count: n, windup_s: pending.windup_s, program: pending.request.program}
  end

  def delta(%{index: _}, _), do: %{live: 0}

  @doc "成功提交后至多登记一个后继。定时消息不携带可执行程序。"
  def advance(state, pending, %{index: i, count: n} = effect, quote, seq) do
    cid = pending.actor.cid

    Logger.info(
      "voxel_volley cid=#{cid} request_id=#{pending.request.request_id} index=#{i + 1} count=#{n} seq=#{seq} origin=#{inspect(effect.target)} spent_mj=#{quote.total_mj}"
    )

    if i + 1 < n do
      if i == 0, do: send(pending.actor.player, {:volley_origin, pending.actor.action_key, pending.actor[:position]})
      token = make_ref()
      timer = Clock.send_after(state, self(), {:volley_step, cid, token}, effect.interval_ms)

      step = %{
        token: token,
        timer: timer,
        effect: position(effect, i + 1),
        quote: quote,
        record: delta(effect, pending),
        pending: Map.take(pending, [:actor, :request, :program, :record, :windup_s])
      }

      put_in(state.volleys[cid], step)
    else
      send(pending.actor.player, {:volley_origin, pending.actor.action_key, nil})
      %{state | volleys: Map.delete(state.volleys, cid)}
    end
  end

  def advance(state, _, _, _, _), do: state

  @doc "只接纳尚未被消费且属于本轮的消息。"
  def next(state, cid, token) do
    case state.volleys[cid] do
      %{token: ^token} = step -> step
      _ -> nil
    end
  end

  @doc "结束未发部分，不改变已经生成的结构。"
  def cancel(state, cid, reason, player \\ nil) do
    case state.volleys[cid] do
      %{pending: %{actor: actor, request: request}, timer: timer, effect: effect}
      when is_nil(player) or actor.player == player ->
        Clock.cancel_timer(state, timer)

        Logger.warning(
          "voxel_volley_end cid=#{cid} request_id=#{request.request_id} emitted=#{effect.index} count=#{effect.count} reason=#{inspect(reason)}"
        )

        send(actor.player, {:volley_origin, actor.action_key, nil})
        VoxelRegion.World.Casting.end_volley(state, cid)

      _ ->
        state
    end
  end
end
