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
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # 世界装配依赖离线气候标定工具，不进入生产发布包。
  defp elixirc_paths(:prod), do: ["lib"]
  defp elixirc_paths(_), do: ["lib", "tools_lib"]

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
      {:character_server, in_umbrella: true},
      {:voxel_region, in_umbrella: true},
      {:scene_server, in_umbrella: true},
      {:world_server, in_umbrella: true, runtime: false}
    ]
  end
end
