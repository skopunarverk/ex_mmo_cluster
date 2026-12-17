defmodule VoxelRegion.CoupledMechanism do
  @moduledoc """
  隔离计算的多刚体机构。固定件与地基速度为零，活动件各自绕质心自由运动。
  场力矩和累计反冲量以世界原点为参考，送入刚体前移到质心。Y 向上，单位为 SI。
  """
  alias VoxelRegion.{MechanismPower, MechanismContact, RigidMotion}
  alias VoxelRegion.Magic.{Semblance, Structure}
  import VoxelRegion.MechanismVector
  @zero {0.0, 0.0, 0.0}
  @none %{force_n: @zero, torque_nm: @zero}
  @ms Structure.tick_ms()

  @doc "为分区安装独立结构，支撑质量为静止点样本。首次建构单独占用一拍吞吐。"
  def start(parts, mounts, supports, catalog, bank) do
    with {:ok, ms, power} <- MechanismPower.prepare(parts, mounts, catalog, bank) do
      s = assemble(parts, supports, catalog, ms, power)
      elements = elements(s)

      with {:ok, paid, _} <-
             MechanismPower.start(
               s,
               Enum.map(ms, & &1.id),
               elements,
               trunc(catalog.caster.max_power_w * @ms)
             ) do
        ready = sample(paid, elements)
        {:ok, Map.put(ready, :baseline_j, energy_j(ready) - power_start(ready))}
      end
    end
  end

  defp assemble(parts, supports, catalog, ms, power) do
    motions = Map.new(parts, fn {id, p} -> {id, %RigidMotion{position_m: p.body.center_m}} end)
    fixed = for {id, %{role: :fixed, body: b}} <- parts, c <- b.cells, do: {id, c}
    dynamic = for {id, %{role: :dynamic}} <- parts, do: id
    ground = for p <- supports, do: Map.merge(p, %{body: :ground, velocity_m_s: @zero})

    %{
      parts: parts,
      motions: motions,
      dynamic: dynamic,
      fixed: fixed,
      floor: 0.0,
      extra_loads: %{},
      ground: ground,
      catalog: catalog,
      mounts: ms,
      power: power,
      seats: %{},
      heat_j: 0.0,
      impact_j: 0.0,
      impulse_work_j: 0.0,
      impulses: %{},
      max_abs_residual_j: 0.0,
      max_impulse_error_ns: 0.0,
      max_angular_error_nms: 0.0
    }
  end

  defp loaded_body(body, kg, delta) do
    cells = Enum.reject(body.cells, &(&1.key == :extra_load))

    point = %{
      key: :extra_load,
      position_m: body.center_m,
      size_m: 0.0,
      mass_kg: kg,
      material_id: nil
    }

    %{
      body
      | mass_kg: body.mass_kg + delta,
        cells: if(kg > 0, do: [point | cells], else: cells)
    }
  end

  @doc "由存档恢复刚体与场，不再安装、付费或重复增加外功。"
  def restore(parts, specs, supports, catalog, r) do
    {mounts, power} = MechanismPower.restore(parts, specs, catalog, r.mounts, r.power)
    s = assemble(parts, supports, catalog, mounts, power)
    true = map_size(r.motions) == map_size(parts)

    motions =
      Map.new(s.motions, fn {id, initial} ->
        m = Map.fetch!(r.motions, id)
        true = map_size(m) == 4

        Enum.each([m.position_m, m.velocity_m_s, m.omega_rad_s], fn {x, y, z} ->
          true = is_float(x) and is_float(y) and is_float(z)
        end)

        {w, x, y, z} = m.rotation

        unless Enum.all?([w, x, y, z], &is_float/1) and
                 abs(w * w + x * x + y * y + z * z - 1.0) < 1.0e-6,
               do: raise(ArgumentError, "invalid_rotation part=#{inspect(id)}")

        motion = struct!(RigidMotion, m)
        true = id in s.dynamic or motion == initial
        {id, motion}
      end)

    parts =
      Enum.reduce(r.extra_loads, parts, fn {id, kg}, acc ->
        true = id in s.dynamic and is_number(kg) and kg >= 0 and kg <= 100_000
        update_in(acc[id].body, &loaded_body(&1, kg, kg))
      end)

    a = r.audit

    true =
      Enum.all?([a.baseline_j, a.heat_j, a.impact_j, a.impulse_work_j], &is_float/1) and
        a.heat_j >= 0 and a.impact_j >= 0

    restored =
      Map.merge(
        %{s | parts: parts, motions: motions, extra_loads: r.extra_loads},
        Map.take(a, [:baseline_j, :heat_j, :impact_j, :impulse_work_j])
      )

    # 以当前动量的反量作为恢复时刻的累计反冲，后续继续按增量审计。
    restored =
      Enum.reduce(s.dynamic, restored, fn id, acc ->
        m = motions[id]
        j = scale(m.velocity_m_s, -parts[id].body.mass_kg)

        react(
          acc,
          :external,
          j,
          sub(cross(m.position_m, j), RigidMotion.angular_momentum(m, parts[id].body))
        )
      end)

    ready = evaluate(restored, motions)

    true =
      Enum.zip(ready.mounts, mounts)
      |> Enum.all?(fn {a, b} -> abs(a.field_j - b.field_j) < 1.0e-6 end)

    checked = audit(ready)

    # 中点法的累计误差随机械功变化。小扰动留 10 mJ，累积大功最多容许 1 J。
    # 只在恢复时检查浮点机械账，驱动与总线仍须逐毫焦闭合。
    work = abs(checked.impulse_work_j) + checked.heat_j + checked.impact_j
    tolerance = min(1.0, max(0.01, work * 1.0e-4))

    if checked.max_abs_residual_j > tolerance,
      do:
        raise(
          ArgumentError,
          "energy_residual_j=#{checked.max_abs_residual_j} tolerance_j=#{tolerance}"
        )

    checked
  end

  @doc "结算一热拍。feed_w 是总线功率，broken、isolate、restart 为驱动编号列表。"
  def tick(s, opts \\ []) do
    watts = Keyword.get(opts, :feed_w, 0)
    broken = Keyword.get(opts, :broken, [])
    isolate = Keyword.get(opts, :isolate, [])
    restart = Keyword.get(opts, :restart, [])
    ids = Enum.map(s.mounts, & &1.id)

    cond do
      not is_integer(watts) or watts < 0 ->
        {:error, :invalid_feed}

      not Enum.all?(broken ++ isolate ++ restart, &(&1 in ids)) ->
        {:error, :unknown_drive}

      Enum.any?(restart, &(&1 in broken or &1 in isolate)) ->
        {:error, :unavailable_drive}

      true ->
        budget = trunc(min(watts, s.catalog.caster.max_power_w) * @ms)
        elements = elements(s)

        with {:ok, rebuilt, left} <- MechanismPower.start(s, restart, elements, budget) do
          {:ok,
           rebuilt |> MechanismPower.step(left, broken, isolate) |> sample(elements) |> audit()}
        end
    end
  end

  @doc "对指定活动件施加速度增量，记录外部注入的功和反冲。"
  def kick(s, id, dv, dw) do
    if id in s.dynamic do
      m = s.motions[id]
      next = %{m | velocity_m_s: add(m.velocity_m_s, dv), omega_rad_s: add(m.omega_rad_s, dw)}
      body = s.parts[id].body
      work = RigidMotion.energy_j(next, body) - RigidMotion.energy_j(m, body)
      impulse = scale(dv, -body.mass_kg)
      spin = sub(RigidMotion.angular_momentum(m, body), RigidMotion.angular_momentum(next, body))

      pushed =
        %{
          s
          | motions: Map.put(s.motions, id, next),
            seats: Map.delete(s.seats, id),
            impulse_work_j: s.impulse_work_j + work
        }
        |> react(:external, impulse, add(spin, cross(m.position_m, impulse)))

      {:ok, pushed |> sample(elements(pushed)) |> audit()}
    else
      {:error, :not_dynamic}
    end
  end

  @doc "在质心装卸同速点载荷。外部承担重力势与动能，场势及解除留存另由驱动结算。"
  def set_load(s, id, kg) when is_number(kg) and kg >= 0 do
    if id in s.dynamic do
      old = Map.get(s.extra_loads, id, 0)
      delta = kg - old
      body = s.parts[id].body
      motion = s.motions[id]
      updated = loaded_body(body, kg, delta)
      j = scale(motion.velocity_m_s, -delta)

      work =
        delta *
          (Semblance.gravity() * elem(motion.position_m, 1) +
             dot(motion.velocity_m_s, motion.velocity_m_s) / 2)

      changed = put_in(s.parts[id].body, updated)

      changed = %{
        changed
        | extra_loads: Map.put(s.extra_loads, id, kg),
          impulse_work_j: s.impulse_work_j + work
      }

      with {:ok, next} <- MechanismPower.resize(changed, elements(changed)) do
        next = react(next, :external, j, cross(motion.position_m, j))
        {:ok, evaluate(next, next.motions) |> audit()}
      end
    else
      {:error, :not_dynamic}
    end
  end

  @doc "推进一个机械子步，所有活动件先共同预测半步，再在同一快照采样。"
  def advance(s, dt) when is_number(dt) and dt > 0 do
    next = integrate(s, dt)

    # 冲击前后的阻尼功率不连续，细分含冲击的时间片，避免把一侧的采样算满整步。
    # 无场耗散时接触模块已精确切分撞击时间。已落座的静接触不能递归放大为整棵子步树。
    if next.impact_j > s.impact_j and dt > 1.0e-6 and
         (s.heat_w > 0 or next.heat_w > 0) and
         Enum.any?(s.dynamic, &(s.seats[&1] == nil and next.seats[&1] != nil)) do
      s |> advance(dt / 2) |> advance(dt / 2)
    else
      next
    end
  end

  defp integrate(s, dt) do
    predicted =
      Enum.reduce(s.dynamic, s.motions, fn id, acc ->
        {m, _, _, _} = move(s, s, id, dt / 2)
        Map.put(acc, id, m)
      end)

    half = %{s | motions: predicted}
    mid = sample(half, elements(half))

    next =
      Enum.reduce(s.dynamic, s, fn id, acc ->
        {m, seat, lost, reaction} = move(s, mid, id, dt)

        state = %{
          acc
          | motions: Map.put(acc.motions, id, m),
            seats: Map.put(acc.seats, id, seat),
            impact_j: acc.impact_j + lost
        }

        case reaction do
          nil ->
            state

          {support, impulse, spin} ->
            react(state, support, impulse, add(spin, cross(m.position_m, impulse)))
        end
      end)

    next =
      Enum.reduce(mid.reactions, next, fn {id, load}, acc ->
        react(acc, id, scale(load.force_n, dt), scale(load.torque_nm, dt))
      end)

    %{next | heat_j: s.heat_j + mid.heat_w * dt} |> sample(elements(next)) |> audit()
  end

  defp move(s, mid, id, dt),
    do:
      MechanismContact.advance(
        s.parts[id].body,
        s.motions[id],
        s.seats[id],
        mid.loads[id],
        dt,
        s.fixed,
        s.floor
      )

  defp react(s, id, j, l) do
    reactions = Map.update(s.impulses, id, {j, l}, fn {a, b} -> {add(a, j), add(b, l)} end)
    %{s | impulses: reactions}
  end

  @doc "只读试算任意姿态的瞬时载荷，供配平与稳定性分析使用。"
  def evaluate(s, motions) do
    moved = %{s | motions: motions}
    sample(moved, elements(moved))
  end

  @doc "以等比例线性与角动量阻力推进小步，耗散转热，环境承接反冲。"
  def advance(s, dt, rate) when rate >= 0 do
    next = advance(s, dt)
    k = :math.exp(-rate * dt)

    dragged =
      Enum.reduce(next.dynamic, next, fn id, acc ->
        body = acc.parts[id].body
        m = acc.motions[id]
        j = scale(m.velocity_m_s, body.mass_kg * (1 - k))
        spin = scale(RigidMotion.angular_momentum(m, body), 1 - k)
        heat = (1 - k * k) * RigidMotion.energy_j(m, body)

        slower = %{
          m
          | velocity_m_s: scale(m.velocity_m_s, k),
            omega_rad_s: scale(m.omega_rad_s, k)
        }

        %{acc | motions: Map.put(acc.motions, id, slower), heat_j: acc.heat_j + heat}
        |> react(:ambient, j, add(spin, cross(m.position_m, j)))
      end)

    evaluate(dragged, dragged.motions) |> audit()
  end

  defp elements(s) do
    for {id, %{body: body}} <- s.parts, c <- body.cells, reduce: s.ground do
      acc ->
        point = RigidMotion.point(s.motions[id], sub(c.position_m, body.center_m))
        [Map.merge(point, %{mass_kg: c.mass_kg, body: id}) | acc]
    end
  end

  defp sample(s, elements) do
    {ms, {loads, heat, field}} =
      Enum.map_reduce(s.mounts, {%{}, 0.0, 0.0}, fn
        %{drive: nil} = m, acc ->
          {m, acc}

        %{spell: %{unit: nil}} = m, acc ->
          {m, acc}

        m, {loads, heat, field} ->
          r = MechanismPower.sample(m, s.motions[m.part], elements)
          energy = r.potential_j + m.reserve_j + m.rounding_j
          combined = Map.merge(loads, r.loads, fn _, a, b -> combine(a, b) end)
          {%{m | field_j: energy}, {combined, heat + r.heat_w, field + energy}}
      end)

    {body_loads, reactions} =
      Enum.reduce(s.dynamic, {%{}, Map.drop(loads, s.dynamic)}, fn id, {forces, sinks} ->
        f = Map.get(loads, id, @none)
        center = s.motions[id].position_m
        weight = {0.0, -s.parts[id].body.mass_kg * Semblance.gravity(), 0.0}

        applied = %{
          force_n: add(f.force_n, weight),
          torque_nm: sub(f.torque_nm, cross(center, f.force_n))
        }

        gravity = %{force_n: scale(weight, -1), torque_nm: cross(weight, center)}

        {Map.put(forces, id, applied),
         Map.update(sinks, :gravity, gravity, &combine(&1, gravity))}
      end)

    Map.merge(s, %{
      mounts: ms,
      loads: body_loads,
      reactions: reactions,
      field_j: field,
      heat_w: heat
    })
  end

  defp combine(a, b),
    do: %{force_n: add(a.force_n, b.force_n), torque_nm: add(a.torque_nm, b.torque_nm)}

  @doc "动能、重力势、场势、解除留存与尾差总和。"
  def energy_j(s) do
    s.field_j +
      Enum.sum_by(s.dynamic, fn id ->
        body = s.parts[id].body
        m = s.motions[id]
        RigidMotion.energy_j(m, body) + body.mass_kg * Semblance.gravity() * elem(m.position_m, 1)
      end)
  end

  defp power_start(s), do: s.power.startup_mj / 1000

  defp audit(s) do
    err =
      energy_j(s) + s.heat_j + s.impact_j + s.power.released_j - s.baseline_j - power_start(s) -
        s.impulse_work_j

    sinks =
      Enum.reduce(s.impulses, {@zero, @zero}, fn {_, {j, l}}, {a, b} -> {add(a, j), add(b, l)} end)

    {linear, angular} =
      Enum.reduce(s.dynamic, sinks, fn id, {a, b} ->
        body = s.parts[id].body
        m = s.motions[id]
        p = scale(m.velocity_m_s, body.mass_kg)
        spin = RigidMotion.angular_momentum(m, body)
        {add(a, p), add(b, add(cross(m.position_m, p), spin))}
      end)

    %{
      s
      | max_abs_residual_j: max(s.max_abs_residual_j, abs(err)),
        max_impulse_error_ns: max(s.max_impulse_error_ns, norm(linear)),
        max_angular_error_nms: max(s.max_angular_error_nms, norm(angular))
    }
  end
end
