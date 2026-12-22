defmodule NpcServer.MindCore.MemoryLimiter do
  @moduledoc """
  全局系统功能：节点级 Hindsight 并发限流信号量（护住 2048m 同机 Hindsight 容器，避免多 NPC 多路召回叠加打满 ONNX 槽位）。

  设计不变量（遵循系统正交与自维护不变量）：
  - 唯一持有许可计数、在途调用者监视器与分车道 FIFO 队列，交互优先，后台最多占用 max(1, 总槽数 - 1) 槽；
  - 每个发放的许可均绑定 `Process.monitor(caller_pid)`：调用方崩溃或 `Task.async_stream` 超时被杀时，
    `:DOWN` 立即回收许可并唤醒下一个等待者，绝不泄漏许可；
  - 缺省上限 `2`（对齐 Hindsight 容器 `max_slots=2`，可通过环境变量 `NPC_HINDSIGHT_MAX_CONCURRENCY` 覆盖）；
  - 离线单测未启动本服务（`:noproc`）时 `with_permit/3` 透明直通，不强绑监督树。
  """
  use GenServer

  @default_max_inflight 2
  @default_timeout_cooldown_ms 5_000

  defstruct max_inflight: @default_max_inflight,
            timeout_cooldown_ms: @default_timeout_cooldown_ms,
            inflight: %{},
            cooldowns: %{},
            waiters: %{interactive: :queue.new(), background: :queue.new()}

  @doc "返回默认最大并发许可数（可通过 `NPC_HINDSIGHT_MAX_CONCURRENCY` 覆盖）。"
  @spec configured_max_inflight() :: pos_integer()
  def configured_max_inflight do
    case System.get_env("NPC_HINDSIGHT_MAX_CONCURRENCY") do
      nil ->
        @default_max_inflight

      raw ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n > 0 -> n
          _ -> @default_max_inflight
        end
    end
  end

  @doc "返回上游 `:timeout` 后的槽位排空冷却毫秒数（`NPC_HINDSIGHT_TIMEOUT_COOLDOWN_MS` 可覆盖，0 关闭）。"
  @spec configured_timeout_cooldown_ms() :: non_neg_integer()
  def configured_timeout_cooldown_ms do
    case System.get_env("NPC_HINDSIGHT_TIMEOUT_COOLDOWN_MS") do
      nil ->
        @default_timeout_cooldown_ms

      raw ->
        case Integer.parse(String.trim(raw)) do
          {n, ""} when n >= 0 -> n
          _ -> @default_timeout_cooldown_ms
        end
    end
  end

  @doc "启动节点级 Hindsight 并发限流器。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  在受限并发许可内执行 `fun`。

  - 正常获取到许可后执行 `fun.()`，正常返回或异常抛出均归还许可，上游超时保留冷却；
  - 等待许可超过 `timeout_ms` 返回 `{:error, :limiter_timeout}` 并通知限流器取消排队；
  - 限流器进程未启动（`:noproc`）时直接执行 `fun.()`（离线单测兼容）。
  """
  @spec with_permit(pos_integer(), (-> result)) :: result | {:error, :limiter_timeout}
        when result: var
  def with_permit(timeout_ms, fun), do: with_permit(__MODULE__, timeout_ms, fun)

  @doc "指定限流器时默认走交互车道，也可对默认限流器传入 lane 选项。"
  @spec with_permit(GenServer.server(), pos_integer(), (-> result)) ::
          result | {:error, :limiter_timeout}
        when result: var
  @spec with_permit(pos_integer(), (-> result), keyword()) :: result | {:error, :limiter_timeout}
        when result: var
  def with_permit(timeout_ms, fun, opts) when is_function(fun, 0),
    do: with_permit(__MODULE__, timeout_ms, fun, opts)

  def with_permit(server, timeout_ms, fun), do: with_permit(server, timeout_ms, fun, [])

  @doc "在指定限流器申请许可，lane 支持 :interactive（默认）与 :background。"
  @spec with_permit(GenServer.server(), pos_integer(), (-> result), keyword()) ::
          result | {:error, :limiter_timeout}
        when result: var
  def with_permit(server, timeout_ms, fun, opts)
      when is_integer(timeout_ms) and timeout_ms > 0 and is_function(fun, 0) do
    lane = Keyword.get(opts, :lane, :interactive)
    token = make_ref()

    case acquire(server, token, lane, timeout_ms) do
      :ok ->
        # 客户端 HTTP 超时断开不会立刻中止 Hindsight 侧已进入 ONNX/flashrank 线程池的推理；
        # 返回 {:error, :timeout} 时按冷却窗口延迟归还槽位，避免在 2 vCPU 主机上叠加出无限重试 CPU 活锁。
        try do
          result = fun.()

          if match?({:error, :timeout}, result) do
            GenServer.cast(server, {:release_cooldown, token})
          else
            GenServer.cast(server, {:release, token})
          end

          result
        rescue
          error ->
            GenServer.cast(server, {:release, token})
            reraise error, __STACKTRACE__
        catch
          kind, reason ->
            GenServer.cast(server, {:release, token})
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      :noproc ->
        fun.()

      {:error, :limiter_timeout} ->
        {:error, :limiter_timeout}
    end
  end

  @doc "只读观测总槽位、冷却及各车道在途与排队数量。"
  @spec observe(GenServer.server()) :: map()
  def observe(server \\ __MODULE__) do
    GenServer.call(server, :observe)
  end

  defp acquire(server, token, lane, timeout_ms) when lane in [:interactive, :background] do
    GenServer.call(server, {:acquire, token, lane}, timeout_ms)
  catch
    :exit, {:noproc, _} ->
      :noproc

    :exit, {:timeout, _} ->
      GenServer.cast(server, {:cancel, token})
      {:error, :limiter_timeout}
  end

  # ---- GenServer 回调 ----

  @impl true
  def init(opts) do
    max_inflight = Keyword.get(opts, :max_inflight, configured_max_inflight())

    timeout_cooldown_ms =
      Keyword.get(opts, :timeout_cooldown_ms, configured_timeout_cooldown_ms())

    {:ok,
     %__MODULE__{
       max_inflight: max(1, max_inflight),
       timeout_cooldown_ms: max(0, timeout_cooldown_ms)
     }}
  end

  @impl true
  def handle_call({:acquire, token, lane}, {pid, _} = from, state) do
    waiter = {token, from, Process.monitor(pid)}
    next = update_in(state.waiters[lane], &:queue.in(waiter, &1))
    {:noreply, drain_waiters(next)}
  end

  def handle_call(:observe, _from, state) do
    interactive = :queue.len(state.waiters.interactive)
    background = :queue.len(state.waiters.background)
    bg = background_inflight(state)

    {:reply,
     %{
       max_inflight: state.max_inflight,
       inflight: map_size(state.inflight),
       interactive_inflight: map_size(state.inflight) - bg,
       background_inflight: bg,
       cooldowns: map_size(state.cooldowns),
       queued: interactive + background,
       interactive_queued: interactive,
       background_queued: background
     }, state}
  end

  @impl true
  def handle_cast({:release, token}, state) do
    {:noreply, release_token(state, token)}
  end

  def handle_cast({:release_cooldown, token}, state) do
    {:noreply, release_token(state, token, state.timeout_cooldown_ms)}
  end

  def handle_cast({:cancel, token}, state) do
    state =
      case Map.has_key?(state.inflight, token) do
        true -> release_token(state, token)
        false -> drop_waiter(state, token)
      end

    {:noreply, state}
  end

  @impl true
  def handle_info({:cooldown_done, token}, state) do
    if Map.has_key?(state.cooldowns, token) do
      next = %{state | cooldowns: Map.delete(state.cooldowns, token)}
      {:noreply, drain_waiters(next)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Enum.find(state.inflight, fn {_token, {m, _}} -> m == mon end) do
      {token, _mon} ->
        {:noreply, release_token(state, token)}

      nil ->
        {:noreply, drop_waiter(state, mon)}
    end
  end

  # ---- 内部辅助 ----

  defp background_inflight(state) do
    Enum.count(state.inflight, fn {_, {_, lane}} -> lane == :background end)
  end

  defp release_token(state, token, cooldown \\ 0) do
    case Map.pop(state.inflight, token) do
      {nil, _} ->
        state

      {{mon, lane}, rest} ->
        Process.demonitor(mon, [:flush])

        if cooldown > 0 do
          Process.send_after(self(), {:cooldown_done, token}, cooldown)
          %{state | inflight: rest, cooldowns: Map.put(state.cooldowns, token, lane)}
        else
          drain_waiters(%{state | inflight: rest})
        end
    end
  end

  # 超时后远端推理可能尚未结束，冷却仍占原车道的配额。
  defp drain_waiters(state) do
    cond do
      map_size(state.inflight) + map_size(state.cooldowns) >= state.max_inflight ->
        state

      not :queue.is_empty(state.waiters.interactive) ->
        grant_next(state, :interactive)

      :queue.is_empty(state.waiters.background) ->
        state

      true ->
        cooling = Enum.count(state.cooldowns, fn {_, lane} -> lane == :background end)

        if background_inflight(state) + cooling < max(1, state.max_inflight - 1),
          do: grant_next(state, :background),
          else: state
    end
  end

  defp grant_next(state, lane) do
    {{:value, {token, {pid, _} = from, mon}}, rest} = :queue.out(state.waiters[lane])
    next = put_in(state.waiters[lane], rest)

    if Process.alive?(pid) do
      GenServer.reply(from, :ok)
      drain_waiters(put_in(next.inflight[token], {mon, lane}))
    else
      Process.demonitor(mon, [:flush])
      drain_waiters(next)
    end
  end

  defp drop_waiter(state, ref) do
    keep = fn {token, _, mon} ->
      if ref == token or ref == mon do
        Process.demonitor(mon, [:flush])
        false
      else
        true
      end
    end

    %{state | waiters: Map.new(state.waiters, fn {lane, q} -> {lane, :queue.filter(keep, q)} end)}
  end
end
