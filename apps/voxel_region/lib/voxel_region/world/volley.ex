defmodule VoxelRegion.World.Volley do
  @moduledoc """
  有限连施的时空计划（发射阵列三元正交：`anchor.volley` 天顶水平面 / `anchor.halo` 背后竖直平铺束 / `anchor.sphere` 目标球壳内向点）。
  施法者取得一次目标或朝向后逐次构造同一主体，结构不持有再次生成的能力。
  只在本次 World、当前角色的施法会话中存活。不提前扣后续费用，也不为离线时段补发。
  """
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.Magic.{Cost, Semblance, Structure}
  alias VoxelRegion.World.{Casting, Clock}

  @volley_anchors ["anchor.volley", "anchor.halo", "anchor.sphere"]

  @doc "判定形成锚是否属于有界连施阵列家族。"
  def volley_anchor?(id), do: id in @volley_anchors

  @doc "连施方向：天顶圆盘竖直向下；目标球壳按当前子阵指向球心；背后竖直平铺与其余锚点沿原始准星方向。"
  def direction(%{form_anchor: %{id: "anchor.volley"}}, _effect, _direction), do: {0.0, -1.0, 0.0}

  def direction(%{form_anchor: %{id: "anchor.sphere"}}, %{direction: dir}, _direction)
      when is_tuple(dir),
      do: dir

  def direction(_, _effect, direction), do: direction

  @doc "锁定天顶圆盘（`anchor.volley`）：目标宏格顶面中心上方水平圆盘；整个圆盘及目标均须落在施法域内。"
  def lock(target, distance, eye, params) do
    {x, y, z} = cell = Damage.macro(target)
    center = {x + 0.5, y + 1 + params["height_mm"] / 1000, z + 0.5}
    radius = params["radius_mm"] / 1000

    %{
      kind: :structure,
      pattern: :sky_disc,
      ground: target,
      center: center,
      target_cell: cell,
      radius: radius,
      interval_ms: params["interval_cs"] * 10,
      count: params["count"]
    }
    |> measure(distance, eye)
    |> at(0)
  end

  @doc "锁定背后竖直平铺阵（`anchor.halo`）：施法者背后 1.05 m 竖直共面双圈拱弧，法线一致对准起手锁定方向。"
  def lock_halo({ex, ey, ez} = eye, {dx, dy, dz}, params) do
    fwd = unit_vec({dx, dy, dz}, {1.0, 0.0, 0.0})
    horiz = unit_vec({elem(fwd, 0), 0.0, elem(fwd, 2)}, {1.0, 0.0, 0.0})
    {hx, _, hz} = horiz

    # Y-up canonical：胸背高度略低于眼点，阵面中心后移 1.05 m 并略微抬升避开地面。
    center = {ex - hx * 1.05, ey - 0.12, ez - hz * 1.05}
    radius = params["radius_mm"] / 1000

    %{
      kind: :structure,
      pattern: :halo,
      center: center,
      aim: fwd,
      normal: horiz,
      radius: radius,
      interval_ms: params["interval_cs"] * 10,
      count: params["count"]
    }
    |> measure(0.0, eye)
    |> at(0)
  end

  @doc "锁定目标球壳内向阵（`anchor.sphere`）：以目标格顶面上方 `height_mm` 为球心的上半球壳，全部法线指向球心。"
  def lock_sphere(target, distance, eye, params) do
    {x, y, z} = cell = Damage.macro(target)
    center = {x + 0.5, y + 1.0 + params["height_mm"] / 1000, z + 0.5}
    radius = params["radius_mm"] / 1000

    %{
      kind: :structure,
      pattern: :sphere,
      ground: target,
      center: center,
      target_cell: cell,
      radius: radius,
      interval_ms: params["interval_cs"] * 10,
      count: params["count"]
    }
    |> measure(distance, eye)
    |> at(0)
  end

  @doc "锁定宏格中心到眼点的距离。阵面展示用的顶面中心不参与 T6。"
  def target_distance({x, y, z}, eye), do: distance({x + 0.5, y + 0.5, z + 0.5}, eye)

  @doc "按确认眼点复核整个锁定阵列及目标是否仍在本地施法域内。"
  def in_domain?(effect, eye, limit) do
    target = if effect.pattern == :halo, do: 0.0, else: target_distance(effect.target_cell, eye)
    formation_distance(effect, target, eye) <= limit
  end

  @doc "从当前眼点复核锁定目标与阵列最远点的距离（T6 本地施法域裁决唯一来源）。"
  def measure(effect, target, eye),
    do: Map.put(effect, :formation_distance_m, formation_distance(effect, target, eye))

  defp formation_distance(%{pattern: :halo, center: center, radius: radius}, _, eye),
    do: distance(center, eye) + radius

  defp formation_distance(%{pattern: :sphere, center: center, radius: radius}, target, eye),
    do: max(target, distance(center, eye) + radius)

  defp formation_distance(
         %{pattern: :sky_disc, center: {cx, cy, cz}, radius: radius},
         target,
         {ex, ey, ez}
       ) do
    far = :math.sqrt((ex - cx) ** 2 + (ez - cz) ** 2) + radius
    max(target, :math.sqrt(far ** 2 + (ey - cy) ** 2))
  end

  defp distance({x, y, z}, {ex, ey, ez}),
    do: :math.sqrt((x - ex) ** 2 + (y - ey) ** 2 + (z - ez) ** 2)

  @doc "计算第 `i` 发（0 起）的确定性生成点、投射方向与占用单元。与客户端渲染采用同一闭式公式。"
  def at(
        %{pattern: :halo, center: {cx, cy, cz}, normal: {hx, _, hz}, radius: radius, count: n} =
          effect,
        i
      ) do
    # 竖直平面右轴 = cross(up, horiz)（Y-up 下 up={0,1,0} → {hz, 0, -hx}），竖直轴严格为 {0,1,0}。
    {rx, rz} = {hz, -hx}
    inner = min(n, 6)

    {ry_r, rz_r, deg} =
      if i < inner do
        d = if inner <= 1, do: 0.0, else: -112.0 + 224.0 * i / (inner - 1)
        {radius * 0.58, radius * 0.54, d}
      else
        outer = n - inner
        k = i - inner
        d = if outer <= 1, do: 0.0, else: -102.0 + 204.0 * k / (outer - 1)
        {radius * 1.00, radius * 0.86, d}
      end

    rad = deg * :math.pi() / 180.0
    side = :math.sin(rad) * ry_r
    lift = :math.cos(rad) * rz_r
    origin = {cx + rx * side, cy + lift, cz + rz * side}
    formation = Semblance.macro(origin)

    Map.merge(effect, %{
      index: i,
      target: origin,
      direction: effect.aim,
      formation: formation,
      cells: [formation]
    })
  end

  def at(%{pattern: :sphere, center: {cx, cy, cz}, radius: radius, count: n} = effect, i) do
    # 上半球 Fibonacci 黄金螺旋测地分布，仰角严格 ∈ [18°, 84°]（sin ∈ [0.309, 0.994]），保证全部子阵高于地面。
    t = (i + 0.5) / max(n, 1)
    sin_el = 0.309 + (0.994 - 0.309) * (1.0 - t)
    cos_el = :math.sqrt(max(0.0, 1.0 - sin_el * sin_el))
    az = :math.pi() * (3 - :math.sqrt(5)) * i
    {ox, oy, oz} = {cos_el * :math.cos(az), sin_el, cos_el * :math.sin(az)}
    origin = {cx + ox * radius, cy + oy * radius, cz + oz * radius}
    formation = Semblance.macro(origin)

    Map.merge(effect, %{
      index: i,
      target: origin,
      direction: {-ox, -oy, -oz},
      formation: formation,
      cells: [effect.target_cell, formation]
    })
  end

  # SkyDisc（默认）：首发在中心，后续按 Vogel 等面积半径和黄金角分布。无需维护另一份点表。
  def at(%{center: {x, y, z}} = effect, i) do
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

  @doc "连施锁定参考点：天顶/球壳取地面格顶面中心，背后竖直阵取沿锁定瞄准方向前推 6 m 的参考点。"
  def target(%{target_cell: {x, y, z}}), do: {x + 0.5, y + 1.0, z + 0.5}

  def target(%{pattern: :halo, center: {cx, cy, cz}, aim: {ax, ay, az}}),
    do: {cx + ax * 6.0, cy + ay * 6.0, cz + az * 6.0}

  @doc "首发和后继的结构与驻留变化属于同一笔提交，普通施法不影响连施。"
  def delta(%{index: i, count: n} = effect, pending) when i + 1 < n do
    %{
      live: 1,
      t0_us: pending.record.t0_us,
      target: target(effect),
      sky: effect.center,
      radius_m: effect.radius,
      emitted: i + 1,
      count: n,
      windup_s: pending.windup_s,
      program: pending.request.program
    }
  end

  def delta(%{index: _}, _), do: %{live: 0}

  @doc "成功提交后至多登记一个后继。定时消息不携带可执行程序。"
  def advance(state, pending, %{index: i, count: n} = effect, quote, seq) do
    cid = pending.actor.cid

    Logger.info(
      "voxel_volley cid=#{cid} request_id=#{pending.request.request_id} index=#{i + 1} count=#{n} seq=#{seq} origin=#{inspect(effect.target)} spent_mj=#{quote.total_mj}"
    )

    if i == 0 and n > 1 and disconnected?(pending.actor) do
      Casting.end_volley(state, cid)
    else
      schedule_next(state, pending, effect, quote)
    end
  end

  def advance(state, _, _, _, _), do: state

  # 首发写入期间 World 不能处理下一条消息。只取该生命该动作已到达的撤销，
  # 不等待角色回调。稍后才到达的撤销仍由 World 常规入口处理。
  defp disconnected?(%{cid: cid, player: pid, action_key: key, life_generation: life}) do
    receive do
      {:volley_disconnected, ^cid, ^pid, ^key, ^life} -> true
    after
      0 -> false
    end
  end

  defp schedule_next(state, pending, %{index: i, count: n} = effect, quote) do
    cid = pending.actor.cid

    if i + 1 < n do
      domain_m =
        if i == 0 do
          [group] = pending.program.groups
          limit = Cost.domain_m(group, state.magic)
          shape = Map.take(effect, [:pattern, :center, :radius, :target_cell])

          send(
            pending.actor.player,
            {:volley_origin, pending.actor.action_key, {shape, limit},
             pending.actor.disconnect_gen}
          )

          limit
        else
          state.volleys[cid].domain_m
        end

      token = make_ref()
      timer = Clock.send_after(state, self(), {:volley_step, cid, token}, effect.interval_ms)

      step = %{
        token: token,
        phase: :scheduled,
        domain_m: domain_m,
        life: pending.actor.life_generation,
        timer: timer,
        effect: at(effect, i + 1),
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

  @doc "每个定时 token 只请求一次姿态，World 无需等待角色进程。"
  def prepare(state, cid, token) do
    case state.volleys[cid] do
      %{token: ^token, phase: :scheduled, pending: %{actor: actor}} = step ->
        send(actor.player, {:volley_pose, self(), cid, token, actor.identity, actor.action_key})

        timer =
          Clock.send_after(state, self(), {:volley_pose_timeout, cid, token}, Structure.tick_ms())

        put_in(state.volleys[cid], %{step | phase: :waiting, timer: timer})

      _ ->
        state
    end
  end

  @doc "只有等待中的本发消费应答或超时，已撤销或已进入页闭包的 token 不再接收。"
  def accept(state, cid, token, reply) do
    case state.volleys[cid] do
      %{token: ^token, phase: :waiting} = step ->
        case validate_pose(step, reply) do
          {:ok, pose} ->
            Clock.cancel_timer(state, step.timer)
            next = put_in(state.volleys[cid], %{step | phase: :ready, timer: nil})
            {:ready, pose, next}

          {:error, reason} ->
            {:noreply, cancel(state, cid, reason)}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp validate_pose(_, {:error, _} = error), do: error

  defp validate_pose(%{pending: %{actor: actor}} = step, {:ok, pose}) do
    cond do
      pose.player != actor.player or pose.identity != actor.identity or
        pose.action_key != actor.action_key or pose.life_generation != step.life or
          pose.disconnect_gen != actor.disconnect_gen ->
        {:error, :invalid_session}

      not in_domain?(step.effect, pose.eye, step.domain_m) ->
        {:error, :moved}

      true ->
        {:ok, pose}
    end
  end

  @doc "页闭包与实际出手只接纳当前已冻结的姿态。"
  def next(state, cid, {token, pose}) do
    case state.volleys[cid] do
      %{token: ^token, phase: :ready} = step ->
        %{step | pending: Casting.refresh_pending(step.pending, pose, step.pending.request)}

      _ ->
        nil
    end
  end

  @doc "结束未发部分，不改变已经生成的结构。"
  def cancel(state, cid, reason, player \\ nil) do
    case state.volleys[cid] do
      %{pending: %{actor: actor, request: request}, timer: timer, effect: effect}
      when is_nil(player) or actor.player == player ->
        if timer, do: Clock.cancel_timer(state, timer)

        Logger.warning(
          "voxel_volley_end cid=#{cid} request_id=#{request.request_id} emitted=#{effect.index} count=#{effect.count} reason=#{inspect(reason)}"
        )

        send(actor.player, {:volley_origin, actor.action_key, nil})
        VoxelRegion.World.Casting.end_volley(state, cid)

      _ ->
        state
    end
  end

  defp unit_vec({x, y, z}, fallback) do
    len = :math.sqrt(x * x + y * y + z * z)
    if len > 1.0e-6, do: {x / len, y / len, z / len}, else: fallback
  end
end
