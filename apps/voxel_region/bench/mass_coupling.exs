# 只测试。每行一个 JSON 对象。启动成本与运动计时分列，终止拍不再提供托力。
Code.require_file("mass_coupling_trial.exs", __DIR__)
alias VoxelRegion.Magic.{Catalog, Structure}
alias VoxelRegion.MassCouplingTrial, as: Trial

catalog = Catalog.load(Catalog.published_path())

report = fn state, scenario, phase, controls ->
  motion_ticks = state.drive.last_tick - if(state.drive.status == :running, do: 0, else: 1)

  row = %{
    scenario: scenario,
    phase: phase,
    feed_w: Keyword.get(controls, :feed_w, 0),
    press_n: Keyword.get(controls, :press_n, 0),
    temperature_k: Keyword.get(controls, :temperature_k, 293.15),
    potential_j: state.potential_j,
    tick: state.drive.last_tick,
    motion_s: motion_ticks * Structure.tick_ms() / 1000,
    height_m: state.height_m,
    velocity_m_s: state.velocity_m_s,
    field_force_n: state.force_n,
    drive_mj: state.drive.e_op_mj,
    debt_micro: state.drive.debt_micro,
    rejected_mj: state.ledger.out.feed_rejected_mj,
    startup_mj: state.ledger.out.structure_mech_work_mj,
    field_j: state.field_j,
    reserve_j: state.reserve_j,
    heat_j: state.heat_j,
    released_j: state.release_j,
    residual_j: state.balance_error_j
  }

  IO.puts(Jason.encode!(row))
end

for {scenario, opts} <- [repel: [], attract: [q_j_kg: -4, fixed_y_m: 0.9], hot: []] do
  {:ok, initial} = Trial.start(catalog, opts)
  report.(initial, scenario, :start, [])

  ended =
    Enum.reduce_while(1..500, initial, fn tick, prior ->
      {phase, controls} =
        cond do
          scenario == :hot -> {:overheat, [temperature_k: 700, feed_w: 0]}
          scenario == :attract and tick <= 96 -> {:hold, [feed_w: 400]}
          tick <= 32 -> {:hold, [feed_w: 400]}
          tick <= 64 -> {:press, [feed_w: 400, press_n: 100]}
          tick <= 96 -> {:unload, [feed_w: 400]}
          true -> {:cut, [feed_w: 0]}
        end

      state = Trial.tick(prior, controls)

      case state.drive.status do
        :running ->
          report.(state, scenario, phase, controls)
          {:cont, state}

        {:terminated, reason} ->
          report.(state, scenario, reason, controls)
          {:halt, state}
      end
    end)

  if ended.drive.status == :running, do: raise("试验窗口内没有观察到终止")
  IO.puts(Jason.encode!(Map.merge(Trial.land(ended), %{scenario: scenario, phase: :impact})))
end
