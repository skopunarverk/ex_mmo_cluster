defmodule WorldServer.Application do
  @moduledoc false

  use Application

  # 路由与跨 Scene 编排是纯函数（`WorldServer.Movement`）；配置了拓扑文件时由 `WorldServer.Topology` 启动全部 Scene。
  @impl true
  def start(_type, _args) do
    children =
      case Application.get_env(:world_server, :topology) do
        nil -> []
        path -> [{WorldServer.Topology, path}]
      end

    children =
      [
        {WorldServer.Session, name: WorldServer.Session},
        {DynamicSupervisor,
         strategy: :one_for_one, name: WorldServer.WorldInstanceSceneSupervisor},
        {WorldServer.WorldManager, name: WorldServer.WorldManager},
        {WorldServer.Party, name: WorldServer.Party},
        {WorldServer.CityProject, name: WorldServer.CityProject},
        WorldServer.Sovereignty.Supervisor,
        {WorldServer.Economy.Reconciler, name: WorldServer.Economy.Reconciler},
        {WorldServer.Market.Maintainer, name: WorldServer.Market.Maintainer}
      ] ++
        children ++
        WorldServer.FloatingIsland.Boot.child_specs()

    Supervisor.start_link(children, strategy: :one_for_one, name: WorldServer.Supervisor)
  end
end
