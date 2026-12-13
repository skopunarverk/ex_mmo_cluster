Code.require_file("../bench/workshop_flight.exs", __DIR__)

defmodule VoxelRegion.WorkshopFlightTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{Damage, WorkshopFlight}
  alias VoxelRegion.Magic.CouplingProgram

  setup_all do
    path =
      Path.expand(
        "fixtures/combustion/14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json",
        __DIR__
      )

    %{props: Damage.load(path), catalog: CouplingProgram.catalog()}
  end

  defp deck(material) do
    cells = for x <- 0..2, z <- 0..2, do: [x, 0, z, material]
    mounts = for x <- [0, 2], z <- [0, 2], do: [x, 0, z, 10, 8, 2]
    %{"cells" => cells, "mounts" => mounts, "revision" => 1}
  end

  test "装配者只提交设计，服务器决定质量、起飞、重心轨迹和材料替换后果", c do
    {:ok, wood} = WorkshopFlight.run(deck(19), c.props, c.catalog)
    assert wood.status == "settled"
    assert wood.mass_kg == 6750
    assert wood.center_m == [1.5, 0.5, 1.5]
    assert Enum.take(hd(wood.frames), 8) == [0.0, 1.5, 0.5, 1.5, 1.0, 0.0, 0.0, 0.0]
    [t, _, y, _, _, _, _, _, _] = List.last(wood.frames)
    assert t == 12.0
    assert_in_delta y - 0.5, 0.24287, 0.0001
    assert wood.peak_rise_m >= y - 0.5
    assert wood.max_abs_residual_j < 1.0
    assert wood.bank_mj < wood.initial_mj
    assert wood.active_units == 4

    {:ok, stone} = WorkshopFlight.run(deck(11), c.props, c.catalog)
    assert stone.status == "grounded"
    assert stone.mass_kg == 23850
    assert stone.peak_rise_m == 0
    refute stone.prefab_id == wood.prefab_id
    {:ok, empty} = WorkshopFlight.run(%{deck(19) | "mounts" => []}, c.props, c.catalog)
    assert empty.status == "grounded"
  end

  test "站在中央会随平台升起，偏心站位会产生倾斜，飞行过程中不穿过支座", c do
    rider = Map.put(deck(19), "passenger", [1, 0, 1])
    {:ok, s} = WorkshopFlight.run(rider, c.props, c.catalog)
    assert s.mass_kg == 6825 and s.status == "settled"

    assert_in_delta List.last(s.frames) |> Enum.at(2) |> Kernel.-(Enum.at(s.center_m, 1)),
                    0.23391,
                    0.0001

    {:ok, edge} = WorkshopFlight.run(%{rider | "passenger" => [0, 0, 0]}, c.props, c.catalog)
    assert Enum.any?(edge.frames, fn [_, _, _, _, _, x, _, z, _] -> abs(x) + abs(z) > 1.0e-4 end)
    assert edge.min_clearance_m >= -1.0e-7
    assert edge.prefab_id == s.prefab_id
  end

  test "主动撤掉所有单元后重新落地，撤场结清与下落可追踪", c do
    {:ok, result} = WorkshopFlight.run(deck(19), c.props, c.catalog, shutdown_tick: 11)
    assert result.status == "landed"
    assert result.active_units == 0
    assert result.released_j > 0
    assert result.impact_j > 0
    assert result.min_clearance_m >= -1.0e-7
    assert_in_delta Enum.at(List.last(result.frames), 2), 0.5, 1.0e-6
    time = hd(List.last(result.frames))
    assert time > 5.0 and time < 6.0
  end

  test "非法挂点和伪造质量不进入运动", c do
    assert {:error, :empty_mount} =
             WorkshopFlight.run(
               %{deck(19) | "mounts" => [[4, 0, 0, 10, 8, 2]]},
               c.props,
               c.catalog
             )

    assert {:error, _} = WorkshopFlight.run(Map.put(deck(19), "mass_kg", 1), c.props, c.catalog)
  end

  test "一侧先触地且运动时间为零时，保留建场支出，不能预扣下一拍", c do
    request = %{
      "revision" => 1,
      "cells" => [[0, 0, 0, 19], [1, 0, 0, 19], [2, 0, 0, 19]],
      "mounts" => [[0, 0, 0, 15, 0, 2]]
    }

    assert {:ok, r} = WorkshopFlight.run(request, c.props, c.catalog)
    assert r.status == "grounded" and length(r.frames) == 1
    assert r.initial_mj - r.construction_mj == r.bank_mj
  end

  test "工作台只接收布尔撤场指令，由服务器决定撤场拍", c do
    assert {:ok, r} = WorkshopFlight.run(Map.put(deck(19), "shutdown", true), c.props, c.catalog)
    assert r.status == "landed" and r.active_units == 0
    assert hd(List.last(r.frames)) > 5
    assert hd(List.last(r.frames)) < 6

    assert {:error, :invalid_request} =
             WorkshopFlight.run(Map.put(deck(19), "shutdown", 11), c.props, c.catalog)
  end
end
