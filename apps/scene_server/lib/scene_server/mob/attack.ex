defmodule SceneServer.Mob.Attack do
  @moduledoc "动作槽由 Scene 毫秒推进。前摇本身即令牌，出手与撤销都在本步分配之前生效。"
  alias SceneServer.Mob.Geometry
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
  # 畅通则抵达目标身前并以近身接触半径投递，彻底消除原地 10m 隔空冲锋。
  defp advance_gap_closer(m, slot, now, events, ctx) do
    spec = slot.spec
    grid = lunge_grid(m.pos, slot.yaw, slot.charge_dist_m, ctx)
    step_height = floor(Map.get(ctx, :step_height_m, 1.0))

    case resolve_lunge(m.pos, slot.yaw, slot.charge_dist_m, grid, step_height) do
      {:wall, stop_pos, hit_cell} ->
        heavy_charge? = spec.anim_key == "charge" or Map.get(spec, :wall_impact, false)
        rec_ms = if heavy_charge?, do: max(spec.recovery_ms, @wall_stagger_ms), else: spec.recovery_ms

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

        {%{m | pos: land_pos, attack: recovery}, [release, cue(m, 2, spec.recovery_ms) | events]}
    end
  end

  defp lunge_grid({x, y, z}, yaw, dist, %{grid_fn: grid_fn}) when is_function(grid_fn, 2) do
    end_cell = {floor(x + dist * :math.cos(yaw)), floor(y), floor(z + dist * :math.sin(yaw))}
    start_cell = {floor(x), floor(y), floor(z)}

    case grid_fn.(start_cell, end_cell) do
      %{} = grid -> grid
      _ -> %{}
    end
  end

  defp lunge_grid(_, _, _, %{grid_fn: grid_fn}) when is_function(grid_fn, 1), do: grid_fn

  defp lunge_grid(_, _, _, _), do: %{}

  @doc "沿冻结方向逐 0.5m 检查身体高度实心格：允许跨越 1m 可行台阶与自然下阶，撞上真实高墙则返回 `{:wall, stop_pos, hit_cell}`。"
  def resolve_lunge(origin, yaw, max_dist, grid, step_height \\ 1)

  def resolve_lunge({x, _y, z} = origin, yaw, max_dist, grid, step_height) when max_dist > 0.0 do
    dx = :math.cos(yaw)
    dz = :math.sin(yaw)
    steps = max(1, ceil(max_dist / @lunge_step_m))

    Enum.reduce_while(1..steps, {:clear, origin}, fn step, {:clear, {_, cur_y, _} = prev} ->
      d = min(max_dist, step * @lunge_step_m)
      nx = x + dx * d
      nz = z + dz * d
      cx = floor(nx)
      cz = floor(nz)
      base_y = floor(cur_y)
      cell_low = {cx, base_y, cz}
      cell_high = {cx, base_y + 1, cz}
      cell_above = {cx, base_y + 2, cz}

      cond do
        cell_solid?(grid, cell_high) ->
          {:halt, {:wall, prev, if(cell_solid?(grid, cell_low), do: cell_low, else: cell_high)}}

        cell_solid?(grid, cell_low) ->
          # 1m 可行台阶（上两格明确为空气且物种允许跨阶）平滑抬脚上阶，避免把坡地台阶误判为撞墙。
          if step_height >= 1 and cell_open?(grid, cell_high) and cell_open?(grid, cell_above) do
            {:cont, {:clear, {nx, (base_y + 1) * 1.0, nz}}}
          else
            {:halt, {:wall, prev, cell_low}}
          end

        true ->
          next_y =
            if cell_open?(grid, {cx, base_y - 1, cz}) and cell_solid?(grid, {cx, base_y - 2, cz}) do
              (base_y - 1) * 1.0
            else
              cur_y
            end

          {:cont, {:clear, {nx, next_y, nz}}}
      end
    end)
  end

  def resolve_lunge(origin, _, _, _, _), do: {:clear, origin}

  defp cell_solid?(grid_fn, cell) when is_function(grid_fn, 1), do: grid_fn.(cell) == :solid
  defp cell_solid?(grid, cell) when is_map(grid), do: Map.get(grid, cell) == :solid
  defp cell_solid?(_, _), do: false

  defp cell_open?(grid_fn, cell) when is_function(grid_fn, 1), do: grid_fn.(cell) == :open
  defp cell_open?(grid, cell) when is_map(grid), do: Map.get(grid, cell) == :open
  defp cell_open?(_, _), do: false

  @doc "后摇只依赖时间，即使失联或本步感知失败也必须结束。"
  def finish_recovery(%{attack: %{phase: :recovery, due_ms: due}} = m, now) when now >= due,
    do: %{m | attack: idle(m.attack)}

  def finish_recovery(m, _), do: m
end
