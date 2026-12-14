defmodule VoxelRegion.MagicMassCouplingTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.Magic.MassCoupling

  @moduletag :t0
  @zero {0.0, 0.0, 0.0}
  @unit %{
    body: :platform,
    position_m: {0, 1, 0},
    velocity_m_s: @zero,
    radius_m: 2,
    q_j_kg: 4,
    b_per_s: 0
  }
  @rock %{body: :earth, position_m: @zero, velocity_m_s: @zero, mass_kg: 4}

  test "同一装置只换吸斥符号，微元反力反向，解除吸引需在本地保留能量" do
    push = MassCoupling.sample(@unit, [@rock], @zero)
    pull = MassCoupling.sample(%{@unit | q_j_kg: -4}, [@rock], @zero)

    # r/L = 1/2，权重 9/16，势能的径向导数为 ∓12 N。
    assert push.potential_j == 9
    assert push.release_reserve_j == 0
    assert push.loads.platform.force_n == {0.0, 12.0, 0.0}
    assert push.loads.earth.force_n == {0.0, -12.0, 0.0}
    assert pull.loads.platform.force_n == push.loads.earth.force_n
    assert pull.loads.earth.force_n == push.loads.platform.force_n
    assert pull.potential_j == -9
    assert pull.release_reserve_j == 9
  end

  test "空采样、恰在边界和超出半径时均无作用" do
    empty = MassCoupling.sample(@unit, [], @zero)
    assert empty.loads.platform == %{force_n: @zero, torque_nm: @zero}
    assert empty.potential_j == 0
    assert empty.unit_force_n == @zero

    for y <- [-1, -5] do
      assert MassCoupling.sample(@unit, [%{@rock | position_m: {0, y, 0}}], @zero) == empty
    end
  end

  test "同体质量计入局部受力与势能，刚体不能自举" do
    cargo = %{@rock | body: :platform}
    load = MassCoupling.sample(@unit, [cargo], {2, 0, 1})
    assert load.unit_force_n == {0.0, 12.0, 0.0}
    assert load.potential_j == 9
    assert load.loads == %{platform: %{force_n: @zero, torque_nm: @zero}}
  end

  test "不同刚体的力矩共用参考点，外部微元可按刚体合并" do
    unit = %{@unit | position_m: {2, 1, 0}}
    split = %{@rock | position_m: {2, 0, 0}, mass_kg: 2}
    ballast = %{split | body: :platform, mass_kg: 4}
    load = MassCoupling.sample(unit, [split, ballast, split], @zero)
    assert load.unit_force_n == {0.0, 24.0, 0.0}
    assert load.loads.platform == %{force_n: {0.0, 12.0, 0.0}, torque_nm: {0.0, 0.0, 24.0}}
    assert load.loads.earth == %{force_n: {0.0, -12.0, 0.0}, torque_nm: {0.0, 0.0, -24.0}}
    assert load.potential_j == 18
    moved = MassCoupling.sample(unit, [split, ballast, split], {2, 3, 0})
    assert moved.loads.platform.torque_nm == @zero
    assert moved.loads.earth.torque_nm == @zero
  end

  test "保守力等于势能的负梯度，斜向微元覆盖三轴" do
    point = %{@unit | position_m: {0.75, 0.5, -0.25}}
    {fx, fy, fz} = MassCoupling.sample(point, [@rock], @zero).unit_force_n

    for {force, axis} <- [{fx, 0}, {fy, 1}, {fz, 2}] do
      u = fn dx ->
        pos = put_elem(point.position_m, axis, elem(point.position_m, axis) + dx)
        MassCoupling.sample(%{point | position_m: pos}, [@rock], @zero).potential_j
      end

      assert_in_delta force, (u.(-1.0e-5) - u.(1.0e-5)) / 2.0e-5, 1.0e-8
    end
  end

  test "半空间独立积分在离地 4 km 给出解析托力，上下偏移出现恢复力" do
    unit = %{@unit | q_j_kg: 1.0, radius_m: 8000}
    rho = 2500

    support = fn h ->
      # 每层圆盘等面积分为一对对径质量点，面积中位半径为 R/√2。
      step = (unit.radius_m - h) / 1000

      rings =
        for i <- 0..999, side <- [-1, 1] do
          depth = (i + 0.5) * step
          disk_r2 = (unit.radius_m - h - depth) * (unit.radius_m + h + depth)
          x = side * :math.sqrt(disk_r2 / 2)
          %{@rock | position_m: {x, -depth, 0}, mass_kg: rho * :math.pi() * disk_r2 * step / 2}
        end

      load = MassCoupling.sample(%{unit | position_m: {0, h, 0}}, rings, @zero)
      {fx, fy, fz} = load.loads.platform.force_n
      assert fx == 0 and fz == 0
      fy
    end

    # h/L = 1/2，解析值为 πρL²/3 的 27/64。
    expected = :math.pi() * rho * 8000 * 8000 * 9 / 64
    assert_in_delta support.(4000), expected, expected * 1.0e-6
    assert support.(3990) > expected
    assert support.(4010) < expected
  end

  test "阻尼只耗散径向相对运动，可以单独开启" do
    unit = %{@unit | q_j_kg: 0, b_per_s: 2, velocity_m_s: {3, 2, 0}}
    damping = MassCoupling.sample(unit, [@rock], @zero)
    assert damping.unit_force_n == {0.0, -9.0, 0.0}
    assert damping.loads.earth.force_n == {0.0, 9.0, 0.0}
    assert damping.heat_w == 18
    assert damping.potential_j == 0

    approaching = MassCoupling.sample(%{unit | velocity_m_s: {0, -2, 0}}, [@rock], @zero)
    assert approaching.unit_force_n == {0.0, 9.0, 0.0}
    assert approaching.heat_w == damping.heat_w

    for v <- [@zero, {1, 0, 2}] do
      still = MassCoupling.sample(%{unit | velocity_m_s: v}, [@rock], @zero)
      assert still.loads.platform.force_n == @zero
      assert still.heat_w == 0
    end
  end

  test "吸斥与阻尼叠加，整体平移不改变力，双方功率加势能变化率和发热闭合" do
    unit = %{@unit | velocity_m_s: {3, 2, 0}, b_per_s: 2}
    both = MassCoupling.sample(unit, [@rock], @zero)
    assert both.unit_force_n == {0.0, 3.0, 0.0}
    assert both.heat_w == 18
    assert both.potential_j == 9

    moving = %{unit | velocity_m_s: {4, 7, -1}}
    rock = %{@rock | velocity_m_s: {1, 5, -1}}
    assert MassCoupling.sample(moving, [rock], @zero) == both
    # 作用力只有 Y 分量，保守势能变化率为 −12 N × 2 m/s。
    mech_w = 7 * elem(both.loads.platform.force_n, 1) + 5 * elem(both.loads.earth.force_n, 1)
    assert mech_w + both.heat_w - 24 == 0
  end

  test "阻尼以距离权重截止，多个目标的耗散各计一次" do
    unit = %{@unit | q_j_kg: 0, b_per_s: 2, velocity_m_s: {0, 2, 0}}
    top = %{@rock | body: :other, position_m: {0, 2, 0}}
    limit = %{@rock | position_m: {0, 3, 0}}
    load = MassCoupling.sample(unit, [top, @rock, limit], @zero)
    assert load.heat_w == 36
    assert load.loads.platform.force_n == {0.0, -18.0, 0.0}
    assert load.loads.earth.force_n == load.loads.other.force_n
  end

  test "重合时保守力为零，启用阻尼且有相对运动时缺少径向定义" do
    unit = %{@unit | position_m: @zero, b_per_s: 2}
    coincident = MassCoupling.sample(unit, [@rock], @zero)
    assert coincident.potential_j == 16
    assert coincident.unit_force_n == @zero
    assert coincident.heat_w == 0
    moving = %{unit | velocity_m_s: {1, 0, 0}}
    assert MassCoupling.sample(%{moving | b_per_s: 0}, [@rock], @zero) == coincident
    assert_raise ArgumentError, ~r/径向/, fn -> MassCoupling.sample(moving, [@rock], @zero) end
  end

  test "非正半径、负阻尼及负质量都不是有效的采样参数" do
    for invalid <- [%{@unit | radius_m: 0}, %{@unit | radius_m: -2}, %{@unit | b_per_s: -1}] do
      assert_raise ArgumentError, fn -> MassCoupling.sample(invalid, [], @zero) end
    end

    assert_raise ArgumentError, fn ->
      MassCoupling.sample(@unit, [%{@rock | mass_kg: -1}], @zero)
    end
  end

  test "斜向且距离不为一米时，径向阻尼按单位方向投影，吸引的留存与发热分列" do
    # d = (1,1,0)，相对速度 = (3,1,4)，沿连线的投影为 (2,2,0)。
    # w = 1/4，阻尼力 (-4,-4,0) N，吸引力 (-8,-8,0) N。
    unit = %{@unit | position_m: {1, 1, 0}, velocity_m_s: {3, 1, 4}, q_j_kg: -4, b_per_s: 2}
    load = MassCoupling.sample(unit, [@rock], @zero)
    assert load.unit_force_n == {-12.0, -12.0, 0.0}
    assert load.loads.earth.force_n == {12.0, 12.0, 0.0}
    assert load.potential_j == -4
    assert load.release_reserve_j == 4
    assert load.heat_w == 16
  end

  test "四角平台等载、偏载和停用一角时，托力与倾覆力矩须分别检查" do
    corners = for x <- [-2, 2], z <- [-2, 2], do: {x, z}
    ground = for {x, z} <- corners, do: %{@rock | position_m: {x, 0, z}}

    # 每个单元距正下方微元 1.5 m，其余微元在范围外，单角托力 10.5 N。
    platform = fn active, center ->
      loads =
        for {x, z} <- active do
          unit = %{@unit | position_m: {x, 1.5, z}}
          MassCoupling.sample(unit, ground, center).loads.platform
        end

      {Enum.sum_by(loads, &elem(&1.force_n, 1)), Enum.sum_by(loads, &elem(&1.torque_nm, 0)),
       Enum.sum_by(loads, &elem(&1.torque_nm, 2))}
    end

    # 返回竖直托力、绕 X 的力矩、绕 Z 的力矩。参考点取当前重心。
    assert platform.(corners, {0, 1, 0}) == {42.0, 0.0, 0.0}
    assert platform.(corners, {0.5, 1, 0}) == {42.0, 0.0, -21.0}
    assert platform.(List.delete(corners, {2, 2}), {0, 1, 0}) == {31.5, 21.0, -21.0}
  end
end
