Code.require_file("support/magic_step_trace.exs", __DIR__)

defmodule VoxelRegion.MagicStepTraceTest do
  @moduledoc "只测试窗口单步的离散百分位、门禁及采样完整性，不启动 World 或数据库。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.TestSupport.MagicStepTrace

  test "1000 步中仅 1 步超过 100 µs 时 p99.9 恰好达标，2 步超标即失败，缺样不能通过" do
    first = tick(1, 998, List.duplicate(10, 998))
    last = tick(2, 2, [100, 200])
    one = MagicStepTrace.distribution!([first, last], 1000)

    assert one == %{p50: 10, p95: 10, p99: 10, p999: 100, max: 200, count: 1000, over_100us: 1}
    assert {:structure_step_p999, true, _} = MagicStepTrace.verdict(one, 100)

    two = MagicStepTrace.distribution!([first, tick(2, 2, [200, 200])], 1000)
    assert two.p999 == 200 and two.over_100us == 2
    assert {:structure_step_p999, false, _} = MagicStepTrace.verdict(two, 100)

    assert_raise ArgumentError, ~r/tick=2 expected=2 actual=1/, fn ->
      MagicStepTrace.distribution!([first, tick(2, 2, [100])], 1000)
    end
  end

  defp tick(tick, count, samples),
    do: %{structure: %{"tick" => tick, "structures" => count}, step_us: samples}
end
