defmodule NpcServer.MemoryLimiterTest do
  @moduledoc """
  测试节点级 Hindsight 并发限流器（`NpcServer.MindCore.MemoryLimiter`）的自维护不变量：
  - `LIM-1`：并发执行严格不超过 `max_inflight`（同车道按 FIFO 排队放行）；
  - `LIM-2`：持证进程异常崩溃被杀后 `:DOWN` 立即释放许可，绝不泄漏；
  - `LIM-3`：等待超时返回 `{:error, :limiter_timeout}` 并清理排队项，不阻滞后续调用。
  """
  use ExUnit.Case, async: true

  alias NpcServer.MindCore.MemoryLimiter

  test "LIM-1: 并发数严格不超过 max_inflight 且结束后归零" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 2})
    counter = start_supervised!({Agent, fn -> %{cur: 0, peak: 0} end})

    tasks =
      for _ <- 1..6 do
        Task.async(fn ->
          MemoryLimiter.with_permit(limiter, 2_000, fn ->
            Agent.update(counter, fn %{cur: c, peak: p} ->
              %{cur: c + 1, peak: max(p, c + 1)}
            end)

            Process.sleep(40)

            Agent.update(counter, fn %{cur: c, peak: p} -> %{cur: c - 1, peak: p} end)
            :ok
          end)
        end)
      end

    assert Enum.all?(Task.await_many(tasks, 5_000), &(&1 == :ok))
    assert %{cur: 0, peak: peak} = Agent.get(counter, & &1)
    assert peak == 2
    assert %{inflight: 0, queued: 0, max_inflight: 2} = MemoryLimiter.observe(limiter)
  end

  test "LIM-2: 持证调用方被杀时 :DOWN 自动回收许可并唤醒排队者" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 1})
    parent = self()

    holder =
      spawn(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn ->
          send(parent, :acquired)

          receive do
            :never -> :ok
          end
        end)
      end)

    assert_receive :acquired, 1_000
    assert %{inflight: 1} = MemoryLimiter.observe(limiter)

    waiter =
      Task.async(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn -> :waiter_ok end)
      end)

    Process.sleep(30)
    assert %{inflight: 1, queued: 1} = MemoryLimiter.observe(limiter)

    # 强杀持证者（不走 after 块），验证 monitor 自动回收许可
    Process.exit(holder, :kill)
    assert :waiter_ok == Task.await(waiter, 2_000)
    assert %{inflight: 0, queued: 0} = MemoryLimiter.observe(limiter)
  end

  test "LIM-3: 等待许可超时返回 {:error, :limiter_timeout} 且不泄漏排队状态" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 1})
    parent = self()

    holder =
      spawn_link(fn ->
        MemoryLimiter.with_permit(limiter, 2_000, fn ->
          send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked, 1_000

    assert {:error, :limiter_timeout} =
             MemoryLimiter.with_permit(limiter, 60, fn -> :should_not_run end)

    send(holder, :release)
    Process.sleep(30)
    assert %{inflight: 0, queued: 0} = MemoryLimiter.observe(limiter)
  end

  test "LIM-4: 上游返回 {:error, :timeout} 时槽位进入排空冷却窗，防止叠加 ONNX 重试风暴" do
    limiter =
      start_supervised!({MemoryLimiter, name: nil, max_inflight: 1, timeout_cooldown_ms: 120})

    assert {:error, :timeout} =
             MemoryLimiter.with_permit(limiter, 1_000, fn -> {:error, :timeout} end)

    # 冷却期内槽位仍被占用，后续请求不得立即打入 Hindsight
    assert %{inflight: 0, cooldowns: 1} = MemoryLimiter.observe(limiter)

    t0 = System.monotonic_time(:millisecond)

    assert :ok =
             MemoryLimiter.with_permit(limiter, 1_000, fn -> :ok end)

    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed >= 90
    assert %{inflight: 0, cooldowns: 0, queued: 0} = MemoryLimiter.observe(limiter)
  end

  test "后台不能占满双槽，交互在后台排队期间可立即执行" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 2})
    first = hold(limiter, :background)
    assert_receive {:holding, :background}
    second = hold(limiter, :background)
    await_queued(limiter, 1)
    assert %{background_inflight: 1, background_queued: 1} = MemoryLimiter.observe(limiter)
    assert :ok = MemoryLimiter.with_permit(limiter, 500, fn -> :ok end)
    finish(first)
    assert_receive {:holding, :background}
    finish(second)
  end

  test "满槽时后到的交互先于后台获证" do
    limiter = start_supervised!({MemoryLimiter, name: nil, max_inflight: 2})
    a = hold(limiter, :interactive)
    b = hold(limiter, :interactive)
    assert_receive {:holding, :interactive}
    assert_receive {:holding, :interactive}
    bg = hold(limiter, :background)
    await_queued(limiter, 1)
    next = hold(limiter, :interactive)
    await_queued(limiter, 2)
    finish(a)
    assert_receive {:holding, lane}
    assert lane == :interactive
    finish(next)
    assert_receive {:holding, :background}
    finish(bg)
    finish(b)
  end

  defp hold(limiter, lane) do
    parent = self()

    Task.async(fn ->
      MemoryLimiter.with_permit(
        limiter,
        2000,
        fn ->
          send(parent, {:holding, lane})

          receive do
            :finish -> :ok
          end
        end,
        lane: lane
      )
    end)
  end

  defp finish(task) do
    send(task.pid, :finish)
    assert :ok = Task.await(task)
  end

  defp await_queued(limiter, n) do
    assert Enum.any?(1..100, fn _ ->
             if MemoryLimiter.observe(limiter).queued == n do
               true
             else
               Process.sleep(5)
               false
             end
           end)
  end
end
