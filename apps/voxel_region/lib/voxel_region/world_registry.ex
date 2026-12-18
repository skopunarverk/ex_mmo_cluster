defmodule VoxelRegion.WorldRegistry do
  @moduledoc """
  分类：全局系统功能。多 `VoxelRegion.World` 实例的统一注册与生命周期边界（F2）。

  - 默认主世界标识为 `"main"`，向后兼容既有具名进程 `VoxelRegion.World`；
  - 浮空岛等独立体素域（如 `"galaxia"`）通过唯一 `world_id` 注册在 OTP `Registry` 中，
    并在 `VoxelRegion.WorldSupervisor`（`DynamicSupervisor`）下独立运行，进程退出由 Registry 自动摘除（自维护活性）。
  """

  @registry VoxelRegion.WorldRegistry.Registry
  @supervisor VoxelRegion.WorldSupervisor
  @default_world_id "main"

  @doc "默认主世界 ID。"
  @spec default_world_id() :: String.t()
  def default_world_id, do: @default_world_id

  @doc "用于 `VoxelRegion.World.start_link/1` 的 `:via` 命名元组。"
  @spec via(String.t()) :: {:via, Registry, {module(), String.t()}}
  def via(world_id) when is_binary(world_id) and byte_size(world_id) > 0,
    do: {:via, Registry, {@registry, world_id}}

  @doc """
  按 `world_id` 查找在线的 `VoxelRegion.World` PID。
  对 `"main"` 同时兼容未走动态注册的传统具名 `VoxelRegion.World`。
  """
  @spec whereis(String.t()) :: pid() | nil
  def whereis(world_id) when is_binary(world_id) and byte_size(world_id) > 0 do
    case registry_lookup(world_id) do
      pid when is_pid(pid) ->
        pid

      nil when world_id == @default_world_id ->
        Process.whereis(VoxelRegion.World)

      nil ->
        nil
    end
  end

  def whereis(_), do: nil

  @doc "按 `world_id` 获取在线 World，不存在时显式返回 `{:error, :unknown_world}`。"
  @spec fetch(String.t()) :: {:ok, pid()} | {:error, :unknown_world}
  def fetch(world_id) when is_binary(world_id) and byte_size(world_id) > 0 do
    case whereis(world_id) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :unknown_world}
    end
  end

  def fetch(_), do: {:error, :unknown_world}

  @doc "列出全部在线 World 的 `%{world_id => pid}` 快照。"
  @spec list() :: %{String.t() => pid()}
  def list do
    registered =
      if Process.whereis(@registry) do
        @registry
        |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
        |> Map.new()
      else
        %{}
      end

    case Process.whereis(VoxelRegion.World) do
      pid when is_pid(pid) -> Map.put_new(registered, @default_world_id, pid)
      nil -> registered
    end
  end

  @doc """
  在 `VoxelRegion.WorldSupervisor` 下按指定 `world_id` 启动独立 `VoxelRegion.World`。
  `opts` 同 `VoxelRegion.World.start_link/1`（自动绑定 `name: via(world_id)`，且默认 `world_id: world_id`）。
  支持 `:restart` 覆盖子进程重启策略（默认 `:transient`；动态沙盒由 `WorldManager` 传入 `:temporary` 防止崩溃自重启与撕裂清理竞态）。
  """
  @spec start_world(String.t(), keyword()) :: DynamicSupervisor.on_start_child()
  def start_world(world_id, opts)
      when is_binary(world_id) and byte_size(world_id) > 0 and is_list(opts) do
    {restart, raw_opts} = Keyword.pop(opts, :restart, :transient)

    if restart not in [:permanent, :transient, :temporary] do
      {:error, {:invalid_restart, restart}}
    else
      child_opts =
        raw_opts
        |> Keyword.put(:name, via(world_id))
        |> Keyword.put_new(:world_id, world_id)

      spec = %{
        id: {:voxel_world, world_id},
        start: {VoxelRegion.World, :start_link, [child_opts]},
        restart: restart
      }

      DynamicSupervisor.start_child(@supervisor, spec)
    end
  end

  @doc "停止并摘除指定动态 World；未运行时返回 `{:error, :unknown_world}`。"
  @spec stop_world(String.t()) :: :ok | {:error, :unknown_world}
  def stop_world(world_id) when is_binary(world_id) and byte_size(world_id) > 0 do
    case registry_lookup(world_id) do
      pid when is_pid(pid) ->
        DynamicSupervisor.terminate_child(@supervisor, pid)

      nil ->
        {:error, :unknown_world}
    end
  end

  defp registry_lookup(world_id) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, world_id) do
        [{pid, _}] -> if Process.alive?(pid), do: pid, else: nil
        [] -> nil
      end
    else
      nil
    end
  end
end
