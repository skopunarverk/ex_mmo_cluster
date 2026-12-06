defmodule NpcServer.MindCore.MemoryLimiter do
  @moduledoc """
  全局系统功能：节点级 Hindsight 并发限流信号量（护住 2048m 同机 Hindsight 容器，避免多 NPC 多路召回叠加打满 ONNX 槽位）。

  设计不变量（遵循系统正交与自维护不变量）：
  - 唯一持有许可计数、在途调用者监视器与 FIFO 等待队列；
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
            cooldowns: MapSet.new(),
            waiters: :queue.new()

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

  - 正常获取到许可后执行 `fun.()`，无论正常返回或异常抛出均在 `after` 中归还许可；
  - 等待许可超过 `timeout_ms` 返回 `{:error, :limiter_timeout}` 并通知限流器取消排队；
  - 限流器进程未启动（`:noproc`）时直接执行 `fun.()`（离线单测兼容）。
  """
  @spec with_permit(GenServer.server(), pos_integer(), (-> result)) ::
          result | {:error, :limiter_timeout}
        when result: var
  def with_permit(server \\ __MODULE__, timeout_ms, fun)
      when is_integer(timeout_ms) and timeout_ms > 0 and is_function(fun, 0) do
    token = make_ref()

    case acquire(server, token, timeout_ms) do
      :ok ->
        # 客户端 HTTP 超时断开不会立刻中止 Hindsight 侧已进入 ONNX/flashrank 线程池的推理；
        # 返回 {:error, :timeout} 时按冷却窗口延迟归还槽位，避免在 2 vCPU 主机上叠加出无限重试 CPU 活锁。
        release_kind = :release

        try do
          result = fun.()

          if match?({:error, :timeout}, result) do
            GenServer.cast(server, {:release_cooldown, token})
          else
            GenServer.cast(server, {release_kind, token})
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

  @doc "只读观测快照（`max_inflight`、`inflight`、`queued`）。"
  @spec observe(GenServer.server()) :: map()
  def observe(server \\ __MODULE__) do
    GenServer.call(server, :observe)
  end

  defp acquire(server, token, timeout_ms) do
    GenServer.call(server, {:acquire, token}, timeout_ms)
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
  def handle_call({:acquire, token}, {pid, _} = from, state) do
    if busy_slots(state) < state.max_inflight do
      {:reply, :ok, grant(state, token, pid)}
    else
      mon = Process.monitor(pid)
      waiter = %{token: token, from: from, pid: pid, mon: mon}
      {:noreply, %{state | waiters: :queue.in(waiter, state.waiters)}}
    end
  end

  def handle_call(:observe, _from, state) do
    {:reply,
     %{
       max_inflight: state.max_inflight,
       inflight: map_size(state.inflight),
       cooldowns: MapSet.size(state.cooldowns),
       queued: :queue.len(state.waiters)
     }, state}
  end

  @impl true
  def handle_cast({:release, token}, state) do
    {:noreply, release_token(state, token)}
  end

  def handle_cast({:release_cooldown, token}, state) do
    {:noreply, release_token_with_cooldown(state, token)}
  end

  def handle_cast({:cancel, token}, state) do
    state =
      case Map.has_key?(state.inflight, token) do
        true -> release_token(state, token)
        false -> drop_waiter_by_token(state, token)
      end

    {:noreply, state}
  end

  @impl true
  def handle_info({:cooldown_done, token}, state) do
    if MapSet.member?(state.cooldowns, token) do
      next = %{state | cooldowns: MapSet.delete(state.cooldowns, token)}
      {:noreply, drain_waiters(next)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Enum.find(state.inflight, fn {_token, m} -> m == mon end) do
      {token, _mon} ->
        {:noreply, release_token(state, token)}

      nil ->
        {:noreply, drop_waiter_by_mon(state, mon)}
    end
  end

  # ---- 内部辅助 ----

  defp busy_slots(state), do: map_size(state.inflight) + MapSet.size(state.cooldowns)

  defp grant(state, token, pid) do
    mon = Process.monitor(pid)
    %{state | inflight: Map.put(state.inflight, token, mon)}
  end

  defp release_token(state, token) do
    case Map.pop(state.inflight, token) do
      {nil, _} ->
        state

      {mon, rest} ->
        Process.demonitor(mon, [:flush])
        drain_waiters(%{state | inflight: rest})
    end
  end

  defp release_token_with_cooldown(%{timeout_cooldown_ms: 0} = state, token),
    do: release_token(state, token)

  defp release_token_with_cooldown(state, token) do
    case Map.pop(state.inflight, token) do
      {nil, _} ->
        state

      {mon, rest} ->
        Process.demonitor(mon, [:flush])
        Process.send_after(self(), {:cooldown_done, token}, state.timeout_cooldown_ms)
        %{state | inflight: rest, cooldowns: MapSet.put(state.cooldowns, token)}
    end
  end

  defp drain_waiters(state) do
    if busy_slots(state) >= state.max_inflight do
      state
    else
      case :queue.out(state.waiters) do
        {:empty, _} ->
          state

        {{:value, %{token: token, from: from, pid: pid, mon: mon}}, rest} ->
          Process.demonitor(mon, [:flush])
          next = %{state | waiters: rest}

          if Process.alive?(pid) do
            GenServer.reply(from, :ok)
            next |> grant(token, pid) |> drain_waiters()
          else
            drain_waiters(next)
          end
      end
    end
  end

  defp drop_waiter_by_token(state, token) do
    list =
      state.waiters
      |> :queue.to_list()
      |> Enum.reject(fn w ->
        if w.token == token do
          Process.demonitor(w.mon, [:flush])
          true
        else
          false
        end
      end)

    %{state | waiters: :queue.from_list(list)}
  end

  defp drop_waiter_by_mon(state, mon) do
    list =
      state.waiters
      |> :queue.to_list()
      |> Enum.reject(&(&1.mon == mon))

    %{state | waiters: :queue.from_list(list)}
  end
end
