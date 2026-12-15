defmodule WorldServer.Genesis.Boot do
  @moduledoc """
  全局系统功能（World Genesis）：发布启动期同步创世门禁进程。

  当配置了 `:world_server, :genesis_path`（环境变量 `VOXIM_GENESIS_PATH`）时，在
  `WorldServer.Supervisor` 中位于 `WorldServer.Party` 之后、`WorldServer.Market.Maintainer` 与
  `WorldServer.FloatingIsland.Boot` 之前同步执行 `WorldServer.Genesis.bootstrap!/1`：
  - Preflight 校验失败或引导异常时立即阻断启动（fail-fast），绝不在残缺状态下开放 `GateServer` QUIC 流量；
  - 引导完成后保留最近一次结构化报告，供运维 CLI 随时只读检查。
  """

  use GenServer

  @doc "按 `:world_server, :genesis_path` 生成可选监督子进程规格；未配置返回空列表。"
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    case Application.get_env(:world_server, :genesis_path) do
      path when is_binary(path) and path != "" ->
        [{__MODULE__, [name: __MODULE__, path: path]}]

      _ ->
        []
    end
  end

  @doc "启动创世引导守护进程并在 `init/1` 同步完成创世收敛。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "只读获取本次启动执行的创世报告。"
  @spec last_report(GenServer.server()) :: {:ok, map()} | {:error, :not_running}
  def last_report(server \\ __MODULE__) do
    GenServer.call(server, :last_report)
  catch
    :exit, {:noproc, _} -> {:error, :not_running}
  end

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    report = WorldServer.Genesis.bootstrap!(path)
    {:ok, %{path: path, report: report}}
  end

  @impl true
  def handle_call(:last_report, _from, state) do
    {:reply, {:ok, state.report}, state}
  end
end
