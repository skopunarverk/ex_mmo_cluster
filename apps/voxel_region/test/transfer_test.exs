defmodule VoxelRegion.TransferTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.Transfer

  test "每个来源按自己的代价交付，末项只扣所需数量" do
    assert {:ok, [a: 5, b: 9.0]} = Transfer.plan([{:a, 5, 1.25}, {:b, 20, 1.5}], 10)
    assert {:ok, []} = Transfer.plan([], 0)
  end

  test "多条路径不能重复支取同一库存，合计不足不给部分清单" do
    offers = [{:a, 5, 1.25}, {:a, 5, 1.5}, {:b, 0, 1.5}]
    assert :insufficient = Transfer.plan(offers, 5)
    assert {:ok, [a: 5.0]} = Transfer.plan(offers, 4)
  end
end
