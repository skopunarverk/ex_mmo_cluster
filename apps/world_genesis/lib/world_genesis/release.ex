defmodule WorldGenesis.Release do
  @moduledoc """
  全局系统功能（World Genesis）：上线与日常运维的统一 Release CLI 入口（与 `DataService.Release` 同范式）。

  常用命令（在 Linux 发布节点上执行）：
  - 上线前纯预检（不连数据库、不开游戏端口）：
    `bin/voxim_server eval 'WorldGenesis.Release.preflight!()'`
  - 线上热补/手工幂等收敛（如新增市集枢纽或委托合约后不重启生效）：
    `bin/voxim_server rpc 'WorldGenesis.Release.apply!()'`
  - 线上只读健康与零和账本审计：
    `bin/voxim_server rpc 'IO.inspect(WorldGenesis.Release.audit(), pretty: true)'`
  """

  alias WorldGenesis.Boot

  @doc """
  上线前干跑预检：加载并执行完整 Preflight 交叉校验（无数据库副作用）。

  未传 `path` 时自动读取 `:world_genesis, :genesis_path` 或环境变量 `VOXIM_GENESIS_PATH`。
  校验通过返回 `{:ok, summary}`，失败抛出带完整问题清单的异常（适合 CI / 部署前门禁）。
  """
  @spec preflight!(String.t() | nil, keyword()) :: map()
  def preflight!(path \\ nil, opts \\ []) do
    ensure_loaded!()
    target = resolve_path!(path)
    WorldGenesis.preflight!(target, opts)
  end

  @doc "返回 `{:ok, summary} | {:error, reason}` 形态的干跑预检。"
  @spec preflight(String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def preflight(path \\ nil, opts \\ []) do
    ensure_loaded!()

    case path || Boot.configured_path() do
      nil -> {:error, :missing_genesis_path}
      target -> WorldGenesis.preflight(target, opts)
    end
  end

  @doc "在已运行的发布节点上幂等执行创世收敛并返回结构化报告（失败抛错）。"
  @spec apply!(String.t() | nil, keyword()) :: map()
  def apply!(path \\ nil, opts \\ []) do
    ensure_loaded!()
    target = resolve_path!(path)
    WorldGenesis.apply!(target, opts)
  end

  @doc "只读输出全服初始数据就绪度与零和账本审计报告。"
  @spec audit(keyword()) :: map()
  def audit(opts \\ []) do
    ensure_loaded!()
    WorldGenesis.audit(opts)
  end

  defp resolve_path!(nil) do
    Boot.configured_path() ||
      raise "world_genesis_path_not_configured: 请设置 VOXIM_GENESIS_PATH 或显式传入创世包路径"
  end

  defp resolve_path!(path) when is_binary(path), do: path

  defp ensure_loaded! do
    Application.load(:mmo_contracts)
    Application.load(:world_genesis)
    :ok
  end
end
