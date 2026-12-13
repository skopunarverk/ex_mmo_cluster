defmodule VoxelRegion.RigidMotionTest do
  @moduledoc "只测试。用解析轨迹和惯性系守恒量验证纯刚体步进。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.RigidMotion

  @props %{mass_kg: 2, inertia_kg_m2: {{3, 0, 0}, {0, 4, 0}, {0, 0, 5}}}
  @free %{force_n: {0, 0, 0}, torque_nm: {0, 0, 0}}
  @quarter_y {:math.sqrt(0.5), 0, :math.sqrt(0.5), 0}

  defp assert_vec({x, y, z}, {a, b, c}, eps \\ 1.0e-11) do
    assert_in_delta x, a, eps
    assert_in_delta y, b, eps
    assert_in_delta z, c, eps
  end

  test "质心保持惯性，恒力下的位移与速度符合解析解" do
    s = %RigidMotion{position_m: {-3, 2, 5}, velocity_m_s: {1, -4, 2}}
    free = RigidMotion.step(s, @props, @free, 0.5)
    assert_vec(free.position_m, {-2.5, 0, 6})
    assert_vec(free.velocity_m_s, {1, -4, 2})
    assert RigidMotion.energy_j(free, @props) == 21

    loaded = RigidMotion.step(s, @props, %{@free | force_n: {4, -20, 2}}, 0.5)
    assert_vec(loaded.position_m, {-2.25, -1.25, 6.125})
    assert_vec(loaded.velocity_m_s, {2, -9, 2.5})
    assert_vec(loaded.omega_rad_s, {0, 0, 0})
    assert loaded.rotation == {1.0, 0.0, 0.0, 0.0}
    assert RigidMotion.energy_j(loaded, @props) == 91.25
  end

  test "本地挂点先绕 Y 轴右手旋转，再叠加质心速度与世界角速度贡献" do
    s = %RigidMotion{
      position_m: {-3, 2, 5},
      velocity_m_s: {4, -1, 2},
      rotation: @quarter_y,
      omega_rad_s: {1, 2, 3}
    }

    p = RigidMotion.point(s, {2, 0, 0})
    assert_vec(p.position_m, {-3, 2, 3})
    assert_vec(p.velocity_m_s, {0, 1, 2})
  end

  test "完整惯性张量沿倾斜主轴承受世界恒矩，质心静止" do
    # 每行和为 8，本地 (1,1,1) 为主轴，绕 Y 轴转 90° 对应世界 (1,1,-1)。
    props = %{@props | inertia_kg_m2: {{8, -1, 1}, {-1, 7, 2}, {1, 2, 5}}}
    s = %RigidMotion{rotation: @quarter_y}
    moved = RigidMotion.step(s, props, %{@free | torque_nm: {16, 16, -16}}, 0.1)
    assert_vec(moved.position_m, {0, 0, 0})
    assert_vec(moved.omega_rad_s, {0.2, 0.2, -0.2})
    assert_in_delta RigidMotion.energy_j(moved, props), 0.48, 1.0e-12
  end

  test "匀速绕 Y 转过四分之一周，挂点方向误差随步长减半按二阶下降" do
    error = fn n ->
      s = %RigidMotion{omega_rad_s: {0, 1, 0}}
      last = advance(s, @free, n, :math.pi() / (2 * n))
      {x, y, z} = RigidMotion.point(last, {1, 0, 0}).position_m
      assert_in_delta y, 0.0, 1.0e-12
      assert_in_delta z, -1.0, 1.0e-9
      abs(x)
    end

    coarse = error.(100)
    assert coarse < 4.0e-5
    assert error.(200) < coarse / 3.9
  end

  test "非主轴自由转动有陀螺项，持续转动保持动能和世界角动量" do
    s = %RigidMotion{omega_rad_s: {1, 2, 3}}
    # 欧拉方程在初始姿态的角加速度为 (-2, 1.5, -0.4) rad/s²。
    {x, y, z} = RigidMotion.step(s, @props, @free, 1.0e-6).omega_rad_s
    assert_vec({(x - 1) * 1.0e6, (y - 2) * 1.0e6, (z - 3) * 1.0e6}, {-2, 1.5, -0.4}, 1.0e-5)

    last = advance(s, @free, 1000, 0.004)
    {w, a, b, c} = last.rotation
    assert_in_delta w * w + a * a + b * b + c * c, 1.0, 1.0e-13
    assert_in_delta RigidMotion.energy_j(last, @props), 32.0, 1.0e-8
    assert_vec(world_momentum(last), {3, 8, 15}, 1.0e-8)
  end

  test "非主轴转动中恒定的世界力矩以角冲量改变世界角动量" do
    s = %RigidMotion{rotation: @quarter_y, omega_rad_s: {1, 2, 3}}
    last = advance(s, %{@free | torque_nm: {2, -1, 7}}, 500, 0.002)
    assert_vec(world_momentum(last), {7, 7, 16}, 1.0e-8)
  end

  test "拒绝不合法状态、非正质量或步长以及非对称或非正定的惯量" do
    s = %RigidMotion{}

    for dt <- [0, -0.1, :bad] do
      assert_raise ArgumentError, fn -> RigidMotion.step(s, @props, @free, dt) end
    end

    for props <- [
          %{@props | mass_kg: 0},
          %{@props | mass_kg: -1},
          %{@props | inertia_kg_m2: {{3, 1, 0}, {0, 4, 0}, {0, 0, 5}}},
          %{@props | inertia_kg_m2: {{1, 1, 0}, {1, 1, 0}, {0, 0, 1}}},
          %{@props | inertia_kg_m2: {{1, 2, 0}, {2, 1, 0}, {0, 0, -1}}}
        ] do
      assert_raise ArgumentError, fn -> RigidMotion.step(s, props, @free, 0.01) end
      assert_raise ArgumentError, fn -> RigidMotion.energy_j(s, props) end
    end

    assert_raise ArgumentError, fn ->
      RigidMotion.point(%{s | rotation: {0, 0, 0, 0}}, {1, 0, 0})
    end

    assert_raise ArgumentError, fn -> RigidMotion.point(s, {1, 0, :bad}) end

    assert_raise ArgumentError, fn ->
      RigidMotion.step(s, @props, %{@free | torque_nm: {0, nil, 0}}, 0.01)
    end
  end

  test "过大步长使陀螺项迭代失稳时显式失败" do
    s = %RigidMotion{omega_rad_s: {1, 2, 3}}
    assert_raise ArithmeticError, ~r/收敛/, fn -> RigidMotion.step(s, @props, @free, 12) end
  end

  defp advance(s, load, n, dt) do
    Enum.reduce(1..n, s, fn _, acc -> RigidMotion.step(acc, @props, load, dt) end)
  end

  # 直接观察以静止质心为原点的三根主轴，独立合成各主轴的角动量。
  defp world_momentum(%{omega_rad_s: {x, y, z}} = s) do
    axes = [{{1, 0, 0}, 3}, {{0, 1, 0}, 4}, {{0, 0, 1}, 5}]

    Enum.reduce(axes, {0, 0, 0}, fn {axis, inertia}, {a, b, c} ->
      {u, v, w} = RigidMotion.point(s, axis).position_m
      l = inertia * (u * x + v * y + w * z)
      {a + l * u, b + l * v, c + l * w}
    end)
  end
end
