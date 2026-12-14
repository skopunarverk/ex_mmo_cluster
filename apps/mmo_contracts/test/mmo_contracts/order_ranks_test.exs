defmodule MmoContracts.OrderRanksTest do
  @moduledoc """
  只测试：公共/行业行会（冒险者公会等）职阶晋升与声望吊销纯契约（`MmoContracts.OrderRanks`）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.OrderRanks

  test "规范 6 个职阶按门槛严格递增，覆盖见习到秘银" do
    ranks = OrderRanks.ranks()
    assert length(ranks) == 6
    assert Enum.map(ranks, & &1.rank) == [1, 2, 3, 4, 5, 6]
    assert Enum.map(ranks, & &1.key) == [:novice, :iron, :bronze, :silver, :gold, :mythril]

    thresholds = Enum.map(ranks, & &1.min_reputation)
    assert thresholds == Enum.sort(thresholds)
    assert thresholds == Enum.uniq(thresholds)
    assert hd(thresholds) == 0
  end

  test "晋升资格与下一职阶判定严格遵守声望门槛，且受敌对吊销阈值约束" do
    assert {:ok, next} = OrderRanks.next_rank(1)
    assert next.rank == 2
    assert next.key == :iron

    refute OrderRanks.can_promote?(1, next.min_reputation - 1)
    assert OrderRanks.can_promote?(1, next.min_reputation)

    # 最高阶（6 秘银）不可继续晋升
    assert :max_rank == OrderRanks.next_rank(6)
    refute OrderRanks.can_promote?(6, 999_999)

    # 复用 MmoContracts.Reputation.standing_tier/1 的敌对阈值（<= -2000）
    assert OrderRanks.suspended_by_reputation?(-2_000)
    assert OrderRanks.suspended_by_reputation?(-2_500)
    refute OrderRanks.suspended_by_reputation?(-1_999)
    refute OrderRanks.suspended_by_reputation?(0)
  end
end
