defmodule CharacterServer.EquipmentNotifier do
  @moduledoc """
  场景无关的在线装备失效订阅表（ETS 读并发 + 进程监控自动清理）。

  无论玩家所在 `Scene` / `WorldShard` 为何，一旦 `character_server` 提交了装备变更、物品制作或
  跨区 P2P 物品交易导致的装备槽自动吊销，立即向该角色在线 `Gate` 进程发送
  `{:equipment_invalidated, cid}`，确保客户端与 `SceneServer.Movement.Player` 即时刷新。
  """
  use GenServer

  @table :character_equipment_subscribers

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "为角色登记在线 Gate 订阅者（幂等；同一角色换新连接时自动解绑旧监视器）。"
  @spec subscribe(pos_integer(), pid() | nil) :: :ok
  def subscribe(_cid, nil), do: :ok

  def subscribe(cid, gate) when is_integer(cid) and cid > 0 and is_pid(gate) do
    ensure_started()
    GenServer.call(__MODULE__, {:subscribe, cid, gate})
  end

  @doc "向指定角色集合的在线 Gate 发送 `{:equipment_invalidated, cid}`（无锁 ETS 读）。"
  @spec notify(Enumerable.t()) :: :ok
  def notify(cids) do
    if :ets.whereis(@table) != :undefined do
      cids
      |> Enum.uniq()
      |> Enum.each(fn cid ->
        case :ets.lookup(@table, cid) do
          [{^cid, gate, _ref}] when is_pid(gate) -> send(gate, {:equipment_invalidated, cid})
          _ -> :ok
        end
      end)
    end

    :ok
  end

  defp ensure_started do
    if Process.whereis(__MODULE__) == nil do
      case start_link(name: __MODULE__) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end

    :ok
  end

  @impl true
  def init(_opts) do
    table =
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
        tid -> tid
      end

    {:ok, %{table: table, monitors: %{}}}
  end

  @impl true
  def handle_call({:subscribe, cid, gate}, _from, state) do
    case :ets.lookup(state.table, cid) do
      [{^cid, ^gate, _ref}] ->
        {:reply, :ok, state}

      [{^cid, _old_gate, old_ref}] ->
        Process.demonitor(old_ref, [:flush])
        ref = Process.monitor(gate)
        :ets.insert(state.table, {cid, gate, ref})
        monitors = state.monitors |> Map.delete(old_ref) |> Map.put(ref, cid)
        {:reply, :ok, %{state | monitors: monitors}}

      [] ->
        ref = Process.monitor(gate)
        :ets.insert(state.table, {cid, gate, ref})
        {:reply, :ok, %{state | monitors: Map.put(state.monitors, ref, cid)}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {cid, monitors} ->
        case :ets.lookup(state.table, cid) do
          [{^cid, _gate, ^ref}] -> :ets.delete(state.table, cid)
          _ -> :ok
        end

        {:noreply, %{state | monitors: monitors}}
    end
  end
end
