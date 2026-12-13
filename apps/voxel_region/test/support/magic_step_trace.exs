defmodule VoxelRegion.TestSupport.MagicStepTrace do
  @moduledoc """
  只测试。设置 LOAD_STEP_TRACE_DIR 时，给本次进程内 World 记 OTP 原生文件跟踪。
  每拍只有一次 step_times 调用带参数，保存原始墙钟起止、调度器、切换和 GC。
  运行时无逐步诊断回调，跟踪仍有开销。原始文件由 :dbg.trace_client(:file, ...) 离线读取。
  """

  # Mix 会从应用测试的加载路径中裁掉未依赖的 OTP 应用。文件跟踪只依赖本机 OTP 的 runtime_tools。
  if System.get_env("LOAD_STEP_TRACE_DIR") do
    [ebin] = Path.wildcard(Path.join([:code.root_dir(), "lib", "runtime_tools-*", "ebin"]))
    true = Code.append_path(ebin)
    Code.ensure_loaded!(:dbg)
  end

  @summary {VoxelRegion.World.Structures, :step_times, 2}

  @doc "跟踪本档 World，返回本次观测句柄。未启用时返回 nil。"
  def start(world, name, warmup) do
    if root = System.get_env("LOAD_STEP_TRACE_DIR") do
      dir = Path.join(root, name)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "pid"), System.pid())
      path = Path.join(dir, "events") |> String.to_charlist()
      port = apply(:dbg, :trace_port, [:file, path]).()
      Code.ensure_loaded!(VoxelRegion.World.Structures)
      1 = :erlang.trace_pattern(@summary, [{:_, [], [{:message, :"$_"}]}], [:local])

      1 =
        :erlang.trace(world, true, [
          :call,
          :arity,
          :running,
          :scheduler_id,
          :monotonic_timestamp,
          :garbage_collection,
          {:tracer, port}
        ])

      {world, port, dir, warmup, offset()}
    end
  end

  @doc "停止跟踪并等待事件落盘，保存与 Linux 单调时钟的对齐样本。"
  def stop(nil), do: :ok

  def stop({world, port, dir, warmup, started}) do
    finished = offset()
    :erlang.trace(world, false, [:all])
    :erlang.trace_pattern(@summary, false, [:local])
    ref = :erlang.trace_delivered(world)

    receive do
      {:trace_delivered, ^world, ^ref} -> :ok
    after
      5000 -> raise "magic_step_trace_delivery_timeout"
    end

    Port.close(port)
    File.write!(Path.join(dir, "clock"), :erlang.term_to_binary({warmup, started, finished}))
  end

  # 取夹住 os.perf_counter 的最短采样区间，给跨时钟对齐误差一个可复核上界。
  defp offset do
    Enum.min(
      for _ <- 1..32 do
        t = System.monotonic_time(:nanosecond)
        os = :os.perf_counter(:nanosecond)
        {System.monotonic_time(:nanosecond) - t, os - t}
      end
    )
  end
end
