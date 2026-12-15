defmodule WorldGenesis.MixProject do
  use Mix.Project

  def project do
    [
      app: :world_genesis,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {WorldGenesis.Application, []}
    ]
  end

  # 单向依赖底层与业务 app；所有业务 app 对创世包格式零感知、绝不反向依赖本应用。
  # `world_server` 声明 `runtime: false`，保证编译期模块可见、而 Release 运行期可由
  # `world_genesis` 先于 `world_server` 完成创世落库（让 Sovereignty/Party/Market.Maintainer/FloatingIsland 启动即见完备世界）。
  defp deps do
    [
      {:mmo_contracts, in_umbrella: true},
      {:data_service, in_umbrella: true},
      {:voxel_region, in_umbrella: true},
      {:scene_server, in_umbrella: true},
      {:world_server, in_umbrella: true, runtime: false}
    ]
  end
end
