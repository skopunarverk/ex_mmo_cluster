defmodule VoxelRegion.ServeGate do
  @moduledoc """
  全局系统功能：限制离进程区域解码与编码的最大并发度，防止 HTTP 区域流式洪峰在低核宿主（如 2 vCPU）上
  打满 BEAM 调度器并饿死 `VoxelRegion.World`、移动与施法路径。

  自维护不变量：为每个在途持有者建立 `Process.monitor/1`，调用进程异常退出时立即释放名额并唤醒队列头。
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
    {:ok, %{limit: max(1, limit), holders: %{}, waiters: :queue.new()}}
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

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Enum.find(state.holders, fn {_token, m} -> m == mon end) do
      nil ->
        {:noreply, state}

      {token, _} ->
        {:noreply, dispatch(%{state | holders: Map.delete(state.holders, token)})}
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
