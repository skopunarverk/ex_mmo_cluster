defmodule VoxelRegion.CityPlan.Cli do
  @moduledoc """
  分类：全局系统功能（城市总规 Linux 作者离线 CLI 入口，供运维脚本与 Voxim 沙盘统一调用）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §8 P2。
  不自造第二套校验或编译逻辑，直接复用 `MmoContracts.CityPlan` 与 `VoxelRegion.CityPlan.Compiler`。

  子命令：
  - `validate <plan.json>` — 单次信任边界校验并打印摘要 JSON；
  - `compile <plan.json> [--flat-y <int>] [--flat-mat <int>] [--out <summary.json>]` —
    在给定基面（默认平地基面或已有 `.vxparcel` 切点 `--site-vxpl <path>`）执行确定性编译并输出诊断/土方/统计 JSON。
  """

  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.Compiler
  alias VoxelRegion.{ParcelCodec, Prefab}

  @doc "执行命令行参数，返回 `{:ok, summary_map}` 或 `{:error, reason}`。"
  @spec run([String.t()]) :: {:ok, map()} | {:error, term()}
  def run(["validate", path]) do
    with {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json) do
      {:ok,
       %{
         status: "ok",
         plan_id: plan.plan_id,
         display_name: plan.display_name,
         target_frame: plan.geo_anchor.target_frame,
         phases: length(plan.phases),
         earthworks: length(plan.earthworks),
         nodes: length(plan.networks.nodes),
         road_edges: length(plan.networks.road_edges),
         linear_chains: length(plan.networks.linear_chains),
         districts: length(plan.districts),
         lots: length(plan.lots),
         massings: length(plan.massings),
         placements: length(plan.placements)
       }}
    end
  end

  def run(["compile", path | rest]) do
    opts = parse_opts(rest, %{flat_y: 0, flat_mat: 11, site_vxpl: nil, prefab_dir: nil, out: nil})

    with {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json),
         {:ok, site} <- load_site(plan.bounds_macro_xyz, opts),
         catalog = load_catalog(opts.prefab_dir),
         {:ok, compiled} <- Compiler.compile(plan, site, catalog) do
      summary = %{
        status: "ok",
        plan_id: compiled.plan_id,
        source_seq: compiled.source_seq,
        edits_count: length(compiled.edits),
        prefabs_count: length(compiled.prefabs),
        earthwork_summary: compiled.earthwork_summary,
        skipped_optional: compiled.diagnostics.skipped_optional
      }

      if is_binary(opts.out) do
        File.write!(opts.out, Jason.encode!(summary, pretty: true))
      end

      {:ok, summary}
    end
  end

  def run(_), do: {:error, :usage}

  defp load_site(_bounds, %{site_vxpl: path}) when is_binary(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, parcel} <- ParcelCodec.decode(bytes) do
      {:ok, Compiler.site_from_parcel(parcel)}
    end
  end

  defp load_site({{x0, y0, z0}, {x1, y1, z1}} = box, %{flat_y: fy, flat_mat: mat}) do
    cells =
      for x <- x0..(x1 - 1), z <- z0..(z1 - 1), y <- y0..(y1 - 1), into: %{} do
        {{x, y, z}, if(y <= fy, do: {mat, <<>>}, else: {0, <<>>})}
      end

    {:ok, Compiler.site_from_parcel(%{seq: 0, box: box, cells: cells})}
  end

  defp load_catalog(nil), do: %{}
  defp load_catalog(dir), do: Prefab.load(dir)

  defp parse_opts([], acc), do: acc

  defp parse_opts(["--flat-y", v | rest], acc),
    do: parse_opts(rest, %{acc | flat_y: String.to_integer(v)})

  defp parse_opts(["--flat-mat", v | rest], acc),
    do: parse_opts(rest, %{acc | flat_mat: String.to_integer(v)})

  defp parse_opts(["--site-vxpl", p | rest], acc),
    do: parse_opts(rest, %{acc | site_vxpl: p})

  defp parse_opts(["--prefab-dir", p | rest], acc),
    do: parse_opts(rest, %{acc | prefab_dir: p})

  defp parse_opts(["--out", p | rest], acc),
    do: parse_opts(rest, %{acc | out: p})

  defp parse_opts([_ | rest], acc), do: parse_opts(rest, acc)
end
