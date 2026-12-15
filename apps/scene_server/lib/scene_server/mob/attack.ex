defmodule SceneServer.Mob.Attack do
  @moduledoc "动作槽由 Scene 毫秒推进。前摇本身即令牌，出手与撤销都在本步分配之前生效。"
  alias SceneServer.Mob.Geometry

  @doc "初始动作槽由同一只读值共享。"
  def new, do: %{phase: :idle, seq: 0, cooldowns: %{}}

  defp idle(slot), do: %{phase: :idle, seq: slot.seq, cooldowns: slot.cooldowns}

  @doc "只在空槽选中招式后冻结目标和水平朝向。"
  def start(%{attack: %{phase: :idle}} = m, name, spec, target, now) do
    yaw = Geometry.facing(m.pos, target.pos, m.yaw)

    slot = %{
      phase: :windup,
      seq: m.attack.seq + 1,
      cooldowns: m.attack.cooldowns,
      name: name,
      target: target.key,
      yaw: yaw,
      due_ms: now + spec.windup_ms
    }

    %{m | attack: slot, yaw: yaw}
  end

  @doc "死亡、硬直、换目标或失去作战资格时，撤销尚未释放的前摇。"
  def cancel(%{attack: %{phase: :windup}} = m, reason, events) do
    {%{m | attack: idle(m.attack), last_action: :hold_position, last_scores: %{}},
     [{:mob_attack_cancelled, m.id, m.attack.seq, reason} | events]}
  end

  def cancel(m, _, events), do: {m, events}

  @doc "硬状态优先于同一拍到期的前摇。后摇不再占证。"
  def advance(%{attack: %{phase: :windup}} = m, _, state, _, events)
      when state in [:evade, :flee],
      do: cancel(m, state, events)

  def advance(%{attack: %{phase: :windup, due_ms: due} = slot} = m, s, _, now, events)
      when now >= due do
    spec = Map.fetch!(s.attacks, slot.name)

    release =
      {:mob_attack_release, m.id, m.attack.seq, Map.put(spec, :name, slot.name), slot.target,
       m.pos, slot.yaw}

    recovery = %{
      phase: :recovery,
      seq: slot.seq,
      due_ms: now + spec.recovery_ms,
      cooldowns: Map.put(slot.cooldowns, slot.name, now + spec.cooldown_ms)
    }

    {%{m | attack: recovery}, [release | events]}
  end

  def advance(m, _, _, _, events), do: {m, events}

  @doc "后摇只依赖时间，即使失联或本步感知失败也必须结束。"
  def finish_recovery(%{attack: %{phase: :recovery, due_ms: due}} = m, now) when now >= due,
    do: %{m | attack: idle(m.attack)}

  def finish_recovery(m, _), do: m
end
