defmodule VoxelRegion.VerticalMotionTest do
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.VerticalMotion

  defp free(_y, _v), do: %{force_n: 0.0, potential_j: 0.0, heat_w: 0.0}

  test "重力和外部恒载按解析抛物线走，保留运动方向" do
    {y, v, heat} = VerticalMotion.step({3.0, 1.0}, 2.0, 20.0, 0.5, &free/2)
    assert_in_delta y, 2.25, 1.0e-12
    assert_in_delta v, -4.0, 1.0e-12
    assert heat == 0.0
  end

  test "非线性保守势中往复运动，机械能可重复核对" do
    field = fn y, _v -> %{force_n: -4 * y * y * y, potential_j: y ** 4, heat_w: 0.0} end

    {y, v} =
      Enum.reduce(1..1000, {1.0, 0.0}, fn _, state ->
        {y, v, heat} = VerticalMotion.step(state, 1, 0, 0.02, field)
        assert heat == 0.0
        assert_in_delta y ** 4 + v * v / 2, 1.0, 1.0e-8
        {y, v}
      end)

    assert abs(v) > 0.01
    assert y < 1
  end

  test "纯阻尼的热与动能减少一致，步长减半更接近指数衰减" do
    field = fn _y, v -> %{force_n: -2 * v, potential_j: 0.0, heat_w: 2 * v * v} end

    error = fn n ->
      {_, speed, heat} =
        Enum.reduce(1..n, {0.0, 1.0, 0.0}, fn _, {y, v, sum} ->
          {y, v, q} = VerticalMotion.step({y, v}, 2, 0, 1 / n, field)
          {y, v, sum + q}
        end)

      assert_in_delta heat + speed * speed, 1.0, 1.0e-9
      abs(speed - :math.exp(-1))
    end

    assert error.(20) < error.(10) / 3
  end

  test "质量和步长必须为正，过大的刚性步不返回虚假轨迹" do
    for {m, dt} <- [{0, 1}, {1, 0}, {-1, 1}, {1, -1}] do
      assert_raise ArgumentError, fn -> VerticalMotion.step({1, 0}, m, 0, dt, &free/2) end
    end

    spring = fn y, _ -> %{force_n: -4 * y, potential_j: 2 * y * y, heat_w: 0.0} end
    assert_raise ArithmeticError, ~r/收敛/, fn -> VerticalMotion.step({1, 0}, 1, 0, 1, spring) end
  end
end
