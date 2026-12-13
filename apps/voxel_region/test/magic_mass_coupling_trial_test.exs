Code.require_file("../bench/mass_coupling_trial.exs", __DIR__)

defmodule VoxelRegion.MagicMassCouplingTrialTest do
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Semblance, Structure}
  alias VoxelRegion.MassCouplingTrial, as: Trial

  setup_all do
    %{catalog: Catalog.load(Catalog.published_path())}
  end

  defp closed!(row) do
    ledger = row.ledger
    assert Enum.all?(Map.values(ledger.in) ++ Map.values(ledger.out), &is_integer/1)

    assert ledger.stored_before_mj + Enum.sum(Map.values(ledger.in)) ==
             ledger.stored_after_mj + Enum.sum(Map.values(ledger.out))

    assert_in_delta row.balance_error_j, 0, 1.0e-6
    row
  end

  defp run(state, ticks, overrides) do
    Enum.reduce_while(1..ticks, state, fn _, prior ->
      next = Trial.tick(prior, overrides) |> closed!()
      assert next.ledger.stored_before_mj == prior.ledger.stored_after_mj

      if next.drive.status != :running do
        assert {next.height_m, next.velocity_m_s} == {prior.height_m, prior.velocity_m_s}

        assert_in_delta next.release_j,
                        prior.potential_j + prior.reserve_j + prior.rounding_j,
                        1.0e-9
      end

      if next.drive.status == :running, do: {:cont, next}, else: {:halt, next}
    end)
  end

  test "启动须实付外部势能，超过吞吐或可用余额都不能先得到托力", %{catalog: c} do
    {:ok, state} = Trial.start(c)
    closed!(state)
    # 100 kg 载体在单元位置，400 kg 地层微元在正下方 1.3 m。
    assert_in_delta state.field_j, 933.61, 1.0e-9
    assert state.ledger.out.structure_mech_work_mj == 933_610
    assert state.ledger.stored_before_mj - state.ledger.stored_after_mj == 933_610
    assert {:error, :throughput} = Trial.start(c, q_j_kg: 130)
    assert {:error, :insufficient_energy} = Trial.start(c, q_j_kg: 250)
  end

  test "稳定、加压后下沉、卸载后复位，静止持场不会持续扣机械功", %{catalog: c} do
    {:ok, state} = Trial.start(c)
    # 独立四阶 Runge–Kutta 以 1 ms 和 0.5 ms 两种步长复算首拍。
    first = run(state, 1, feed_w: 400)
    assert_in_delta first.height_m, 0.0761649833, 1.0e-5
    assert_in_delta first.velocity_m_s, 0.1804244432, 1.0e-5
    stable = run(first, 31, feed_w: 400)
    # 静力三次方程 1,600 r (1 − r²/4) = 981 的下降支，r = 1.3 + y。
    assert_in_delta stable.height_m, 0.2572884, 1.0e-6
    assert_in_delta stable.velocity_m_s, 0, 1.0e-6
    assert_in_delta stable.force_n, 100 * Semblance.gravity(), 0.001
    assert stable.ledger.out.structure_mech_work_mj == 0
    assert stable.drive.e_op_mj < stable.ledger.stored_before_mj + stable.ledger.in.feed_mj

    loaded = run(stable, 32, feed_w: 400, press_n: 100)
    assert loaded.height_m < stable.height_m - 0.05
    assert_in_delta loaded.force_n, 100 * Semblance.gravity() + 100, 0.001
    settled = run(loaded, 32, feed_w: 400)
    assert_in_delta settled.height_m, stable.height_m, 1.0e-6
    assert loaded.heat_j > stable.heat_j
    assert settled.heat_j > loaded.heat_j
  end

  test "断供后先靠余量托重，终止一次结清场能，再自由落到支座", %{catalog: c} do
    {:ok, state} = Trial.start(c)
    cut = state |> run(30, feed_w: 400) |> run(1, feed_w: 0)
    assert cut.drive.status == :running and cut.force_n > 0
    ended = run(cut, 400, feed_w: 0)
    assert ended.drive.status == {:terminated, :exhausted}
    assert ended.drive.e_op_mj == 0
    assert ended.release_j > 0
    assert ended.force_n == 0 and ended.field_j == 0
    assert_raise FunctionClauseError, fn -> Trial.tick(ended, feed_w: 400) end
    landing = Trial.land(ended)
    assert landing.duration_s > 0
    assert landing.velocity_m_s < 0

    assert_in_delta landing.impact_j,
                    100 * (Semblance.gravity() * ended.height_m + ended.velocity_m_s ** 2 / 2),
                    1.0e-7
  end

  test "过量输入留源端，热过载累积修复欠账后才崩解", %{catalog: c} do
    {:ok, state} = Trial.start(c)
    high = run(state, 1, feed_w: 100_000)
    assert high.ledger.out.feed_rejected_mj > 0

    assert high.ledger.in.feed_mj - high.ledger.out.feed_rejected_mj ==
             trunc(state.drive.phi_cap_w * Structure.tick_ms())

    hot = run(state, 1, temperature_k: 700, feed_w: 0)
    assert hot.drive.status == :running and hot.drive.debt_micro > 0
    ended = run(hot, 300, temperature_k: 700, feed_w: 0)
    assert ended.drive.status == {:terminated, :collapsed}
    assert ended.release_j > 0 and ended.force_n == 0
  end

  test "吸引留存与负势同时结算，不能将整份留存当作可释放能量", %{catalog: c} do
    {:ok, state} = Trial.start(c, q_j_kg: -4)
    closed!(state)
    assert_in_delta state.potential_j, -933.61, 1.0e-9
    assert state.reserve_j == 2000
    assert_in_delta state.field_j, 1066.39, 1.0e-9
    assert state.force_n < 0
    ended = run(state, 400, feed_w: 0)
    assert ended.drive.status == {:terminated, :exhausted}
    assert ended.height_m == 0 and ended.reserve_j == 0
    assert_in_delta ended.release_j, 1066.39, 1.0e-9
  end

  test "全程不重计建场功，支座吸收的动能、阻尼热和终止泄放完整闭合", %{catalog: c} do
    {:ok, first} = Trial.start(c)
    start_j = first.ledger.stored_before_mj / 1000

    {last, incoming, outgoing} =
      Enum.reduce_while(1..500, {first, start_j, 0.0}, fn n, {prior, incoming, outgoing} ->
        press = if n in 33..64, do: 100, else: 0
        feed = if n <= 64, do: 400, else: 0
        row = Trial.tick(prior, feed_w: feed, press_n: press) |> closed!()
        work = -press * (row.height_m - prior.height_m)
        incoming = incoming + work + Enum.sum(Map.values(row.ledger.in)) / 1000
        outgoing = outgoing + Enum.sum(Map.values(row.ledger.out)) / 1000

        # 直接从高度、速度、带符号势和解除留存重算，不用求解器内部的残差断言。
        mechanical = 100 * (Semblance.gravity() * row.height_m + row.velocity_m_s ** 2 / 2)
        field = row.potential_j + row.reserve_j + row.rounding_j
        remaining = row.ledger.stored_after_mj / 1000 + mechanical + field
        assert_in_delta incoming - outgoing, remaining + row.heat_j + row.release_j, 1.0e-5
        action = if row.drive.status == :running, do: :cont, else: :halt
        {action, {row, incoming, outgoing}}
      end)

    assert last.drive.status == {:terminated, :exhausted}
    assert last.ledger.stored_after_mj == 0

    assert_in_delta incoming - outgoing,
                    last.release_j + last.heat_j + Trial.land(last).impact_j,
                    1.0e-5
  end

  test "初始点有足够支撑时保持静止，零耦合不会从平台或地面提取能量", %{catalog: c} do
    {:ok, no_field} = Trial.start(c, q_j_kg: 0)
    assert no_field.ledger.out.structure_mech_work_mj == 0
    rest = run(no_field, 10, feed_w: 0)
    assert rest.field_j == 0 and rest.height_m == 0 and rest.heat_j == 0
    assert rest.drive.e_op_mj < no_field.drive.e_op_mj
    assert_raise ArgumentError, fn -> Trial.tick(rest, feed_w: -1) end
    assert_raise ArgumentError, fn -> Trial.tick(rest, press_n: -10) end
  end

  test "上方质量吸引起升时，负势加深也能就地解除，不借用驱动余额", %{catalog: c} do
    {:ok, first} = Trial.start(c, q_j_kg: -4, fixed_y_m: 0.9)
    assert first.force_n > 100 * Semblance.gravity()
    moving = run(first, 40, feed_w: 400)
    assert moving.height_m > 0.1
    assert moving.potential_j < first.potential_j
    assert moving.reserve_j >= -moving.potential_j
    assert moving.reserve_j == first.reserve_j

    # 20 s 仍在向上运动。独立积分给出 980.99829 N，32 s 时才以静力容差核对。
    assert_in_delta moving.force_n, 980.99828974, 1.0e-5
    assert_in_delta moving.velocity_m_s, 4.61510065e-5, 1.0e-8
    settled = run(moving, 24, feed_w: 400)
    assert_in_delta settled.force_n, 100 * Semblance.gravity(), 0.001
    ended = run(settled, 400, feed_w: 0)
    assert ended.drive.status == {:terminated, :exhausted}
    assert ended.release_j > 0 and ended.release_j < first.field_j

    assert_in_delta first.field_j,
                    ended.release_j + ended.heat_j + Trial.land(ended).impact_j,
                    1.0e-5
  end
end
