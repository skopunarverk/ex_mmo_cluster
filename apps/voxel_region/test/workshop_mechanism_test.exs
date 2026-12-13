Code.require_file("../bench/workshop_flight.exs", __DIR__)
Code.require_file("../bench/workshop_exchange.exs", __DIR__)

defmodule VoxelRegion.WorkshopMechanismTest do
  @moduledoc "只测试：从真实设计、报价与工作台 JSON 观察支撑、失电和重建。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{Damage, WorkshopDesign, WorkshopExchange, WorkshopFlight}
  alias VoxelRegion.Magic.CouplingProgram

  setup_all do
    path =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    props = Damage.load(path)

    lamp =
      Path.expand("../bench/workshop_streetlamp.json", __DIR__) |> File.read!() |> Jason.decode!()

    %{props: props, c: CouplingProgram.catalog(), lamp: lamp}
  end

  defp run(ctx, request) do
    assert {:ok, result} = WorkshopFlight.run(request, ctx.props, ctx.c)
    assert result.initial_mj == result.bank_mj + result.construction_mj + result.feed_mj

    assert result.loaded_mj + result.feed_mj ==
             result.startup_mj + result.stored_mj + result.loss_mj + result.light_mj

    assert result.bank_residual_mj == 0 and result.drive_residual_mj == 0
    assert result.max_abs_residual_j < 0.001
    assert result.max_impulse_error_ns < 1.0e-8
    assert result.max_angular_error_nms < 1.0e-7
    assert Enum.all?(result.frames, fn f -> Enum.all?(f.parts, &(&1.clearance_m >= -1.0e-12)) end)
    result
  end

  defp frame(result, t), do: Enum.find(result.frames, &(&1.time_ms == t))
  defp head(result, t), do: hd(frame(result, t).parts)
  defp last(result), do: hd(List.last(result.frames).parts)

  test "单柱等重平衡不能抗横移，径向阻尼也不能回正", ctx do
    post = %{"id" => "post", "role" => "fixed", "cells" => Enum.map(0..11, &[0, &1, 0, 11])}
    head = %{"id" => "head", "role" => "dynamic", "cells" => [[0, 14, 0, 11], [0, 15, 0, 11]]}
    # 仅底格在半径内，按 2mg 与 4qm·h·(1-h²/R²)/R² 配平到千分位。
    m = %{
      "id" => "base",
      "cell" => [0, 11, 0],
      "part" => "post",
      "energy_j" => 8000,
      "coupling" => [7.580, 100, 0.49]
    }

    r = %{
      ctx.lamp
      | "parts" => [post, head],
        "mounts" => [m],
        "ticks" => 2,
        "events" => [%{"tick" => 1, "kick" => ["head", [0.02, 0, 0], [0, 0, 0]]}]
    }

    o = run(ctx, r)
    assert_in_delta Enum.at(head(o, 125).pose, 1), 1.875, 0.00001
    assert hd(last(o).pose) - 0.0625 > 10 * 0.02
    assert o.impact_j == 0 and o.heat_j > 0
  end

  test "四角八对作用平衡，三轴平移与三轴角扰动均回稳且耗散", ctx do
    # 每个角只覆盖相邻两臂。竖直分量为每格质量乘 4q h(1-r²/R²)/R²。
    m = 750 / 512
    lift = 8 * 4 * 6.306 * m * 0.25 * (1 - 0.375 * 0.375 / (0.41 * 0.41)) / (0.41 * 0.41)
    assert_in_delta lift, 5 * m * 9.81, 0.002
    stable = run(ctx, ctx.lamp)
    assert stable.active_units == 6 and stable.light_w == 100
    assert stable.light_mj == 100 * 12000
    assert_in_delta last(stable).clearance_m, 0.125, 0.00001
    assert stable.max_abs_residual_j < 1.0e-8

    for wx <- [0.2, -0.2] do
      kick = %{"tick" => 2, "kick" => ["head", [0.04, 0.09, -0.03], [wx, 0.3, -0.15]]}
      o = run(ctx, %{ctx.lamp | "events" => [kick]})
      assert o.prefab_id == stable.prefab_id
      assert o.impact_j == 0
      assert_in_delta o.heat_j, o.impulse_work_j, 0.00001
      assert o.heat_j > 0.04

      for i <- [0, 1, 2, 4, 5, 6] do
        rest = Enum.at(last(stable).pose, i)
        deltas = for f <- o.frames, do: Enum.at(hd(f.parts).pose, i) - rest
        assert Enum.max_by(deltas, &abs/1) |> abs() > 0.001

        # 同向耦合有一项近单调回稳。反向扰动应在全部六个自由度上越过平衡位置。
        if wx < 0, do: assert(Enum.max(deltas) > 1.0e-6 and Enum.min(deltas) < -1.0e-6)
        assert abs(List.last(deltas)) < 1.0e-7
      end
    end
  end

  test "同一实体换材按密度计质量，增加高位点载荷降低实体净空，超载不穿座", ctx do
    stone =
      update_in(ctx.lamp, ["parts", Access.at(1), "cells"], fn cells ->
        Enum.map(cells, &List.replace_at(&1, 3, 11))
      end)

    {:ok, d} = WorkshopDesign.compile(stone, ctx.props, ctx.c)
    assert d.parts["head"].body.mass_kg == 5 * 2650 / 512

    load = fn kg ->
      run(ctx, put_in(ctx.lamp, ["parts", Access.at(1), "loads"], [[0.3125, 1.9375, 0.3125, kg]]))
    end

    heavier = load.(1)
    assert last(heavier).clearance_m > 0.10 and last(heavier).clearance_m < 0.12
    assert_in_delta last(heavier).clearance_m, head(heavier, 5000).clearance_m, 1.0e-6
    overloaded = load.(50)
    assert overloaded.status == "seated" and overloaded.active_units == 6
    assert overloaded.impact_j > 0
    assert_in_delta last(overloaded).clearance_m, 0, 1.0e-10
    assert last(overloaded).pose == head(overloaded, 1000).pose
  end

  test "断电后先消耗本地储能，失托、落座、熄灯，再以真实建构和建场费用重启", ctx do
    cut = %{"tick" => 3, "feed_w" => 0}
    ids = Enum.map(ctx.lamp["mounts"], & &1["id"])
    restore = %{"tick" => 22, "feed_w" => 1_000_000, "restart" => ids}
    off = run(ctx, %{ctx.lamp | "events" => [cut]})
    assert frame(off, 1500).active_units == 6
    assert frame(off, 1500).energy_j < frame(off, 1000).energy_j
    refute head(off, 3000).seated
    assert head(off, 3500).seated and head(off, 3500).light_w == 100
    assert_in_delta Enum.at(last(off).pose, 1), 1.6875, 1.0e-9
    assert off.active_units == 0 and off.light_w == 0 and off.stored_mj == 0
    assert off.impact_j > 0 and off.released_j > 0
    assert_in_delta off.impact_j + off.heat_j, 5 * 750 / 512 * 9.81 * 0.125, 0.001
    on = run(ctx, %{ctx.lamp | "events" => [cut, restore], "ticks" => 40})
    assert head(on, 10500).seated and head(on, 10500).light_w == 0
    refute last(on).seated
    assert on.active_units == 6 and on.light_w == 100
    assert on.construction_mj == 2 * off.construction_mj
    assert on.startup_mj > 2 * off.startup_mj
    assert_in_delta last(on).clearance_m, 0.125, 0.00001
  end

  test "接收通路故障按驱动生效，主动撤场直接失去升力", ctx do
    broken = %{"tick" => 2, "broken" => ["light"]}
    isolated = %{"tick" => 13, "isolate" => ~w(lift0 lift1 lift2 lift3 brake)}
    o = run(ctx, %{ctx.lamp | "events" => [broken, isolated], "ticks" => 14})
    assert head(o, 1000).light_w == 100
    assert frame(o, 6000).active_units == 5 and head(o, 6000).light_w == 0
    assert frame(o, 6025).active_units == 0
    assert head(o, 6025).clearance_m < 0.124
    assert last(o).seated
    assert_in_delta o.impact_j, 5 * 750 / 512 * 9.81 * 0.125, 0.001
  end

  test "单宏格自由落地，地面冲量与落差手算相符", ctx do
    block = %{"id" => "block", "role" => "dynamic", "cells" => [[0, 1, 0, 19]]}

    o =
      run(ctx, %{ctx.lamp | "scale" => "macro", "parts" => [block], "mounts" => [], "ticks" => 2})

    assert o.status == "seated"
    assert_in_delta o.impact_j, 750 * 9.81, 1.0e-6
    assert_in_delta Enum.at(last(o).pose, 1), 0.5, 1.0e-10
  end

  test "真实文件交接回传同一修订和编译身份", ctx do
    root =
      Path.join(
        System.tmp_dir!(),
        "mechanism_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    dir = Path.join(root, "one")
    request = %{ctx.lamp | "ticks" => 1, "revision" => 17}
    assert {:ok, design} = WorkshopDesign.compile(request, ctx.props, ctx.c)

    task =
      Task.async(fn ->
        WorkshopExchange.serve(root, "one", &WorkshopFlight.run(&1, ctx.props, ctx.c),
          max_requests: 1,
          timeout_ms: 5000
        )
      end)

    wait_ready(Path.join(dir, "ready.json"), System.monotonic_time(:millisecond) + 3000)
    tmp = Path.join(dir, "input.tmp")
    File.write!(tmp, Jason.encode!(request))
    File.rename!(tmp, Path.join(dir, "request.json"))
    assert {:ok, %{processed: 1, last_revision: 17, reason: :limit}} = Task.await(task, 6000)
    result = Path.join(dir, "response.json") |> File.read!() |> Jason.decode!()
    assert %{"ok" => true, "revision" => 17, "mode" => "mechanism", "frames" => frames} = result
    assert result["prefab_id"] == Base.encode16(design.prefab_id, case: :lower)
    assert length(frames) == 21

    assert [%{"id" => "head", "pose" => [0.3125, 1.8125, 0.3125, 1.0, +0.0, +0.0, +0.0]}] =
             hd(frames)["parts"]

    assert List.last(frames)["light_w"] == 100
  end

  defp wait_ready(path, deadline) do
    unless File.exists?(path) do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(5)
      wait_ready(path, deadline)
    end
  end

  test "错误的事件、挂点与编译几何在起飞前拒绝", ctx do
    for {path, value} <- [
          {["ticks"], 0},
          {["events"], [%{"tick" => 1, "isolate" => ["bogus"]}]},
          {["events"], [%{"tick" => 1, "kick" => ["base", [0, 1, 0], [0, 0, 0]]}]},
          {["mounts", Access.at(0), "cell"], [3, 11, 3]},
          {["mounts", Access.at(0), "id"], "light"},
          {["mounts", Access.at(5), "glow_w"], -1},
          {["parts", Access.at(1), "cells"], [[0, 0, 0, 11], [1, 1, 1, 11]]}
        ] do
      assert {:error, _} = WorkshopFlight.run(put_in(ctx.lamp, path, value), ctx.props, ctx.c)
    end
  end
end
