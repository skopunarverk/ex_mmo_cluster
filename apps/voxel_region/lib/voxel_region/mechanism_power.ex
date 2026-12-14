defmodule VoxelRegion.MechanismPower do
  @moduledoc """
  机构的有限供能与各驱动独立的结构账。建构报价包含装载，建场从装载内支付。
  解除留存和毫焦尾差随单元就地结清，不进入总线。每次重建重新按当前几何定价建场。
  """
  alias VoxelRegion.Magic.{CouplingProgram, FieldEnergy, MassCoupling, Structure}
  alias VoxelRegion.RigidMotion
  import VoxelRegion.MechanismVector
  @ms Structure.tick_ms()

  @doc "发布、放置时把已解码的术式绑定到同摘要的 World 生产目录。"
  def bind_sources(specs, magic) do
    bound =
      Enum.map(specs, fn
        %{source: source} = spec ->
          case magic do
            nil ->
              throw(:magic_unavailable)

            %{digest: digest} when digest == source.digest ->
              %{spec | source: Map.put(source, :catalog, magic)}

            _ ->
              throw(:stale_magic_catalog)
          end

        spec ->
          spec
      end)

    {:ok, bound}
  catch
    reason -> {:error, reason}
  end

  @doc "按请求顺序编译实体挂点。每格允许一个机械驱动和一个独立发光驱动。"
  def prepare(parts, specs, catalog, bank) do
    cond do
      not is_integer(bank) or bank < 0 or bank > catalog.caster.capacity_j * 1000 ->
        {:error, :invalid_bank}

      length(specs) > catalog.quotas.structures_per_caster ->
        {:error, :structure_quota}

      Enum.uniq_by(specs, & &1.id) != specs or
          Enum.uniq_by(specs, &{&1.cell, elem(&1.program, 0)}) != specs ->
        {:error, :duplicate_mount}

      true ->
        base = %{
          initial_mj: bank,
          bank_mj: bank,
          construction_mj: 0,
          loaded_mj: 0,
          startup_mj: 0,
          feed_mj: 0,
          light_mj: 0,
          loss_mj: 0,
          released_j: 0.0
        }

        specs
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {spec, i}, {:ok, acc} ->
          with %{body: body} <- parts[spec.part],
               %{size_m: s, position_m: p} when s > 0 <-
                 Enum.find(body.cells, &(&1.key == spec.cell)),
               {:ok, spell} <- program(catalog, spec, {1, i}) do
            mount = %{
              id: spec.id,
              cell: spec.cell,
              part: spec.part,
              offset: sub(p, body.center_m),
              catalog: if(spec[:source], do: spec.source.catalog, else: catalog),
              spell: spell,
              drive: nil,
              reserve_j: 0.0,
              rounding_j: 0.0,
              field_j: 0.0,
              light_w: 0.0,
              ledger: nil,
              start_ledger: nil
            }

            {:cont, {:ok, [mount | acc]}}
          else
            {:error, _} = error -> {:halt, error}
            _ -> {:halt, {:error, :empty_mount}}
          end
        end)
        |> case do
          {:ok, ms} -> {:ok, Enum.reverse(ms), base}
          error -> error
        end
    end
  end

  defp program(_, %{source: %{catalog: _, group: group, quote: quote}}, id) do
    {:ok, %{unit: nil, drive: Structure.new(id, group, quote, 0), quote: quote}}
  end

  defp program(_, %{source: _}, _), do: {:error, :unbound_magic_catalog}

  defp program(c, %{program: {:coupling, opts}}, id) do
    CouplingProgram.mechanical(c, opts, id)
  end

  defp program(c, %{program: {:glow, w, j}}, id), do: CouplingProgram.glow(c, w, j, id)

  @doc "机械场的世界采样。包括同体势能，内力由 MassCoupling 抵消。"
  def sample(m, motion, elements) do
    m.spell.unit
    |> Map.merge(RigidMotion.point(motion, m.offset))
    |> Map.put(:body, m.part)
    |> MassCoupling.sample(elements, zero())
  end

  @doc "从有限余额全额重建指定的已停机单元。失败时不返回部分重建结果。"
  def start(s, ids, elements, budget) do
    mass = Enum.sum_by(elements, & &1.mass_kg)

    Enum.reduce_while(s.mounts, {:ok, [], s.power, budget}, fn m, {:ok, ms, p, left} ->
      if m.drive == nil and m.id in ids do
        cost = m.spell.quote.total_mj

        cond do
          cost > p.bank_mj ->
            {:halt, {:error, :insufficient_energy}}

          cost > left ->
            {:halt, {:error, :throughput}}

          true ->
            case install(m, s, elements, mass) do
              {:ok, next, mj} ->
                bill = %{
                  p
                  | construction_mj: p.construction_mj + cost,
                    bank_mj: p.bank_mj - cost,
                    loaded_mj: p.loaded_mj + m.spell.drive.e_op_mj,
                    startup_mj: p.startup_mj + mj
                }

                {:cont, {:ok, [next | ms], bill, left - cost}}

              error ->
                {:halt, error}
            end
        end
      else
        {:cont, {:ok, [m | ms], p, left}}
      end
    end)
    |> case do
      {:ok, ms, p, left} -> {:ok, %{s | mounts: Enum.reverse(ms), power: p}, left}
      error -> error
    end
  end

  defp install(%{spell: %{unit: nil}} = m, _, _, _), do: {:ok, %{m | drive: m.spell.drive}, 0}

  defp install(m, s, elements, mass) do
    potential = sample(m, s.motions[m.part], elements).potential_j

    with {:ok, start} <-
           FieldEnergy.start(m.spell.drive, s.catalog, m.spell.unit.q_j_kg, mass, potential) do
      {:ok,
       %{
         m
         | drive: start.drive,
           reserve_j: start.reserve_j,
           rounding_j: start.rounding_j,
           start_ledger: start.ledger,
           field_j: start.field_j
       }, start.ledger.out.structure_mech_work_mj}
    end
  end

  @doc "质量改变时只结算在用场的差额。正差由储能预付，负差就地释放；任一驱动失败整笔回滚。"
  def resize(s, elements) do
    mass = Enum.sum_by(elements, & &1.mass_kg)

    {mounts, power} =
      Enum.map_reduce(s.mounts, s.power, fn m, p ->
        if m.drive && m.spell.unit do
          q = m.spell.unit.q_j_kg
          if abs(q) * mass * 1000 > m.drive.e_cap_mj, do: throw(:field_capacity)
          reserve = max(0.0, -q * mass)
          net = sample(m, s.motions[m.part], elements).potential_j + reserve
          diff = net - m.field_j
          cost = max(0, ceil(diff * 1000))

          if cost > min(m.drive.e_op_mj - m.drive.e_min_mj, m.drive.phi_cap_w * @ms),
            do: throw(:insufficient_energy)

          {drive, _} = Structure.apply_mech_work(m.drive, cost, s.catalog)

          next = %{
            m
            | drive: drive,
              reserve_j: reserve,
              rounding_j: if(diff > 0, do: cost / 1000 - diff, else: 0.0)
          }

          {next,
           %{p | startup_mj: p.startup_mj + cost, released_j: p.released_j + max(0.0, -diff)}}
        else
          {m, p}
        end
      end)

    {:ok, %{s | mounts: mounts, power: power}}
  catch
    reason -> {:error, reason}
  end

  @doc "按缺额补回初始装载，断路只禁输入，主动隔离立即撤场。"
  def step(s, budget, broken, isolate) do
    {mounts, {power, _}} =
      Enum.map_reduce(s.mounts, {s.power, budget}, fn
        %{drive: nil} = m, acc ->
          {%{m | light_w: 0.0, ledger: nil}, acc}

        m, {p, left} ->
          need = max(0, m.spell.drive.e_op_mj - m.drive.e_op_mj)

          watts =
            Enum.min([
              div(min(left, p.bank_mj), @ms),
              trunc(m.drive.phi_cap_w),
              Integer.ceil_div(need, @ms)
            ])

          {drive, out} =
            if m.id in isolate do
              Structure.dissipate(m.drive, m.catalog)
            else
              FieldEnergy.step(m.drive, m.catalog, if(m.id in broken, do: 0, else: watts), 293.15)
            end

          drive = respond(drive, out.triggered, m.catalog)
          l = out.ledger
          feed = l.in.feed_mj
          light = l.out.light_mj
          loss = Enum.sum(Map.values(l.out)) - light
          active = drive.status == :running
          released = if active, do: 0.0, else: m.field_j
          next = %{m | drive: if(active, do: drive), ledger: l, light_w: light / @ms}

          next =
            if active, do: next, else: %{next | field_j: 0.0, reserve_j: 0.0, rounding_j: 0.0}

          bill = %{
            p
            | bank_mj: p.bank_mj - feed,
              feed_mj: p.feed_mj + feed,
              loss_mj: p.loss_mj + loss,
              light_mj: p.light_mj + light,
              released_j: p.released_j + released
          }

          {next, {bill, left - feed}}
      end)

    %{s | mounts: mounts, power: power}
  end

  # 目前唯一开放的响应把调整耗散从 E_op 转入待泄漏，驱动内的总储能不变。
  # 本拍光功已结算，调节后的功率从下一热拍开始支付。
  defp respond(drive, [], _), do: drive

  defp respond(drive, [%{responses: [%{id: "resp.adjust"} = glyph]}], catalog) do
    {adjusted, _} = Structure.respond(drive, glyph, catalog)
    adjusted
  end

  @doc "分别核对总线及驱动整毫焦收支，防止不同账本误差相抵。"
  def summary(s) do
    p = s.power

    stored =
      Enum.sum_by(s.mounts, fn m ->
        if m.drive, do: m.drive.e_op_mj + m.drive.pending_leak_mj, else: 0
      end)

    bank = p.initial_mj - p.bank_mj - p.construction_mj - p.feed_mj
    units = p.loaded_mj + p.feed_mj - p.startup_mj - stored - p.loss_mj - p.light_mj
    Map.merge(p, %{stored_mj: stored, bank_residual_mj: bank, drive_residual_mj: units})
  end
end
