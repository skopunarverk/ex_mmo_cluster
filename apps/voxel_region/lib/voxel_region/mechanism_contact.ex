defmodule VoxelRegion.MechanismContact do
  @moduledoc """
  活动刚体与固定实体格、地面之间的离散小步接触。采用世界系分离轴和步内二分。
  承座按完全非弹性、足够静摩擦和抗扭能力处理。点载荷无几何，支撑质量样本也无几何。
  """
  alias VoxelRegion.RigidMotion
  import VoxelRegion.MechanismVector
  @up {0, 1, 0}
  @axes [{1, 0, 0}, @up, {0, 0, 1}]

  @doc "取各实体格沿竖直方向到下方支撑的最小间距。横向错开的盒不计入。"
  def clearance(body, motion, fixed, floor \\ 0.0) do
    axes = axes(motion)
    tests = tests(axes)

    Enum.reduce(body.cells, {:infinity, :ground}, fn
      %{size_m: +0.0}, acc ->
        acc

      cell, acc ->
        p = RigidMotion.point(motion, sub(cell.position_m, body.center_m)).position_m
        ground = if floor, do: elem(p, 1) - cell.size_m * span(axes, @up) - floor, else: :infinity

        Enum.reduce(fixed, min(acc, {ground, :ground}), fn {id, box}, best ->
          d = sub(p, box.position_m)

          if elem(d, 1) >= 0 and broad?(d, cell.size_m, box.size_m, axes) do
            case interval(d, cell.size_m, box.size_m, tests) do
              {gap, _} -> min(best, {gap, id})
              nil -> best
            end
          else
            best
          end
        end)
    end)
  end

  # 两盒分别在法向投影，求活动盒沿负 Y 位移时各轴相交区间的交集。
  defp interval(d, a, b, tests) do
    Enum.reduce_while(tests, {:none, :infinity}, fn {n, x, y}, {lo, hi} = acc ->
      k = elem(n, 1)
      r = a * x + b * y
      p = dot(d, n)

      cond do
        k == 0 and abs(p) >= r ->
          {:halt, nil}

        k == 0 ->
          {:cont, acc}

        true ->
          lower = (p - r) / k
          upper = (p + r) / k
          l = if lo == :none, do: lower, else: max(lo, lower)
          h = min(hi, upper)
          if l >= h, do: {:halt, nil}, else: {:cont, {l, h}}
      end
    end)
  end

  defp axes(m), do: for(n <- @axes, do: sub(RigidMotion.point(m, n).position_m, m.position_m))
  defp span(axes, n), do: Enum.sum_by(axes, &abs(dot(&1, n))) / 2

  defp broad?({x, _, z}, a, b, axes),
    do: abs(x) < a * span(axes, {1, 0, 0}) + b / 2 and abs(z) < a * span(axes, {0, 0, 1}) + b / 2

  @doc "在刚体所在坐标系内检查旋转实体格与轴对齐盒的体积交叠。仅贴面不算穿入。"
  def overlaps_box?(body, motion, {lo, hi}) do
    center = scale(add(lo, hi), 0.5)
    {x, y, z} = sub(hi, lo)
    projections = tests(axes(motion), [{x, 0, 0}, {0, y, 0}, {0, 0, z}])

    Enum.any?(body.cells, fn cell ->
      if cell.size_m > 0 do
        p = RigidMotion.point(motion, sub(cell.position_m, body.center_m)).position_m
        normal(sub(p, center), cell.size_m, 1.0, projections) != nil
      else
        false
      end
    end)
  end

  # 候选分离轴取决于方向，投影长度另计固定盒各边尺寸。
  defp tests(axes, fixed_axes \\ @axes) do
    edges = for a <- axes, b <- @axes, do: cross(a, b)

    for v <- @axes ++ axes ++ edges, norm(v) > 1.0e-13 do
      n = if elem(v, 1) < 0, do: scale(v, -1), else: v
      {n, span(axes, n), span(fixed_axes, n)}
    end
  end

  # 任意方向的侵入检测同时覆盖侧壁和顶面，接触时取最大分离轴。
  defp hit(body, m, fixed, floor) do
    axes = axes(m)
    tests = tests(axes)

    Enum.find_value(body.cells, fn
      %{size_m: +0.0} ->
        nil

      cell ->
        p = RigidMotion.point(m, sub(cell.position_m, body.center_m)).position_m
        size = cell.size_m

        if floor && elem(p, 1) < floor + size * span(axes, @up) do
          {:ground, @up}
        else
          Enum.find_value(fixed, fn {id, box} ->
            d = sub(p, box.position_m)

            if dot(d, d) < 0.75 * (size + box.size_m) * (size + box.size_m) do
              case normal(d, size, box.size_m, tests) do
                nil -> nil
                {_, n} -> {id, n}
              end
            end
          end)
        end
    end)
  end

  defp normal(d, a, b, tests) do
    Enum.reduce_while(tests, nil, fn {n, x, y}, best ->
      p = dot(d, n)
      gap = abs(p) - a * x - b * y

      if gap >= 0 do
        {:halt, nil}
      else
        length = norm(n)
        candidate = {gap / length, scale(n, if(p < 0, do: -1 / length, else: 1 / length))}
        {:cont, if(best, do: max(best, candidate), else: candidate)}
      end
    end)
  end

  @doc "推进单件并返回新姿态、承座、损耗与作用在固定件上的接触冲量。"
  def advance(body, m, seat, load, dt, fixed, floor \\ 0.0) do
    if seat && (dot(load.force_n, seat.normal) < 0 or load.force_n == zero()) do
      {m, seat, 0.0, {seat.id, scale(load.force_n, dt), scale(load.torque_nm, dt)}}
    else
      next = RigidMotion.step(m, body, load, dt)

      case hit(body, next, fixed, floor) do
        nil ->
          {next, nil, 0.0, nil}

        contact ->
          {time, _, last, {id, n}} =
            Enum.reduce(1..32, {0.0, dt, m, contact}, fn _, {lo, hi, last, prior} ->
              mid = (lo + hi) / 2
              test = RigidMotion.step(m, body, load, mid)

              case hit(body, test, fixed, floor) do
                nil -> {mid, hi, test, prior}
                h -> {lo, mid, last, h}
              end
            end)

          impulse = add(scale(last.velocity_m_s, body.mass_kg), scale(load.force_n, dt - time))
          moment = add(RigidMotion.angular_momentum(last, body), scale(load.torque_nm, dt - time))
          stopped = %{last | velocity_m_s: zero(), omega_rad_s: zero()}
          {stopped, %{id: id, normal: n}, RigidMotion.energy_j(last, body), {id, impulse, moment}}
      end
    end
  end
end
