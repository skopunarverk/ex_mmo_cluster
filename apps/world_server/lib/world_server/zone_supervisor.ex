defmodule WorldServer.ZoneSupervisor do
  @moduledoc """
  水平扩展 Zone 同节点共置监督树（决策稿 D2）：以 `:rest_for_one` 策略共置单个分区的
  `VoxelRegion.World`（子树 A，体素权威 / `WorldShard`）与 `SceneServer.Movement.Scene`（子树 B，60 Hz 运动/AOI）。

  故障隔离不变量：
  - **Scene 崩溃不波及 World**：仅重启 `Scene` 及其下属 `Player` 池，本 Zone 体素真值与页缓存进程 PID 保持不变；
  - **World 崩溃连带重建 Scene**：`:rest_for_one` 自动终止并重建依赖其本机碰撞源与事务序号的 `Scene`，
    消除跨进程悬挂状态，彻底取代旧的 `VoxelRegion.Replica` 只读中间层。
  """

  use Supervisor

  @doc """
  启动单 Zone 共置监督树。

  必填选项：
  - `:zone_id`：分区标识（用于子进程稳定 `id` 与日志归属）；
  - `:world_name`：本 Zone `VoxelRegion.World` 的注册名（`Scene` 通过该名称同节点直连，支持 World 重启后自动重绑）；
  - `:world_opts`：传给 `VoxelRegion.World` 的启动参数（自动注入 `name: world_name`）；
  - `:scene_opts`：传给 `SceneServer.Movement.Scene` 的启动参数（自动注入 `world_ref: world_name, world_api: VoxelRegion.World`）。

  可选：
  - `:name`：本监督树注册名；
  - `:world_module` / `:scene_module`：仅供监督树故障隔离单测替换子进程实现，默认正式生产模块。
  """
  def start_link(opts) when is_list(opts) do
    Supervisor.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "查询本 Zone 监督树当前在线的 `{world_pid, scene_pid}`。"
  @spec children_pids(Supervisor.supervisor()) :: {pid() | nil, pid() | nil}
  def children_pids(sup) do
    children = Supervisor.which_children(sup)

    world =
      Enum.find_value(children, fn
        {{:zone_world, _}, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    scene =
      Enum.find_value(children, fn
        {{:zone_scene, _}, pid, _, _} when is_pid(pid) -> pid
        _ -> nil
      end)

    {world, scene}
  end

  @impl true
  def init(opts) do
    zone_id = Keyword.fetch!(opts, :zone_id)
    world_name = Keyword.fetch!(opts, :world_name)
    world_mod = Keyword.get(opts, :world_module, VoxelRegion.World)
    scene_mod = Keyword.get(opts, :scene_module, SceneServer.Movement.Scene)

    world_opts =
      opts
      |> Keyword.fetch!(:world_opts)
      |> Keyword.put(:name, world_name)

    scene_opts =
      opts
      |> Keyword.fetch!(:scene_opts)
      |> Keyword.put(:world_ref, world_name)
      |> Keyword.put(:world_api, VoxelRegion.World)

    children = [
      Supervisor.child_spec({world_mod, world_opts}, id: {:zone_world, zone_id}),
      Supervisor.child_spec({scene_mod, scene_opts}, id: {:zone_scene, zone_id})
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
