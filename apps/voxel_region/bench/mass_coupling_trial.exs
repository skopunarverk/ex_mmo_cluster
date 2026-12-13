defmodule VoxelRegion.MassCouplingTrial do
  @moduledoc """
  只测试。导轨上 100 kg 的平台从支座 y=0 启动，外部支撑由一个固定的 400 kg
  的微元代替。灯只提供真实的运转账及终止条件。场是受驱动的外部实验负载，
  没有独立补给来源。支座接住静止平台，飞行中的动力学只算到首次着陆。
  """

  alias VoxelRegion.Magic.{Cost, MassCoupling, Program, Semblance, Structure}
  alias VoxelRegion.VerticalMotion

  @mass_kg 100.0
  @fixed_mass_kg 400.0
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }
  @substeps 50

  @doc "从已建构的供能夹具启动一次，检查启动功率和余额后才建立外部场。"
  def start(catalog, opts \\ []) do
    lamp = Enum.find(catalog.presets, &(&1.id == "lamp"))
    {:ok, %{groups: [group]} = program} = Program.decode_ir(lamp.program, catalog)
    price = Cost.quote_structure(program, catalog, @site)
    source = Structure.new({1, 0}, group, price, 0)
    q = Keyword.get(opts, :q_j_kg, 4)
    fixed_y = Keyword.get(opts, :fixed_y_m, -1.3)

    fixed = %{
      body: :earth,
      mass_kg: @fixed_mass_kg,
      position_m: {0, fixed_y, 0},
      velocity_m_s: {0, 0, 0}
    }

    field = %{unit: %{body: :platform, radius_m: 2, q_j_kg: q, b_per_s: 9}, fixed: fixed}
    initial = sample(field, 0.0, 0.0)

    # 仅限固定样本试验。0 ≤ w ≤ 1，故此额度覆盖运动中的全部负势。
    reserve = max(0.0, -q * (@mass_kg + @fixed_mass_kg))
    charge_mj = ceil((initial.potential_j + reserve) * 1000)

    cond do
      charge_mj > source.e_op_mj - source.e_min_mj ->
        {:error, :insufficient_energy}

      charge_mj > source.phi_cap_w * Structure.tick_ms() ->
        {:error, :throughput}

      true ->
        {drive, out} = Structure.apply_mech_work(source, charge_mj, catalog)
        paid_j = out.ledger.out.structure_mech_work_mj / 1000

        {:ok,
         %{
           catalog: catalog,
           drive: drive,
           ledger: out.ledger,
           field: field,
           height_m: 0.0,
           velocity_m_s: 0.0,
           force_n: initial.force_n,
           potential_j: initial.potential_j,
           reserve_j: reserve,
           rounding_j: paid_j - (initial.potential_j + reserve),
           field_j: paid_j,
           release_j: 0.0,
           heat_j: 0.0,
           balance_error_j:
             (out.ledger.stored_before_mj - out.ledger.stored_after_mj) / 1000 - paid_j
         }}
    end
  end

  @doc "按真实热拍预付运转成本。外加向下的恒力以 N 计，不改变惯性。"
  def tick(%{drive: %{status: :running}} = state, opts) do
    press = Keyword.get(opts, :press_n, 0)
    feed = Keyword.get(opts, :feed_w, 0)

    unless is_integer(feed) and feed >= 0 and is_number(press) and press >= 0,
      do: raise(ArgumentError, "推送功率必须为非负整数，外加压力必须非负")

    inputs = %{
      net_heat_j: 0.0,
      feed_w: feed,
      temperature_k: Keyword.get(opts, :temperature_k, @site.ambient_k),
      cell_heat_capacity_j_per_k: 1200.0,
      embedded: false,
      neighbors: [],
      fields: [],
      release_doses: [],
      contact: false
    }

    {drive, out} = Structure.step(state.drive, inputs, state.drive.last_tick + 1, state.catalog)
    next = %{state | drive: drive, ledger: out.ledger}

    updated =
      if drive.status == :running do
        advance(next, press)
      else
        # 结构在预付阶段终止。撤场时结清势能与留存，这一拍不再提供托力。
        %{
          next
          | force_n: 0.0,
            field_j: 0.0,
            reserve_j: 0.0,
            rounding_j: 0.0,
            potential_j: 0.0,
            release_j: state.field_j
        }
      end

    # 驱动内部的 mJ 账与外部机械能在同一个物理边界核对。
    ledger = out.ledger
    source_delta = ledger.stored_after_mj - ledger.stored_before_mj
    net_input = Enum.sum(Map.values(ledger.in)) - Enum.sum(Map.values(ledger.out))
    press_work = -press * (updated.height_m - state.height_m)
    mechanical_delta = energy(updated) - energy(state)

    error =
      (source_delta - net_input) / 1000 + mechanical_delta - press_work + updated.heat_j -
        state.heat_j + updated.release_j

    %{updated | balance_error_j: error}
  end

  defp energy(state) do
    state.field_j +
      @mass_kg *
        (Semblance.gravity() * state.height_m + state.velocity_m_s * state.velocity_m_s / 2)
  end

  defp advance(state, press) do
    down = @mass_kg * Semblance.gravity() + press
    dt = Structure.tick_ms() / 1000 / @substeps
    response = &sample(state.field, &1, &2)

    {y, v, heat} =
      if state.height_m == 0 and state.velocity_m_s == 0 and state.force_n <= down do
        {0.0, 0.0, 0.0}
      else
        initial = {state.height_m, state.velocity_m_s, 0.0}

        Enum.reduce(1..@substeps, initial, fn _, {y, v, total} ->
          {y1, v1, loss} = VerticalMotion.step({y, v}, @mass_kg, down, dt, response)
          if y1 < 0, do: raise(ArgumentError, "带场撞击支座超出本试验范围")
          {y1, v1, total + loss}
        end)
      end

    last = response.(y, v)
    field_j = last.potential_j + state.reserve_j + state.rounding_j

    %{
      state
      | height_m: y,
        velocity_m_s: v,
        potential_j: last.potential_j,
        field_j: field_j,
        force_n: last.force_n,
        heat_j: state.heat_j + heat
    }
  end

  defp sample(%{unit: base, fixed: fixed}, y, v) do
    moving = %{body: base.body, mass_kg: @mass_kg, position_m: {0, y, 0}, velocity_m_s: {0, v, 0}}
    unit = Map.merge(base, Map.take(moving, [:position_m, :velocity_m_s]))
    result = MassCoupling.sample(unit, [moving, fixed], moving.position_m)

    %{
      force_n: elem(result.loads.platform.force_n, 1),
      potential_j: result.potential_j,
      heat_w: result.heat_w
    }
  end

  @doc "终止后移除外加压力，沿用弹道重力计算接触支座前的时间、速度与待吸收动能。"
  def land(%{drive: %{status: {:terminated, _}}, height_m: y, velocity_m_s: v}) do
    g = Semblance.gravity()
    duration = (v + :math.sqrt(v * v + 2 * g * y)) / g
    {_, vy, _} = Semblance.velocity({0, v, 0}, duration, false)
    %{duration_s: duration, velocity_m_s: vy, impact_j: @mass_kg * vy * vy / 2}
  end
end
