defmodule VoxelRegion.CoupledAssemblyTest do
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.{Assembly, CoupledAssembly, Damage, Prefab}
  alias VoxelRegion.Magic.{CouplingProgram, Semblance}
  @corners [{0, 0, 0}, {0, 0, 2}, {2, 0, 0}, {2, 0, 2}]
  @balance 5_000_000_000

  setup_all do
    props =
      Damage.load(
        Path.expand(
          "fixtures/combustion/14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json",
          __DIR__
        )
      )

    c = CouplingProgram.catalog()

    {:ok, ir} =
      CouplingProgram.compile(c,
        q_j_kg: 10,
        radius_m: 2,
        b_per_s: 8,
        energy_j: 300_000,
        size_mm: 500
      )

    mounts = for p <- @corners, do: {{:macro, p}, ir}

    supports =
      for {x, _, z} <- @corners, do: %{position_m: {x + 0.5, -0.8, z + 0.5}, mass_kg: 2650}

    %{catalog: c, props: props, mounts: mounts, supports: supports, wood: platform(props, 19)}
  end

  defp platform(props, material) do
    blocks = for x <- 0..2, z <- 0..2, do: {{x, 0, z}, material}
    bytes = Prefab.encode(%{Prefab.Draft.new() | macro_cells: blocks})
    {:ok, _, compiled} = Prefab.compile(bytes, %{})
    {:ok, body} = Assembly.build(compiled, props)
    body
  end

  defp start(c, extra \\ []) do
    CoupledAssembly.start(
      Keyword.get(extra, :body, c.wood),
      Keyword.get(extra, :mounts, c.mounts),
      Keyword.get(extra, :supports, c.supports),
      c.catalog,
      Keyword.get(extra, :bank, @balance)
    )
  end

  test "按四个入选表面程序实付报价；同一质量集只结算一次建场，不用荷载冒充能量", c do
    {:ok, s} = start(c)
    [{_, ir} | _] = c.mounts
    {:ok, spell} = CouplingProgram.build(c.catalog, ir, {1, 0})
    assert s.bank_mj == @balance - 4 * spell.quote.total_mj
    assert length(Enum.uniq_by(s.mounts, & &1.drive.id)) == 4

    for m <- s.mounts do
      assert m.drive.e_op_mj == 300_000_000 - m.startup_mj
      assert m.startup_mj > 0
    end

    assert {:error, :insufficient_energy} = start(c, bank: 4 * spell.quote.total_mj - 1)
    assert {:error, :duplicate_mount} = start(c, mounts: [hd(c.mounts), hd(c.mounts)])
    assert {:error, :empty_mount} = start(c, mounts: [{{:macro, {1, 1, 1}}, ir}])
  end

  test "移除外部质量后只剩重力；对称支撑的反作用与重力分开", c do
    {:ok, alone} = start(c, supports: [])
    assert alone.load.force_n == {0.0, -6750 * Semblance.gravity(), 0.0}
    assert alone.load.torque_nm == {0.0, 0.0, 0.0}
    assert alone.field_j > 0
    {:ok, s} = start(c)
    {fx, fy, fz} = s.load.force_n
    # 四个单元各自只接触到正下 1.3 m 的支点。
    assert_in_delta fy + 6750 * Semblance.gravity(), 4 * 2650 * 10 * 1.3 * 0.5775, 1.0e-7
    assert fx == 0 and fz == 0
    assert_in_delta elem(s.reaction_n, 1) + fy, -6750 * Semblance.gravity(), 1.0e-7
    assert s.load.torque_nm == {0.0, 0.0, 0.0}
  end

  test "同一预制件换石材后失去起升余量，乘员换边使力矩变号", c do
    {:ok, wood} = start(c)
    {:ok, stone} = start(c, body: platform(c.props, 11))
    assert elem(wood.load.force_n, 1) > 0
    assert elem(stone.load.force_n, 1) < 0

    [a, b] =
      for x <- [0.5, 2.5] do
        {:ok, body} = Assembly.attach_loads(c.wood, [%{position_m: {x, 1.9, 1.5}, mass_kg: 75}])
        {:ok, s} = start(c, body: body)
        elem(s.load.torque_nm, 2)
      end

    assert a > 0
    assert_in_delta a, -b, 1.0e-8
  end

  test "成形只付一次，供给从同一有限余额扣除，关闭单元时原位结清", c do
    {:ok, s} = start(c)
    {off, receipt} = CoupledAssembly.tick(s, feed_w: 1500, isolate: [{:macro, {0, 0, 0}}])
    assert length(off.mounts) == 3
    assert receipt.feed_mj == 3 * 1500 * 500
    assert s.bank_mj - off.bank_mj == receipt.feed_mj
    assert_in_delta off.field_j + receipt.released_j, s.field_j, 1.0e-7
    assert receipt.released_j > 0
    assert off.load.torque_nm != {0.0, 0.0, 0.0}
    assert length(receipt.ledgers) == 4

    for ledger <- receipt.ledgers do
      assert ledger.stored_before_mj + Enum.sum(Map.values(ledger.in)) ==
               ledger.stored_after_mj + Enum.sum(Map.values(ledger.out))
    end

    {again, bill} = CoupledAssembly.tick(off, feed_w: 100_000_000)
    assert again.bank_mj >= 0
    assert bill.feed_mj == off.bank_mj - again.bank_mj
    assert bill.rejected_mj > 0
    assert bill.released_j == 0
    assert_raise ArgumentError, fn -> CoupledAssembly.tick(s, feed_w: -1) end
  end

  test "同一装配体的重心上升只来自外部支撑，失去一角后发生角运动", c do
    {:ok, s} = start(c)
    rising = CoupledAssembly.advance(s, 0.01)
    assert elem(rising.motion.position_m, 1) > elem(c.wood.center_m, 1)
    assert rising.motion.omega_rad_s == {0.0, 0.0, 0.0}
    assert rising.heat_j > 0
    {off, _} = CoupledAssembly.tick(s, isolate: [{:macro, {2, 0, 2}}])
    tilting = CoupledAssembly.advance(off, 0.005)
    assert elem(tilting.motion.omega_rad_s, 0) > 0
    assert elem(tilting.motion.omega_rad_s, 2) < 0
    {:ok, alone} = start(c, supports: [])
    falling = CoupledAssembly.advance(alone, 0.01)
    assert_in_delta elem(falling.motion.velocity_m_s, 1), -Semblance.gravity() * 0.01, 1.0e-10
  end

  test "受阻尼平台趋向实际静力点，减半步长后能量差缩小", c do
    {:ok, s} = start(c)

    error = fn n ->
      t = Enum.reduce(1..n, s, fn _, s -> CoupledAssembly.advance(s, 0.5 / n) end)
      abs(CoupledAssembly.energy_j(t) + t.heat_j - CoupledAssembly.energy_j(s))
    end

    assert error.(100) < error.(50) / 3

    t =
      Enum.reduce(1..24, s, fn _, s ->
        {s, _} = CoupledAssembly.tick(s, feed_w: 500)
        Enum.reduce(1..50, s, fn _, s -> CoupledAssembly.advance(s, 0.01) end)
      end)

    assert length(t.mounts) == 4
    assert elem(t.motion.position_m, 1) > 0.7
    assert abs(elem(t.motion.velocity_m_s, 1)) < 0.005
    assert abs(elem(t.load.force_n, 1)) < 30
  end
end
