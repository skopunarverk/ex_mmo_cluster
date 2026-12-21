defmodule CharacterServer.Market.Maintainer do
  @moduledoc """
  全局系统功能（经济切片 E3 / 水平扩展 D1）：区域市场自维护守护进程。

  周期性执行两项时间性不变量维护（`AGENTS.md §2.1`）：
  1. 清扫到期挂单与到期合约（买单/合约退 Escrow、卖单/合约余货退待领交付箱）；
  2. 幂等补充各枢纽的 NPC 种子挂单与官方执事种子委托合约。
  """
  use GenServer
  require Logger

  @default_interval_ms 30_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "手动触发一轮到期清扫与 NPC 种子补单（测试与运维共用）。"
  def sweep_once(server \\ __MODULE__) do
    GenServer.call(server, :sweep_once)
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    auto? = Keyword.get(opts, :auto, true)
    if auto?, do: send(self(), :tick)
    {:ok, %{interval_ms: interval_ms, auto: auto?}}
  end

  @impl true
  def handle_call(:sweep_once, _from, state) do
    {:reply, do_sweep(), state}
  end

  @impl true
  def handle_info(:tick, state) do
    do_sweep()
    if state.auto, do: Process.send_after(self(), :tick, state.interval_ms)
    {:noreply, state}
  end

  defp do_sweep do
    if Process.whereis(DataService.Repo) do
      try do
        expired = DataService.Market.expire_due_orders()
        expired_contracts = DataService.Contracts.expire_due_contracts()
        :ok = CharacterServer.Market.seed_all_hubs()
        {:ok, %{expired: expired, expired_contracts: expired_contracts}}
      rescue
        err ->
          Logger.warning("market_maintainer_sweep_skipped reason=#{Exception.message(err)}")
          {:error, :repo_unavailable}
      end
    else
      {:ok, %{expired: 0, skipped: :no_repo}}
    end
  end
end
