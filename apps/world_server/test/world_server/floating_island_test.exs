defmodule WorldServer.FloatingIslandTest do
  @moduledoc """
  真实模块集成测试（Testing.md §2.2）：验证 `WorldServer.FloatingIsland` 定时换泊协调器：
  - 按 `MmoContracts.WorldTime` 确定性推进与订阅广播；
  - 换泊前先向主世界执行航道障碍拆除，清障成功才切换权威锚点；
  - 清障失败时显式停留在旧锚点并报告状态，恢复后幂等完成推进；
  - 订阅者退出自动摘除（自维护活性）。
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MmoContracts.FloatingIsland

  @clock %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * 60_000_000, day_duration_s: 4_200}
  @day_real_us 4_200 * 1_000_000

  defp test_island do
    {:ok, island} =
      FloatingIsland.new(%{
        id: "galaxia",
        waypoints: [{0, 1008, 0}, {64, 1008, 0}, {128, 1008, 64}],
        mode: :loop,
        start_day: 1,
        move_minute_of_day: 360,
        interval_days: 1,
        envelope: %{shape: :cylinder, radius_m: 2500, min_y: -256, max_y: 384}
      })

    island
  end

  test "按世界钟推进换泊：先清障后切锚点并广播给订阅者，订阅者退出后自动清理" do
    island = test_island()
    clock_agent = start_supervised!({Agent, fn -> @clock.epoch_us end}, id: :clock_ok)
    test_pid = self()

    clear_fn = fn :main_world_ref, key, ^island, step, opts ->
      send(test_pid, {:cleared, key, step, opts})
      {:ok, %{key: key, step: step, cleared_cells: 12}}
    end

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: :main_world_ref,
         clock_fn: fn -> Agent.get(clock_agent, & &1) end,
         clock_params: @clock,
         clear_fn: clear_fn,
         auto_schedule: false},
        id: :coord_ok
      )

    # 第 0 日 06:00：停在初始 0 号点，不触发清障
    refute_received {:cleared, _, _, _}
    assert {:ok, snap0} = WorldServer.FloatingIsland.subscribe(coord)
    assert snap0.active_step == 0
    assert snap0.active_anchor == {0, 1008, 0}
    assert snap0.next_move_at_us == @clock.epoch_us + @day_real_us

    # 额外订阅一个短命进程，验证退出后自动摘除不泄漏
    ephemeral =
      spawn(fn ->
        receive do
          _ -> :ok
        end
      end)

    assert {:ok, _} = WorldServer.FloatingIsland.subscribe(coord, ephemeral)
    ref = Process.monitor(ephemeral)
    Process.exit(ephemeral, :kill)
    assert_receive {:DOWN, ^ref, :process, ^ephemeral, :killed}

    # 拨钟到第 1 日 06:00 -> 应触发第 1 步清障并切锚点到 {64, 1008, 0}
    Agent.update(clock_agent, fn _ -> @clock.epoch_us + @day_real_us end)

    assert {:ok, snap1} = WorldServer.FloatingIsland.sync_now(coord)
    assert_receive {:cleared, "galaxia:step:1", 1, [margin_m: 0]}
    assert snap1.active_step == 1
    assert snap1.active_anchor == {64, 1008, 0}
    assert snap1.last_clearance.cleared_cells == 12
    assert_receive {:floating_island_anchor, ^snap1}

    # 确认已死订阅者已摘除
    assert map_size(:sys.get_state(coord).subscribers) == 1
  end

  test "清障失败反例：绝不静默切锚点，显式停留旧位并在恢复后成功推进" do
    island = test_island()
    clock_agent = start_supervised!({Agent, fn -> @clock.epoch_us end}, id: :clock_fail)
    fail_agent = start_supervised!({Agent, fn -> true end}, id: :fail_flag)

    clear_fn = fn _world, key, _island, step, _opts ->
      if Agent.get(fail_agent, & &1) do
        {:error, :disk_io_timeout}
      else
        {:ok, %{key: key, step: step, cleared_cells: 5}}
      end
    end

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: :main_world_ref,
         clock_fn: fn -> Agent.get(clock_agent, & &1) end,
         clock_params: @clock,
         clear_fn: clear_fn,
         auto_schedule: false},
        id: :coord_fail
      )

    {:ok, _} = WorldServer.FloatingIsland.subscribe(coord)

    # 拨钟到第 1 日 06:00，此时清障失败
    Agent.update(clock_agent, fn _ -> @clock.epoch_us + @day_real_us end)

    log =
      capture_log(fn ->
        assert {:error, :disk_io_timeout, blocked} = WorldServer.FloatingIsland.sync_now(coord)
        # 严格停留在旧锚点，不推进、不伪造广播
        assert blocked.active_step == 0
        assert blocked.active_anchor == {0, 1008, 0}
        assert blocked.status == {:clearance_failed, :disk_io_timeout}
      end)

    assert log =~ "floating_island_move_blocked"
    refute_received {:floating_island_anchor, _}

    # 故障恢复后再次对齐 -> 成功清障并切换新锚点
    Agent.update(fail_agent, fn _ -> false end)
    assert {:ok, recovered} = WorldServer.FloatingIsland.sync_now(coord)
    assert recovered.active_step == 1
    assert recovered.active_anchor == {64, 1008, 0}
    assert recovered.status == :ok
    assert_receive {:floating_island_anchor, ^recovered}
  end
end
