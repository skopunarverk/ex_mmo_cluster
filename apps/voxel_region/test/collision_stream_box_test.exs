defmodule VoxelRegion.CollisionStreamBoxTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.CollisionStream

  test "三轴高速前瞻只选最急一轴，普通速度保持滞回" do
    pos = {32.0, 55.0, 32.0}
    old = CollisionStream.box(pos, 1)
    assert old == CollisionStream.box(pos, {8.0, 0.0, 0.0}, 1, old, [])

    assert {{-1, 0, -1}, {2, 3, 2}} ==
             CollisionStream.box(pos, {0.0, 60.0, 0.0}, 1, old, envelope_m: 6.0)

    assert {{0, -1, -1}, {3, 2, 2}} ==
             CollisionStream.box({75.0, 20.0, 10.0}, {30.0, 0.0, 0.0}, 1, old, [])

    assert old == CollisionStream.box({0.0, 0.0, 0.0}, {60.0, 0.0, 0.0}, 1, old, envelope_m: 6.0)
  end

  test "单槽在途到旧域边界必须制动" do
    old = %{
      pos: {105.5, 0.0, 0.0},
      vel: {60.0, 0.0, 0.0},
      yaw_rad: 0.0,
      pitch_rad: 0.0,
      roll_rad: 0.0,
      yaw_rate: 0.0,
      pitch_rate: 0.0,
      roll_rate: 0.0,
      grounded: false
    }

    travel = CollisionStream.travel(CollisionStream.box({0, 0, 0}, 1))
    env = %{travel: travel, envelope_m: 6.0, sweep: fn _ -> flunk("不能扫入未安装区") end}
    stopped = VoxelRegion.Vehicle.Hull.resolve(nil, old, %{old | pos: {106.5, 0.0, 0.0}}, env)
    assert stopped.vel == {0.0, 0.0, 0.0}
    assert stopped.pos == old.pos
  end
end
