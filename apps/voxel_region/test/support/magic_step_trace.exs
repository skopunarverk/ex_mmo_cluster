defmodule VoxelRegion.TestSupport.MagicStepTrace do
  @moduledoc """
  只测试。默认用独立 OTP 会话把本档 World 每拍一次的 step_times/2 参数发给计量进程。
  仅设置 LOAD_STEP_TRACE_DIR 时额外记录 OTP 原生文件跟踪。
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

  @doc "只跟踪本档 World 的拍末汇总，独立于可选的调度与 GC 文件跟踪。"
  def start(world, name, warmup) do
    Code.ensure_loaded!(VoxelRegion.World.Structures)
    session = :trace.session_create(__MODULE__, self(), [])
    1 = :trace.function(session, @summary, true, [:local])
    1 = :trace.process(session, world, true, [:call])
    {session, start_file(world, name, warmup)}
  end

  @doc "按结构日志的拍号接收对应样本。跟踪和日志异步送达，不能用消息到达顺序推断所属拍。"
  def take!(world, %{"tick" => tick}) do
    receive do
      {:trace, ^world, :call, {VoxelRegion.World.Structures, :step_times, [^tick, spans]}} ->
        Enum.map(spans, fn {_id, started, ended} -> ended - started end)
    after
      5000 -> raise "magic_step_trace_missing tick=#{tick}"
    end
  end

  def take!(_world, _), do: raise(ArgumentError, "magic_step_trace_missing voxel_structure_tick")

  @doc "核对逐拍和窗口样本数，按全部单步的离散最近秩计算分布，保留所有尾部样本。"
  def distribution!(ticks, expected) do
    samples =
      Enum.flat_map(ticks, fn %{structure: %{"tick" => tick, "structures" => n}, step_us: us} ->
        check_count!(tick, n, length(us))
        us
      end)

    count = length(samples)
    check_count!(:window, expected, count)
    if count == 0, do: raise(ArgumentError, "magic_step_trace_empty")

    sorted = Enum.sort(samples)

    # 从 1 开始的秩是 ceil(count * p)。转成零基下标后用整数除法，避免整千边界偏移。
    percentile = fn permille -> Enum.at(sorted, div(count * permille - 1, 1000)) end

    %{
      count: count,
      p50: percentile.(500),
      p95: percentile.(950),
      p99: percentile.(990),
      p999: percentile.(999),
      max: List.last(sorted),
      over_100us: Enum.count(samples, &(&1 > 100))
    }
  end

  defp check_count!(_tick, n, n), do: :ok

  defp check_count!(tick, expected, actual) do
    raise ArgumentError,
          "magic_step_trace_count tick=#{tick} expected=#{expected} actual=#{actual}"
  end

  @doc "判定本档窗口的全部单步 p99.9，最大值仅用于观察。"
  def verdict(%{p999: us}, limit),
    do: {:structure_step_p999, us <= limit, "全部单步 p99.9 #{us} µs ≤ #{limit}"}

  defp start_file(world, name, warmup) do
    if root = System.get_env("LOAD_STEP_TRACE_DIR") do
      dir = Path.join(root, name)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "pid"), System.pid())
      path = Path.join(dir, "events") |> String.to_charlist()
      port = apply(:dbg, :trace_port, [:file, path]).()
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
  def stop({session, file}) do
    :trace.session_destroy(session)
    stop_file(file)
  end

  defp stop_file(nil), do: :ok

  defp stop_file({world, port, dir, warmup, started}) do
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
