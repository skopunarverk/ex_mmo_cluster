defmodule VoxelRegion.CoupledMechanismTest do
  @moduledoc "只测试：外力来源、两体动量、就地储备和旋转实体接触。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{
    CoupledMechanism,
    Damage,
    MechanismContact,
    MechanismPower,
    Prefab,
    PrefabMechanism
  }

  alias VoxelRegion.Magic.CouplingProgram
  @zero {0, 0, 0}
  @a {0, 4, 0}
  @b {2, 4, 0}

  setup_all do
    path =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    props = Damage.load(path)
    %{props: props, c: CouplingProgram.catalog()}
  end

  defp parts(ctx, groups) do
    cells = for {_, _, ps} <- groups, p <- ps, do: {p, 11}
    {:ok, _, compiled} = Prefab.compile(Prefab.encode(%{Prefab.Draft.new() | cells: cells}), %{})

    specs =
      for {id, role, ps} <- groups, do: %{id: id, role: role, cells: Enum.map(ps, &{:micro, &1})}

    {:ok, bodies} = PrefabMechanism.build(compiled, ctx.props, specs)
    bodies
  end

  defp driver(q),
    do: %{
      id: "m",
      part: 1,
      cell: {:micro, @a},
      program: {:coupling, [q_j_kg: q, radius_m: 0.5, b_per_s: 10, energy_j: 8000]}
    }

  defp start(ctx, groups, mounts, supports \\ []) do
    {:ok, s} = CoupledMechanism.start(parts(ctx, groups), mounts, supports, ctx.c, 500_000_000)
    s
  end

  test "离轴同体场有势但只有重力，外部支点才产生净推力和反力矩", ctx do
    groups = [{1, :dynamic, [@a, {0, 5, 0}]}]
    s = start(ctx, groups, [driver(5)])
    assert s.field_j > 0
    assert s.loads[1].force_n == {0, -2 * 2650 / 512 * 9.81, 0}
    assert s.loads[1].torque_nm == @zero
    refute Map.has_key?(s.reactions, :ground)

    # 距离 R/2，负梯度给出 4·5·10·0.75·0.25/0.25 = 150 N。
    supported =
      start(ctx, groups, [driver(5)], [%{position_m: {0.0625, 0.3125, 0.0625}, mass_kg: 10}])

    assert supported.reactions.ground.force_n == {0, -150, 0}
    assert supported.reactions.ground.torque_nm == {150 / 16, 0, -150 / 16}
    assert_in_delta elem(supported.loads[1].force_n, 1), 150 - 2 * 2650 / 512 * 9.81, 1.0e-10
  end

  test "两个自由石块相互排斥并共同落体，另一件速度参与径向阻尼", ctx do
    s = start(ctx, [{1, :dynamic, [@a]}, {2, :dynamic, [@b]}], [driver(1)])
    {:ok, s} = CoupledMechanism.kick(s, 2, {0.1, 0, 0}, @zero)
    assert_in_delta s.heat_w, 10 * 2650 / 512 * 0.75 * 0.75 * 0.01, 1.0e-10
    next = Enum.reduce(1..50, s, fn _, s -> CoupledMechanism.advance(s, 0.001) end)
    {vx, vy, _} = next.motions[1].velocity_m_s
    assert vx < 0
    assert_in_delta vx + elem(next.motions[2].velocity_m_s, 0), 0.1, 1.0e-10
    assert_in_delta vy, -9.81 * 0.05, 1.0e-10
    assert next.max_impulse_error_ns < 1.0e-10
    assert next.max_angular_error_nms < 1.0e-7
    assert next.max_abs_residual_j < 0.0001
  end

  test "同格异驱动各自付费，吸引解除额度不能救活断路发光单元", ctx do
    light = %{id: "l", part: 1, cell: {:micro, @a}, program: {:glow, 100, 3000}}
    s = start(ctx, [{1, :dynamic, [@a]}, {2, :fixed, [@b]}], [driver(-10), light])
    [m, l] = s.mounts
    assert m.reserve_j == 10 * 2 * 2650 / 512
    assert m.field_j > 0 and m.field_j < m.reserve_j
    assert m.drive.id != l.drive.id and l.drive.glow_capable
    assert {:ok, limited} = CoupledMechanism.tick(s, feed_w: 3)
    assert limited.power.feed_mj == 1500
    assert hd(limited.mounts).ledger.in.feed_mj == 1500

    failed =
      Enum.reduce(1..12, s, fn _, s ->
        {:ok, next} = CoupledMechanism.tick(s, feed_w: 100_000, broken: ["l"])
        assert hd(next.mounts).reserve_j == m.reserve_j
        next
      end)

    assert List.last(failed.mounts).drive == nil
    assert List.last(failed.mounts).light_w == 0
    assert hd(failed.mounts).drive.status == :running
    {:ok, off} = CoupledMechanism.tick(failed, isolate: ["m"])
    assert off.power.bank_mj == failed.power.bank_mj
    assert off.power.released_j == m.field_j
    assert off.field_j == 0 and hd(off.mounts).reserve_j == 0
    assert MechanismPower.summary(off).drive_residual_mj == 0
    assert {:error, :throughput} = CoupledMechanism.tick(off, feed_w: 1, restart: ["m"])

    assert {:error, :unavailable_drive} =
             CoupledMechanism.tick(off, broken: ["m"], restart: ["m"])
  end

  test "旋转立方体的角落先触面，旁边净空没有虚假支撑", ctx do
    s = start(ctx, [{1, :dynamic, [@a]}, {2, :fixed, [{0, 1, 0}]}], [])
    body = s.parts[1].body
    angle = :math.pi() / 8
    m = %{s.motions[1] | rotation: {:math.cos(angle), 0, 0, :math.sin(angle)}}
    # 未旋转时仅贴 X 面，旋转后穿入；左下角小盒仍在旋转格之外。
    box = {{-1, 0, 0}, {0, 1, 1}}
    refute MechanismContact.overlaps_box?(body, s.motions[1], box)
    assert MechanismContact.overlaps_box?(body, m, box)
    refute MechanismContact.overlaps_box?(body, m, {{-1, 0, 0}, {0, 0.5, 1}})

    {gap, 2} = MechanismContact.clearance(body, m, s.fixed)
    assert_in_delta gap, 0.5625 - 0.25 - :math.sqrt(2) / 16, 1.0e-12

    {side, :ground} =
      MechanismContact.clearance(body, %{m | position_m: {0.25, 0.5625, 0.0625}}, s.fixed)

    assert_in_delta side, gap + 0.25, 1.0e-12
    {:ok, spinning} = CoupledMechanism.kick(s, 1, @zero, {0, 0, 3})
    seated = Enum.reduce(1..500, spinning, fn _, s -> CoupledMechanism.advance(s, 0.001) end)
    assert seated.seats[1].id == 2
    assert seated.motions[1].velocity_m_s == @zero
    assert elem(seated.motions[1].position_m, 1) > 0.3125
    {gap, 2} = MechanismContact.clearance(body, seated.motions[1], s.fixed)
    assert gap >= -1.0e-12 and gap < 1.0e-9
    assert seated.impact_j > 0 and seated.max_abs_residual_j < 1.0e-8
    assert seated.max_impulse_error_ns < 1.0e-8
  end
end
