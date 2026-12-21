defmodule CharacterServer.MixProject do
  use Mix.Project

  def project do
    [
      app: :character_server,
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
      mod: {CharacterServer.Application, []}
    ]
  end

  # 严格场景无关：仅依赖纯契约 mmo_contracts 与持久化底座 data_service，
  # 零依赖 voxel_region、scene_server、world_server。
  defp deps do
    [
      {:mmo_contracts, in_umbrella: true},
      {:data_service, in_umbrella: true},
      {:jason, "~> 1.4"}
    ]
  end
end
