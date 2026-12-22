defmodule SceneServer.Mob.Attack do
  @moduledoc "动作槽由 Scene 毫秒推进。前摇本身即令牌，出手与撤销都在本步分配之前生效。"
  alias SceneServer.Mob.Geometry
  alias SceneServer.Movement.Path
  @wall_stagger_ms 1_200
  @lunge_step_m 0.5
  @lunge_stop_margin_m 0.6

  @doc "初始动作槽由同一只读值共享。"
  def new, do: %{phase: :idle, seq: 0, cooldowns: %{}}

  defp idle(slot), do: %{phase: :idle, seq: slot.seq, cooldowns: slot.cooldowns}

  @doc "只在空槽选中招式后冻结整份规格、目标、水平朝向与突进距离。"
  def start(%{attack: %{phase: :idle}} = m, name, spec, target, now, events) do
    yaw = Geometry.facing(m.pos, target.pos, m.yaw)
    dist = Geometry.distance(m.pos, target.pos)

    charge_dist_m =
      if spec.pattern == :gap_closer,
        do: max(0.0, min(spec.range_m, dist - @lunge_stop_margin_m)),
        else: 0.0

    slot = %{
      phase: :windup,
      seq: m.attack.seq + 1,
      cooldowns: m.attack.cooldowns,
      name: name,
      spec: spec,
      target: target.key,
      yaw: yaw,
      charge_dist_m: charge_dist_m,
      due_ms: now + spec.windup_ms
    }

    m = %{m | attack: slot, yaw: yaw}
    {m, [cue(m, 1, spec.windup_ms) | events]}
  end

  # 一次攻击只有一个终态，前摇用奇数，终态用相邻偶数。
  defp cue(m, phase, duration) do
    seq = m.attack.seq * 2 - if(phase == 1, do: 1, else: 0)
    {:mob_action_cue, m.id, m.body.life_generation, seq, m.attack.spec.anim_key, phase, duration}
  end

  @doc "撤销回执保持战斗契约，按提交前的动作槽投影取消提示，目录热更也能取到原动画键。"
  def cancel_cue(%{attack: %{phase: :windup, seq: seq}} = m, seq), do: cue(m, 3, 0)

  @doc "死亡、硬直、换目标或失去作战资格时，撤销尚未释放的前摇。"
  def cancel(%{attack: %{phase: :windup}} = m, reason, events) do
    {%{m | attack: idle(m.attack), last_action: :hold_position, last_scores: %{}},
     [{:mob_attack_cancelled, m.id, m.attack.seq, reason} | events]}
  end

  def cancel(m, _, events), do: {m, events}

  @doc "目录替换时只保留仍存在的冷却，删除前摇中的招式则取消本次攻击。"
  def update_skills(m, skills, events) do
    cooldowns = Map.filter(m.attack.cooldowns, fn {name, _} -> is_map_key(skills, name) end)
    m = put_in(m.attack.cooldowns, cooldowns)

    case m.attack do
      %{phase: :windup, name: name} when not is_map_key(skills, name) ->
        cancel(m, :species_updated, events)

      _ ->
        {m, events}
    end
  end

  @doc "硬状态优先于同一拍到期的前摇。后摇不再占证。gap_closer 释放时按真实网格位移并判撞墙。"
  def advance(m, state, now, events, ctx \\ %{})

  def advance(%{attack: %{phase: :windup}} = m, state, _, events, _)
      when state in [:evade, :flee],
      do: cancel(m, state, events)

  def advance(%{attack: %{phase: :windup, due_ms: due} = slot} = m, _, now, events, ctx)
      when now >= due do
    spec = slot.spec

    if spec.pattern == :gap_closer and Map.get(slot, :charge_dist_m, 0.0) > 0.0 do
      advance_gap_closer(m, slot, now, events, ctx)
    else
      release =
        {:mob_attack_release, m.id, m.attack.seq, Map.put(spec, :name, slot.name), slot.target,
         m.pos, slot.yaw}

      recovery = %{
        phase: :recovery,
        seq: slot.seq,
        due_ms: now + spec.recovery_ms,
        cooldowns: Map.put(slot.cooldowns, slot.name, now + spec.cooldown_ms)
      }

      {%{m | attack: recovery}, [release, cue(m, 2, spec.recovery_ms) | events]}
    end
  end

  def advance(m, _, _, events, _), do: {m, events}

  # Phase 3：突进/冲锋沿冻结水平朝向真实步进，遇实心墙截停（重冲触发 wild_impact 与 1.2s 破绽），
  # 畅通则抵达目标身前并以近身接触半径投递，彻底消除原地 10m 隔空冲锋。网格不可用时显式撤销，不静默降级。
  defp advance_gap_closer(m, slot, now, events, ctx) do
    case lunge_grid(m.pos, slot.yaw, slot.charge_dist_m, ctx) do
      :unavailable ->
        cancel(m, :grid_unavailable, events)

      {:ok, grid} ->
        spec = slot.spec
        step_height = floor(Map.get(ctx, :step_height_m, 1.0))
        height = max(1, ceil(Map.get(ctx, :height_m, 2.0)))

        case resolve_lunge(m.pos, slot.yaw, slot.charge_dist_m, grid, step_height, height) do
          {:wall, stop_pos, hit_cell} ->
            heavy_charge? = spec.anim_key == "charge" or Map.get(spec, :wall_impact, false)

            rec_ms =
              if heavy_charge?,
                do: max(spec.recovery_ms, @wall_stagger_ms),
                else: spec.recovery_ms

            recovery = %{
              phase: :recovery,
              seq: slot.seq,
              due_ms: now + rec_ms,
              cooldowns: Map.put(slot.cooldowns, slot.name, now + spec.cooldown_ms)
            }

            wall_events =
              if heavy_charge? do
                [
                  {:mob_wall_impact, m.id, hit_cell, Map.put(spec, :name, slot.name)},
                  {:mob_wall_stagger, m.id, hit_cell},
                  cue(m, 2, rec_ms)
                  | events
                ]
              else
                [cue(m, 2, rec_ms) | events]
              end

            {%{m | pos: stop_pos, attack: recovery}, wall_events}

          {:clear, land_pos} ->
            contact_reach = min(spec.range_m, max(Map.get(ctx, :melee_range_m, 2.2) + 0.5, 2.6))
            contact_spec = spec |> Map.put(:range_m, contact_reach) |> Map.put(:name, slot.name)

            release =
              {:mob_attack_release, m.id, slot.seq, contact_spec, slot.target, land_pos, slot.yaw}

            recovery = %{
              phase: :recovery,
              seq: slot.seq,
              due_ms: now + spec.recovery_ms,
              cooldowns: Map.put(slot.cooldowns, slot.name, now + spec.cooldown_ms)
            }

            {%{m | pos: land_pos, attack: recovery},
             [release, cue(m, 2, spec.recovery_ms) | events]}
        end
    end
  end

  defp lunge_grid({x, y, z}, yaw, dist, %{grid_fn: grid_fn}) when is_function(grid_fn, 2) do
    end_cell = {floor(x + dist * :math.cos(yaw)), floor(y), floor(z + dist * :math.sin(yaw))}
    start_cell = {floor(x), floor(y), floor(z)}

    case grid_fn.(start_cell, end_cell) do
      grid when is_map(grid) or is_function(grid, 1) -> {:ok, grid}
      _ -> :unavailable
    end
  end

  defp lunge_grid(_, _, _, %{grid_fn: grid_fn}) when is_function(grid_fn, 1), do: {:ok, grid_fn}

  defp lunge_grid(_, _, _, _), do: :unavailable

  @doc "沿冻结方向逐 0.5m 按 Path 同款步高与落地规则检查：允许迈上 `step_height` 格以内台阶与任意安全落差，禁止斜穿 L 型墙角，撞上实心墙返回 `{:wall, stop_pos, hit_cell}`，遇无地悬崖或未知格停在边缘。"
  def resolve_lunge(origin, yaw, max_dist, grid, step_height \\ 1, height \\ 2)

  def resolve_lunge({x, _y, z} = origin, yaw, max_dist, grid, step_height, height)
      when max_dist > 0.0 and is_integer(height) and height > 0 do
    dx = :math.cos(yaw)
    dz = :math.sin(yaw)
    steps = max(1, ceil(max_dist / @lunge_step_m))

    Enum.reduce_while(1..steps, {:clear, origin}, fn step, {:clear, {px, cur_y, pz} = prev} ->
      d = min(max_dist, step * @lunge_step_m)
      nx = x + dx * d
      nz = z + dz * d
      cx = floor(nx)
      cz = floor(nz)
      prev_cx = floor(px)
      prev_cz = floor(pz)
      base_y = floor(cur_y)

      cond do
        cx == prev_cx and cz == prev_cz ->
          {:cont, {:clear, {nx, cur_y, nz}}}

        cx != prev_cx and cz != prev_cz ->
          # 对角跨两格时必须至少存在一条合法 4 邻接正交桥接列，禁止斜穿 L 型实心墙角。
          case step_lunge_diagonal(
                 grid,
                 {prev_cx, base_y, prev_cz},
                 {cx, cz},
                 step_height,
                 height
               ) do
            {:ok, next_y} -> {:cont, {:clear, {nx, next_y * 1.0, nz}}}
            {:wall, hit_cell} -> {:halt, {:wall, prev, hit_cell}}
            :stop -> {:halt, {:clear, prev}}
          end

        true ->
          case step_lunge_column(grid, {prev_cx, base_y, prev_cz}, {cx, cz}, step_height, height) do
            {:ok, next_y} -> {:cont, {:clear, {nx, next_y * 1.0, nz}}}
            {:wall, hit_cell} -> {:halt, {:wall, prev, hit_cell}}
            :stop -> {:halt, {:clear, prev}}
          end
      end
    end)
  end

  def resolve_lunge(origin, _, _, _, _, _), do: {:clear, origin}

  defp step_lunge_diagonal(
         grid,
         {prev_cx, _base_y, prev_cz} = from,
         {cx, cz},
         step_height,
         height
       ) do
    bridges = [{cx, prev_cz}, {prev_cx, cz}]

    results =
      Enum.map(bridges, fn {bx, bz} ->
        with {:ok, mid_y} <- step_lunge_column(grid, from, {bx, bz}, step_height, height) do
          step_lunge_column(grid, {bx, mid_y, bz}, {cx, cz}, step_height, height)
        end
      end)

    case Enum.find(results, &match?({:ok, _}, &1)) do
      {:ok, _} = ok -> ok
      nil -> Enum.find(results, :stop, &match?({:wall, _}, &1))
    end
  end

  defp step_lunge_column(grid, {_, base_y, _} = from, {cx, cz}, step_height, height) do
    case Path.step_to(grid, from, {cx, cz}, step_height, height) do
      {^cx, next_y, ^cz} ->
        {:ok, next_y}

      nil ->
        case Enum.find(0..(height - 1), &cell_solid?(grid, {cx, base_y + &1, cz})) do
          nil -> :stop
          dy -> {:wall, {cx, base_y + dy, cz}}
        end
    end
  end

  defp cell_solid?(grid_fn, cell) when is_function(grid_fn, 1), do: grid_fn.(cell) == :solid
  defp cell_solid?(grid, cell) when is_map(grid), do: Map.get(grid, cell) == :solid
  defp cell_solid?(_, _), do: false

  @doc "后摇只依赖时间，即使失联或本步感知失败也必须结束。"
  def finish_recovery(%{attack: %{phase: :recovery, due_ms: due}} = m, now) when now >= due,
    do: %{m | attack: idle(m.attack)}

  def finish_recovery(m, _), do: m
end
