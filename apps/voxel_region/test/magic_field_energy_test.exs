defmodule VoxelRegion.Magic.FieldEnergyTest do
  @moduledoc "只测试：固定质量集合下单个场的启动上限、整数移交与静态供能。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Cost, FieldEnergy, Program, Structure}

  setup_all do
    catalog = Catalog.load(Catalog.published_path())
    lamp = Enum.find(catalog.presets, &(&1.id == "lamp"))
    {:ok, %{groups: [group]} = program} = Program.decode_ir(lamp.program, catalog)

    site = %{
      ambient_k: 293.15,
      formation_distance_m: 3.0,
      emissivity: 0.9,
      exchange_w_per_m2_k: 10.0
    }

    price = Cost.quote_structure(program, catalog, site)
    %{catalog: catalog, drive: Structure.new({1, 0}, group, price, 17)}
  end

  test "同一质量集合正负势分别向上取整，保留同一笔机械功的毫焦尾差", %{catalog: c, drive: s} do
    # 上界 25 J。排斥需 9.1254 J，吸引需 25 − 9.1254 = 15.8746 J。
    for {q, potential, reserve, paid, rounding} <- [
          {2.5, 9.1254, 0, 9126, 0.0006},
          {-2.5, -9.1254, 25, 15_875, 0.0004}
        ] do
      assert {:ok, start} = FieldEnergy.start(s, c, q, 10, potential)
      assert start.reserve_j == reserve
      assert start.ledger.out.structure_mech_work_mj == paid
      assert start.ledger.stored_before_mj - start.ledger.stored_after_mj == paid
      assert start.drive.e_op_mj == s.e_op_mj - paid
      assert start.drive.last_tick == s.last_tick
      assert start.field_j == paid / 1000
      assert_in_delta start.rounding_j, rounding, 1.0e-12
      assert_in_delta start.field_j, potential + reserve + start.rounding_j, 1.0e-12
    end
  end

  test "初始净转移为零也要容得下整个可达势差", %{catalog: c, drive: s} do
    assert {:ok, start} = FieldEnergy.start(s, c, -4, 20, -80)
    assert start.drive == s
    assert start.field_j == 0
    assert start.reserve_j == 80

    peak = div(s.e_cap_mj, 1000) + 1
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, -1, peak, -peak)
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, 1, peak, 0)
  end

  test "不接受超出有符号势范围的采样", %{catalog: c, drive: s} do
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, -2, 10, -21)
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, 2, 10, -1)
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, 0, 10, 0.01)
  end

  test "超范围的强度或势能在折算毫焦前拒绝", %{catalog: c, drive: s} do
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, 1.0e308, 10, 0)
    assert {:error, :field_capacity} = FieldEnergy.start(s, c, 1, 10, 1.0e308)
  end

  test "沿结构时钟预付下一拍，拒收功率留在来源，建场功只付一次", %{catalog: c, drive: s} do
    {:ok, start} = FieldEnergy.start(s, c, 1, 1000, 950)
    assert {next, out} = FieldEnergy.step(start.drive, c, 100_000, 293.15)
    assert next.last_tick == 18
    assert out.ledger.stored_before_mj == start.ledger.stored_after_mj
    assert out.ledger.in.feed_mj == 100_000 * Structure.tick_ms()
    assert out.ledger.out.feed_rejected_mj > 0

    assert out.ledger.in.feed_mj - out.ledger.out.feed_rejected_mj ==
             trunc(s.phi_cap_w * Structure.tick_ms())

    assert out.ledger.out.structure_mech_work_mj == 0

    for feed <- [-1, 1.5] do
      assert_raise ArgumentError, fn -> FieldEnergy.step(next, c, feed, 293.15) end
    end
  end
end
