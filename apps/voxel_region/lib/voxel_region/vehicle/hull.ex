defmodule VoxelRegion.Vehicle.Hull do
  @moduledoc "船体在已确认的三维碰撞域内按首触截断。"
  alias VoxelRegion.{CollisionStream, Vehicle.Simulator}

  @doc "船体任意旋转下的查询半径。"
  def envelope(spec) do
    Enum.max(for b <- spec.collision_spheres, do: norm(b.center) + b.radius_m)
  end

  @doc "结算前裁剪候选位姿，制动和碰撞都先于甲板积分。"
  def resolve(spec, old, next, env) do
    segment(spec, old, next, env, 1 / Simulator.fixed_hz(), true)
  end

  defp segment(spec, old, next, env, dt, slide) do
    if CollisionStream.brake?(old.pos, next.vel, env.travel, env.envelope_m, dt) do
      stop(next, old)
    else
      scale = CollisionStream.speed_limit(old.pos, next.vel, env.travel, env.envelope_m, dt)
      vel = add({0.0, 0.0, 0.0}, next.vel, scale)
      next = %{next | vel: vel, pos: add(old.pos, vel, dt)}
      cast(spec, old, next, env, dt, slide)
    end
  end

  @doc "冻结刚体位姿和全部速度。"
  def stop(next, old) do
    %{
      next
      | pos: old.pos,
        vel: {0.0, 0.0, 0.0},
        yaw_rad: old.yaw_rad,
        pitch_rad: old.pitch_rad,
        roll_rad: old.roll_rad,
        yaw_rate: 0.0,
        pitch_rate: 0.0,
        roll_rate: 0.0,
        grounded: old.grounded
    }
  end

  defp cast(spec, a, b, env, dt, slide) do
    dy = b.yaw_rad - a.yaw_rad
    yaw = :math.atan2(:math.sin(dy), :math.cos(dy))
    pitch = b.pitch_rad - a.pitch_rad
    roll = b.roll_rad - a.roll_rad
    # 球心曲线相对端点弦的最大偏差不超过 sup|p''|/8。
    error = (abs(yaw) + abs(pitch) + abs(roll)) ** 2 / 8

    spheres =
      for ball <- spec.collision_spheres do
        {center(a, ball), center(b, ball), ball.radius_m + norm(ball.center) * error}
      end

    case env.sweep.(spheres) do
      nil ->
        b

      {t, n} ->
        v = add(b.vel, n, -min(0.0, dot(b.vel, n)))

        hit = %{
          stop(b, a)
          | pos: add(a.pos, add(b.pos, a.pos, -1), t),
            vel: v,
            yaw_rad: a.yaw_rad + t * yaw,
            pitch_rad: a.pitch_rad + t * pitch,
            roll_rad: a.roll_rad + t * roll,
            grounded: b.grounded or elem(n, 1) > 0.5
        }

        # 接地时保留剩余切向行程，第二次扫掠仍可撞上侧墙。
        if slide and elem(n, 1) > 0.5 and norm(v) > 0 do
          segment(spec, hit, hit, env, (1 - t) * dt, false)
        else
          hit
        end
    end
  end

  defp center(state, ball), do: Simulator.deck_point(%{state: state}, ball.center).position_m
  defp dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c
  defp norm(v), do: :math.sqrt(dot(v, v))
  defp add({x, y, z}, {a, b, c}, t), do: {x + a * t, y + b * t, z + c * t}
end
