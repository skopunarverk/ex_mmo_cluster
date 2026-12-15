defmodule WorldGenesis.Boot do
  @moduledoc """
  全局系统功能（World Genesis）：发布启动期同步创世门禁进程。

  当配置了 `:world_genesis, :genesis_path`（兼容旧键 `:world_server, :genesis_path`）时，
  在 `init/1` 中同步执行 `WorldGenesis.apply!/1` 并在进程状态中保留最近一次结构化报告，
  供运维 CLI 只读查询。
  """

  use GenServer

  @doc "按运行配置生成可选监督子进程规格；未配置返回空列表。"
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    case configured_path() do
      path when is_binary(path) and path != "" ->
        [{__MODULE__, [name: __MODULE__, path: path]}]

      _ ->
        []
    end
  end

  @doc "读取已配置的创世包文件路径（优先 `:world_genesis, :genesis_path`）。"
  @spec configured_path() :: String.t() | nil
  def configured_path do
    case Application.get_env(:world_genesis, :genesis_path) ||
           Application.get_env(:world_server, :genesis_path) ||
           System.get_env("VOXIM_GENESIS_PATH") do
      raw when is_binary(raw) ->
        trimmed = String.trim(raw)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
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
    report = WorldGenesis.apply!(path)
    {:ok, %{path: path, report: report}}
  end

  @impl true
  def handle_call(:last_report, _from, state) do
    {:reply, {:ok, state.report}, state}
  end
end
