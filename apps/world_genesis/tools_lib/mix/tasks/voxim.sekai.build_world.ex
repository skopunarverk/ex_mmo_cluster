defmodule Mix.Tasks.Voxim.Sekai.BuildWorld do
  use Mix.Task
  @shortdoc "将 Sekai 原始世界导出装配为可预检的部署包"
  @moduledoc """
  在 Linux 离线装配世界，无需数据库或运行中的集群。

      mix voxim.sekai.build_world RAW --out DEPLOY [--world-pack NAME]
        [--weather-years 20] [--prefab-dir DIR] [--skip-weather] [--skip-cities] [--skip-bridges]
  """
  @requirements ["compile"]
  @switches [
    out: :string,
    world_pack: :string,
    weather_years: :integer,
    prefab_dir: :string,
    skip_weather: :boolean,
    skip_cities: :boolean,
    skip_bridges: :boolean
  ]

  @doc "解析装配参数，成功打印 JSON 报告，失败以非零状态退出。"
  @impl Mix.Task
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: @switches)

    case {paths, Keyword.pop(opts, :out)} do
      {[raw], {out, options}} when is_binary(out) and out != "" ->
        case WorldGenesis.SekaiWorldBuilder.build(raw, out, options) do
          {:ok, report} -> Mix.shell().info(Jason.encode!(report, pretty: true))
          {:error, reason} -> Mix.raise("Sekai 世界装配失败 #{inspect(reason, pretty: true)}")
        end

      _ ->
        Mix.raise("用法 mix voxim.sekai.build_world <raw_bundle_dir> --out <deploy_dir>")
    end
  end
end
