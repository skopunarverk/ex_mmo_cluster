defmodule VoxelRegion.CoupledAssembly do
  @moduledoc """
  把已编译实体格、表面术式与固定外部质量装配成独立计算快照。
  仅用于隔离试验。世界坐标初始与定义局部坐标重合，Y 向上。
  各挂点独立建构、储能和支付，刚体共享的只有位姿与材料质量。
  """

  alias VoxelRegion.{Assembly, RigidMotion}
  alias VoxelRegion.Magic.{CouplingProgram, FieldEnergy, MassCoupling, Semblance, Structure}

  @zero {0.0, 0.0, 0.0}

  @doc """
  一次核对全部 {实体格键, IR 字节}。成功返回付费后的剩余毫焦与初态，
  失败不产生部分安装。外部固定质量由试验环境提供，单位为米与千克。
  """
  def start(%Assembly{} = body, programs, supports, catalog, bank_mj)
      when is_integer(bank_mj) and bank_mj >= 0 do
    cells = Map.new(body.cells, &{&1.key, &1})
    elements = Enum.map(body.cells, &stationary(&1, :assembly))
    ground = Enum.map(supports, &stationary(&1, :ground))
    mass = body.mass_kg + Enum.sum_by(ground, & &1.mass_kg)
    keys = Enum.map(programs, &elem(&1, 0))

    cond do
      length(keys) > catalog.quotas.structures_per_caster ->
        {:error, :structure_quota}

      length(Enum.uniq(keys)) != length(keys) ->
        {:error, :duplicate_mount}

      true ->
        result =
          programs
          |> Enum.with_index()
          |> Enum.reduce_while({[], bank_mj}, fn {{key, bytes}, i}, {acc, balance} ->
            with %{material_id: id, position_m: p} when not is_nil(id) <- cells[key],
                 {:ok, spell} <- CouplingProgram.build(catalog, bytes, {1, i}),
                 true <- balance >= spell.quote.total_mj,
                 {:ok, mount} <- install(spell, p, body.center_m, elements, ground, mass, catalog) do
              {:cont, {[Map.put(mount, :key, key) | acc], balance - spell.quote.total_mj}}
            else
              {:error, _} = err -> {:halt, err}
              false -> {:halt, {:error, :insufficient_energy}}
              _ -> {:halt, {:error, :empty_mount}}
            end
          end)

        case result do
          {:error, _} = err ->
            err

          {mounts, rest} ->
            state = %{
              body: body,
              motion: %RigidMotion{position_m: body.center_m},
              mounts: Enum.reverse(mounts),
              supports: ground,
              catalog: catalog,
              bank_mj: rest,
              heat_j: 0.0
            }

            {:ok, Map.merge(state, loads(state, state.motion))}
        end
    end
  end

  @doc """
  结算一拍有限供能。每个挂点最多请求 feed_w 瓦。总功率受余额及施法者吞吐限制，
  按安装顺序分配；未能进入驱动的能量在供能端散失。isolate 为主动撤下的格键列表。
  只返回仍工作的驱动，失效单元原位结清场能。热拍和机械子步由调用方按序推进。
  """
  def tick(state, opts \\ []) do
    feed = Keyword.get(opts, :feed_w, 0)
    temperature = Keyword.get(opts, :temperature_k, 293.15)
    isolate = MapSet.new(Keyword.get(opts, :isolate, []))

    unless is_integer(feed) and feed >= 0 and is_number(temperature) and temperature > 0 do
      raise ArgumentError, "供能为非负整数瓦，温度必须为正"
    end

    ms = Structure.tick_ms()
    available = min(div(state.bank_mj, ms), trunc(state.catalog.caster.max_power_w))

    {live, {remaining, ledgers}} =
      Enum.map_reduce(state.mounts, {available, []}, fn m, {left, logs} ->
        {drive, out} =
          if MapSet.member?(isolate, m.key) do
            Structure.dissipate(m.drive, state.catalog)
          else
            FieldEnergy.step(m.drive, state.catalog, min(feed, left), temperature)
          end

        cost = div(out.ledger.in.feed_mj, ms)
        keep = if drive.status == :running, do: %{m | drive: drive}
        {keep, {left - cost, [out.ledger | logs]}}
      end)

    paid = (available - remaining) * ms
    next = %{state | bank_mj: state.bank_mj - paid, mounts: Enum.reject(live, &is_nil/1)}
    next = Map.merge(next, loads(next, next.motion))

    receipt = %{
      feed_mj: paid,
      rejected_mj: Enum.sum_by(ledgers, & &1.out.feed_rejected_mj),
      released_j: state.field_j - next.field_j,
      ledgers: Enum.reverse(ledgers)
    }

    {next, receipt}
  end

  @doc """
  自由运动一个小步。按步首受力预测中点，在预测位姿重采样后推进完整一步。
  终点力用于下一步。热量只积分一次，接地和步长收敛检查交给场景层。
  """
  def advance(state, dt_s) do
    half = RigidMotion.step(state.motion, state.body, state.load, dt_s / 2)
    mid = loads(state, half)
    motion = RigidMotion.step(state.motion, state.body, mid.load, dt_s)
    updated = %{state | motion: motion, heat_j: state.heat_j + mid.heat_w * dt_s}
    Map.merge(updated, loads(updated, motion))
  end

  @doc "机械侧总能量含质心重力势、全部动能、相互作用势和就地留存，单位 J。"
  def energy_j(state) do
    state.field_j + RigidMotion.energy_j(state.motion, state.body) +
      state.body.mass_kg * Semblance.gravity() * elem(state.motion.position_m, 1)
  end

  defp stationary(point, body) do
    %{body: body, mass_kg: point.mass_kg, position_m: point.position_m, velocity_m_s: @zero}
  end

  defp install(spell, p, center, elements, ground, mass, catalog) do
    unit = Map.merge(spell.unit, %{body: :assembly, position_m: p, velocity_m_s: @zero})
    # 刚体内距离不变，内部作用只占用势能，不向整船输出力矩。
    internal = MassCoupling.sample(unit, elements, center)
    external = MassCoupling.sample(unit, ground, center)
    potential = internal.potential_j + external.potential_j

    with {:ok, start} <- FieldEnergy.start(spell.drive, catalog, unit.q_j_kg, mass, potential) do
      {:ok,
       %{
         unit: unit,
         offset: sub(p, center),
         drive: start.drive,
         startup_mj: start.ledger.out.structure_mech_work_mj,
         reserve_j: start.reserve_j,
         fixed_j: internal.potential_j + start.reserve_j + start.rounding_j
       }}
    end
  end

  defp loads(state, motion) do
    weight = {0.0, -state.body.mass_kg * Semblance.gravity(), 0.0}

    base = %{
      load: %{force_n: weight, torque_nm: @zero},
      reaction_n: @zero,
      field_j: 0.0,
      heat_w: 0.0
    }

    Enum.reduce(state.mounts, base, fn mount, acc ->
      sample = external(state, motion, mount)
      %{force_n: f, torque_nm: t} = sample.loads.assembly
      reaction = get_in(sample, [:loads, :ground, :force_n]) || @zero

      %{
        load: %{force_n: add(acc.load.force_n, f), torque_nm: add(acc.load.torque_nm, t)},
        reaction_n: add(acc.reaction_n, reaction),
        field_j: acc.field_j + mount.fixed_j + sample.potential_j,
        heat_w: acc.heat_w + sample.heat_w
      }
    end)
  end

  defp external(state, motion, mount) do
    unit = Map.merge(mount.unit, RigidMotion.point(motion, mount.offset))
    MassCoupling.sample(unit, state.supports, motion.position_m)
  end

  defp sub({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  defp add({x, y, z}, {a, b, c}), do: {x + a, y + b, z + c}
end
