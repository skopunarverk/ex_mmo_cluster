defmodule VoxelRegion.ServeGate do
  @moduledoc """
  全局系统功能：限制离进程区域解码与编码的最大并发度，并对同键在途重计算执行 singleflight 合并，
  防止多人并发冷请求在低核宿主（如 2 vCPU）上重复编码并打满 BEAM 调度器。

  自维护不变量：为每个信号量持有者与 singleflight 领跑者建立 `Process.monitor/1`；
  进程异常退出或被强杀时自动释放名额或将等待队头晋升为新领跑者，绝不泄漏名额或卡死等待者。
  未启动（如 `--no-start` 单元测试）时直接执行，零额外开销。
  """
  use GenServer

  @name __MODULE__

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "按当前配置的并发上限执行离进程重计算；未启动闸门进程时直接执行。"
  def run(gate \\ @name, fun) when is_function(fun, 0) do
    case resolve(gate) do
      nil ->
        fun.()

      pid ->
        token = GenServer.call(pid, :acquire, :infinity)

        try do
          fun.()
        after
          GenServer.cast(pid, {:release, token})
        end
    end
  end

  @doc """
  合并并发同键重计算（singleflight）：同键首位调用方成为领跑者执行 `fun`，其余在途调用方挂起复用同一结果。
  严格位于 `run/2` 外层调用（无嵌套持锁死锁）；领跑者异常退出时自动由首位存活等待者接棒。
  """
  def coalesce(gate \\ @name, key, fun) when is_function(fun, 0) do
    case resolve(gate) do
      nil ->
        fun.()

      pid ->
        case GenServer.call(pid, {:coalesce_enter, key}, :infinity) do
          {:lead, token} ->
            try do
              result = fun.()
              GenServer.cast(pid, {:coalesce_done, key, token, result})
              result
            catch
              kind, reason ->
                GenServer.cast(pid, {:coalesce_abort, key, token})
                :erlang.raise(kind, reason, __STACKTRACE__)
            end

          {:shared, result} ->
            result
        end
    end
  end

  @doc "默认离进程区域编解码并发度：保留一半调度器给实时游戏裁决与移动。"
  def default_limit do
    Application.get_env(
      :voxel_region,
      :serve_concurrency,
      max(1, min(div(System.schedulers_online(), 2), 4))
    )
  end

  defp resolve(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid, else: nil)
  defp resolve(name) when is_atom(name), do: Process.whereis(name)

  @impl true
  def init(opts) do
    limit = Keyword.get_lazy(opts, :limit, &default_limit/0)

    {:ok,
     %{
       limit: max(1, limit),
       holders: %{},
       waiters: :queue.new(),
       inflight: %{},
       inflight_mons: %{}
     }}
  end

  @impl true
  def handle_call(:acquire, {caller, _} = from, state) do
    if map_size(state.holders) < state.limit do
      {token, state} = grant(state, caller)
      {:reply, token, state}
    else
      {:noreply, %{state | waiters: :queue.in(from, state.waiters)}}
    end
  end

  def handle_call({:coalesce_enter, key}, {caller, _} = from, state) do
    case Map.get(state.inflight, key) do
      nil ->
        token = make_ref()
        mon = Process.monitor(caller)
        entry = %{token: token, mon: mon, waiters: :queue.new()}

        {:reply, {:lead, token},
         %{
           state
           | inflight: Map.put(state.inflight, key, entry),
             inflight_mons: Map.put(state.inflight_mons, mon, key)
         }}

      entry ->
        updated = %{entry | waiters: :queue.in(from, entry.waiters)}
        {:noreply, %{state | inflight: Map.put(state.inflight, key, updated)}}
    end
  end

  @impl true
  def handle_cast({:release, token}, state) do
    case Map.pop(state.holders, token) do
      {nil, _} ->
        {:noreply, state}

      {mon, holders} ->
        Process.demonitor(mon, [:flush])
        {:noreply, dispatch(%{state | holders: holders})}
    end
  end

  def handle_cast({:coalesce_done, key, token, result}, state) do
    case Map.get(state.inflight, key) do
      %{token: ^token, mon: mon, waiters: waiters} ->
        Process.demonitor(mon, [:flush])

        Enum.each(:queue.to_list(waiters), fn from ->
          GenServer.reply(from, {:shared, result})
        end)

        {:noreply,
         %{
           state
           | inflight: Map.delete(state.inflight, key),
             inflight_mons: Map.delete(state.inflight_mons, mon)
         }}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:coalesce_abort, key, token}, state) do
    case Map.get(state.inflight, key) do
      %{token: ^token, mon: mon, waiters: waiters} ->
        Process.demonitor(mon, [:flush])

        {:noreply,
         promote_inflight(
           %{state | inflight_mons: Map.delete(state.inflight_mons, mon)},
           key,
           waiters
         )}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Map.pop(state.inflight_mons, mon) do
      {nil, _} ->
        case Enum.find(state.holders, fn {_token, m} -> m == mon end) do
          nil ->
            {:noreply, state}

          {token, _} ->
            {:noreply, dispatch(%{state | holders: Map.delete(state.holders, token)})}
        end

      {key, inflight_mons} ->
        case Map.get(state.inflight, key) do
          %{mon: ^mon, waiters: waiters} ->
            {:noreply, promote_inflight(%{state | inflight_mons: inflight_mons}, key, waiters)}

          _ ->
            {:noreply, %{state | inflight_mons: inflight_mons}}
        end
    end
  end

  defp promote_inflight(state, key, waiters) do
    case :queue.out(waiters) do
      {:empty, _} ->
        %{state | inflight: Map.delete(state.inflight, key)}

      {{:value, {caller, _} = from}, rest} ->
        if Process.alive?(caller) do
          token = make_ref()
          mon = Process.monitor(caller)
          entry = %{token: token, mon: mon, waiters: rest}
          GenServer.reply(from, {:lead, token})

          %{
            state
            | inflight: Map.put(state.inflight, key, entry),
              inflight_mons: Map.put(state.inflight_mons, mon, key)
          }
        else
          promote_inflight(state, key, rest)
        end
    end
  end

  defp grant(state, caller) do
    token = make_ref()
    mon = Process.monitor(caller)
    {token, %{state | holders: Map.put(state.holders, token, mon)}}
  end

  defp dispatch(state) do
    if map_size(state.holders) >= state.limit do
      state
    else
      case :queue.out(state.waiters) do
        {:empty, _} ->
          state

        {{:value, {caller, _} = from}, rest} ->
          if Process.alive?(caller) do
            {token, state} = grant(%{state | waiters: rest}, caller)
            GenServer.reply(from, token)
            dispatch(state)
          else
            dispatch(%{state | waiters: rest})
          end
      end
    end
  end
end
