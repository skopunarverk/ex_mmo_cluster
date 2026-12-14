defmodule VoxelRegion.MechanismAutoTrim do
  @moduledoc """
  设计姿态的对称等强配平。单动件、同号举力源，平衡后在质心坐标系检验局部刚度。
  直接交回驱动程序，手调与自动结果共用同一个接纳入口。
  """
  alias VoxelRegion.{CoupledMechanism, MechanismContact}
  alias VoxelRegion.Magic.{Semblance, Structure}
  import VoxelRegion.MechanismVector
  @g Semblance.gravity()
  @eps 1.0e-5

  @doc "按挂点所在格与目标质量最近距离选半径，按实际单位响应求等强解。"
  def solve(parts, intents, catalog) do
    with {:ok, id} <- single(parts),
         {:ok, specs} <- prepare(parts, id, intents),
         {:ok, unit} <- start(parts, specs, catalog) do
      weight = parts[id].body.mass_kg * @g
      response = elem(unit.loads[id].force_n, 1) + weight

      cond do
        response <= 1.0e-10 ->
          {:error, :out_of_range}

        weight / response > 32768 ->
          {:error, :overloaded}

        true ->
          q = round(weight / response * 1000) / 1000

          solved =
            Enum.map(specs, fn
              %{program: {:coupling, opts}} = m ->
                %{m | program: {:coupling, Keyword.update!(opts, :q_j_kg, &(&1 * q))}}

              m ->
                m
            end)

          analyze(parts, solved, catalog)
      end
    end
  end

  defp single(parts) do
    case for({id, %{role: :dynamic}} <- parts, do: id) do
      [id] -> {:ok, id}
      _ -> {:error, :requires_single_dynamic}
    end
  end

  defp prepare(parts, id, intents) do
    specs =
      Enum.with_index(intents, fn m, index ->
        m = Map.put_new(m, :id, Integer.to_string(index))
        part = parts[m.part]
        cell = part && Enum.find(part.body.cells, &(&1.key == m.cell))
        unless cell && cell.size_m > 0, do: throw(:empty_mount)

        program =
          case m.kind do
            :glow ->
              {:glow, Map.get(m, :glow_w, 100), Map.get(m, :energy_j, 3000)}

            k when k in [:suspend, :levitate, :damp] ->
              targets =
                for {other, p} <- parts,
                    other != m.part,
                    other == id or m.part == id,
                    c <- p.body.cells,
                    do: c

              near =
                Enum.min_by(targets, &norm(sub(cell.position_m, &1.position_m)), fn ->
                  throw(:out_of_range)
                end)

              gap = norm(sub(cell.position_m, near.position_m))

              {sign, ratio, b} =
                case k do
                  :levitate ->
                    {1, 1.1, 100}

                  :damp ->
                    {0, 3.2, 35}

                  :suspend ->
                    # 近似临界径向阻尼，按额定间隙和最近支点的质量折算。
                    rate = 2 * :math.sqrt(@g / gap) * parts[id].body.mass_kg / near.mass_kg
                    {-1, 2.6, min(100, round(rate * 100) / 100)}
                end

              r = Map.get(m, :radius_m, round(gap * ratio * 100) / 100)
              if not is_number(r) or r <= gap, do: throw(:out_of_range)

              {:coupling,
               [q_j_kg: sign, b_per_s: b, radius_m: r, energy_j: Map.get(m, :energy_j, 8000)]}

            _ ->
              throw(:invalid_intent)
          end

        Map.merge(Map.take(m, [:id, :part, :cell]), %{program: program, auto_trimmed: true})
      end)

    {:ok, specs}
  catch
    code -> {:error, code}
  end

  defp start(parts, specs, catalog) do
    case CoupledMechanism.start(
           parts,
           specs,
           [],
           catalog,
           trunc(catalog.caster.capacity_j * 1000)
         ) do
      {:error, reason} when reason in [:insufficient_energy, :field_capacity, :throughput] ->
        {:error, :insufficient_capacity}

      result ->
        result
    end
  end

  @doc "高级参数按 IR 原精度接纳，重算平衡、刚度、建场和稳态功率。"
  def analyze(parts, specs, catalog) do
    with {:ok, id} <- single(parts),
         {:ok, s} <- start(parts, specs, catalog) do
      body = parts[id].body
      load = s.loads[id]
      weight = body.mass_kg * @g
      h = hessian(s, id)
      # 单个竖直吸引点在质心上方，偏航为严格循环坐标。
      pendulum = pendulum(s, id)
      axes = if pendulum, do: [0, 1, 2, 3, 5], else: [0, 1, 2, 3, 4, 5]
      matrix = for i <- axes, do: for(j <- axes, do: at(h, i, j))

      with true <- norm(load.force_n) < weight * 0.001 and norm(load.torque_nm) < weight * 0.0001,
           {:ok, pivots} <- positive(matrix, []),
           {:ok, w} <- steady(s) do
        {clearance, _} = MechanismContact.clearance(body, s.motions[id], s.fixed)
        peak = peak(s, id, pendulum, clearance)

        {:ok,
         %{
           status: :stable,
           solved_mounts: specs,
           construction_mj: s.power.construction_mj,
           steady_power_w: w,
           equilibrium_clearance_m: clearance,
           stiffness: h,
           pivots: pivots,
           free_yaw: pendulum != nil,
           max_pull_n: peak,
           breaking_load_kg: peak / @g,
           max_extra_load_kg: max(0.0, peak / @g - body.mass_kg),
           reserve_j: Enum.sum_by(s.mounts, & &1.reserve_j)
         }}
      else
        false -> {:error, if(elem(load.force_n, 1) < 0, do: :overloaded, else: :unbalanced)}
        error -> error
      end
    end
  end

  defp steady(s) do
    watts = trunc(s.catalog.caster.max_power_w)

    # 排除首拍的建场回补，取后段平均输入；任何单元失效都不能算作稳态。
    {last, base} =
      Enum.reduce(1..24, {s, 0}, fn i, {state, base} ->
        {:ok, next} = CoupledMechanism.tick(state, feed_w: watts)
        {next, if(i == 16, do: next.power.feed_mj, else: base)}
      end)

    if Enum.all?(last.mounts, &(&1.drive != nil)),
      do: {:ok, (last.power.feed_mj - base) / (8 * Structure.tick_ms())},
      else: {:error, :insufficient_capacity}
  end

  defp pendulum(s, id) do
    case Enum.filter(s.mounts, &(&1.spell.unit != nil and &1.spell.unit.q_j_kg != 0)) do
      [%{part: ^id, offset: {x, y, z}, spell: %{unit: u}} = m]
      when u.q_j_kg < 0 and y > 0 and abs(x) + abs(z) < 1.0e-9 ->
        m

      _ ->
        nil
    end
  end

  defp peak(%{fixed: [{_, cell}]}, _, %{spell: %{unit: u}}, _) do
    8 * abs(u.q_j_kg) * cell.mass_kg / (3 * :math.sqrt(3) * u.radius_m)
  end

  defp peak(s, id, _, clearance) do
    # 沿重力方向试探至首次接触，只取当前稳定支上的首峰。
    m = s.motions[id]
    w = s.parts[id].body.mass_kg * @g

    Enum.reduce_while(0..128, 0.0, fn i, last ->
      moved = %{m | position_m: sub(m.position_m, {0, clearance * i / 128, 0})}
      force = elem(evaluate(s, id, moved).force_n, 1) + w
      if force < last, do: {:halt, last}, else: {:cont, force}
    end)
  end

  defp evaluate(s, id, m), do: CoupledMechanism.evaluate(s, Map.put(s.motions, id, m)).loads[id]
  defp at(rows, i, j), do: rows |> Enum.at(i) |> Enum.at(j)

  defp hessian(s, id) do
    columns =
      for j <- 0..5 do
        [a, b] =
          for x <- [-@eps, @eps] do
            m = s.motions[id]

            shifted =
              if j < 3 do
                %{m | position_m: add(m.position_m, put_elem(zero(), j, x))}
              else
                %{
                  m
                  | rotation: put_elem({:math.cos(x / 2), 0.0, 0.0, 0.0}, j - 2, :math.sin(x / 2))
                }
              end

            load = evaluate(s, id, shifted)
            Tuple.to_list(load.force_n) ++ Tuple.to_list(load.torque_nm)
          end

        Enum.zip_with(a, b, &((&1 - &2) / (2 * @eps)))
      end

    for i <- 0..5, do: for(j <- 0..5, do: (at(columns, i, j) + at(columns, j, i)) / 2)
  end

  defp positive([], acc), do: {:ok, Enum.reverse(acc)}

  defp positive([[p | row] | rest], acc) when p > 1.0e-7 do
    schur = for [a | r] <- rest, do: Enum.zip_with(r, row, &(&1 - a * &2 / p))
    positive(schur, [p | acc])
  end

  defp positive(_, _), do: {:error, :laterally_unstable}
end
