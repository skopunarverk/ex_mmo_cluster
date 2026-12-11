defmodule VoxelRegion.CityPlan.Cli do
  @moduledoc """
  分类：全局系统功能（城市总规 Linux 作者离线 CLI 入口，供运维脚本与 Voxim 沙盘统一调用）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §8 P2。
  不自造第二套校验或编译逻辑，直接复用 `MmoContracts.CityPlan` 与 `VoxelRegion.CityPlan.Compiler`。

  子命令：
  - `validate <plan.json>` — 单次信任边界校验并打印摘要 JSON；
  - `bulk-fill <plan.json> --prefab-dir <dir> --rules <rules.json> [--required] --out <filled.json>` —
    按显式分区规则一次性为未绑定白模填充普通 `placements[]`（不覆盖既有手工选型）；
  - `compile <plan.json> [--flat-y <int>] [--flat-mat <int>] [--site-vxpl <path>] [--prefab-dir <dir>] [--out <summary.json>]` —
    在给定基面执行确定性编译并输出诊断/土方/耗时基线 JSON；
  - `export-vxpl <plan.json> --out <city.vxpl> [--site-vxpl <path> | --flat-y <int>] [--prefab-dir <dir>]` —
    在隔离作者 World 落地编译产物并导出标准 `"VXPL"` 包，返回耗时与包体积基线；
  - `export-override <orig.json> <edited.json> --out <override.json>` —
    对比前后两版总规，经 `GeoAnchor` 反变换导出未量化 `CityLocalOverride` v1 回写补丁。
  """

  alias MmoContracts.CityPlan
  alias MmoContracts.CityPlan.LocalOverride
  alias VoxelRegion.CityPlan.{Author, BulkFill, Compiler}
  alias VoxelRegion.{ParcelCodec, Prefab, World}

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

  def run(["bulk-fill", path | rest]) do
    opts = parse_opts(rest, %{prefab_dir: nil, rules: nil, out: nil, required: false})

    with true <- is_binary(opts.prefab_dir) or {:error, :missing_prefab_dir},
         true <- is_binary(opts.rules) or {:error, :missing_rules},
         {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json),
         {:ok, rules_json} <- File.read(opts.rules),
         {:ok, rules} <- Jason.decode(rules_json),
         catalog = load_catalog(opts.prefab_dir),
         {:ok, filled, fill_summary} <-
           BulkFill.fill(plan, catalog, rules, required: opts.required),
         {:ok, out_json} <- CityPlan.to_json(filled) do
      if is_binary(opts.out) do
        File.write!(opts.out, out_json)
      end

      {:ok, Map.merge(%{status: "ok", plan_id: filled.plan_id}, fill_summary)}
    end
  end

  def run(["compile", path | rest]) do
    opts = parse_opts(rest, %{flat_y: 0, flat_mat: 11, site_vxpl: nil, prefab_dir: nil, out: nil})
    t0 = System.monotonic_time(:millisecond)

    with {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json),
         {:ok, site} <- load_site(plan.bounds_macro_xyz, opts),
         catalog = load_catalog(opts.prefab_dir),
         t_compile0 = System.monotonic_time(:millisecond),
         {:ok, compiled} <- Compiler.compile(plan, site, catalog) do
      now = System.monotonic_time(:millisecond)

      summary = %{
        status: "ok",
        plan_id: compiled.plan_id,
        source_seq: compiled.source_seq,
        edits_count: length(compiled.edits),
        prefabs_count: length(compiled.prefabs),
        earthwork_summary: compiled.earthwork_summary,
        skipped_optional: compiled.diagnostics.skipped_optional,
        compile_ms: now - t_compile0,
        total_ms: now - t0
      }

      if is_binary(opts.out) do
        File.write!(opts.out, Jason.encode!(summary, pretty: true))
      end

      {:ok, summary}
    end
  end

  def run(["export-vxpl", path | rest]) do
    opts = parse_opts(rest, %{out: nil, world: World})

    with true <- is_binary(opts.out) or {:error, :missing_out},
         {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json) do
      Author.export_plan_to_vxpl_file(opts.world, plan, opts.out)
    end
  end

  def run(["export-override", orig_path, edited_path | rest]) do
    opts = parse_opts(rest, %{out: nil})

    with {:ok, orig_json} <- File.read(orig_path),
         {:ok, orig_plan} <- CityPlan.from_json(orig_json),
         {:ok, edited_json} <- File.read(edited_path),
         {:ok, edited_plan} <- CityPlan.from_json(edited_json),
         changes = diff_plan_changes(orig_plan, edited_plan),
         {:ok, override} <- LocalOverride.from_plan_changes(edited_plan, changes),
         {:ok, out_json} <- LocalOverride.to_json(override) do
      if is_binary(opts.out) do
        File.write!(opts.out, out_json)
      end

      {:ok,
       %{
         status: "ok",
         settlement_id: override.sekai_settlement_id,
         gate_overrides: length(override.gate_overrides),
         district_renames: length(override.district_renames),
         city_name_zh: override.city_name_zh
       }}
    end
  end

  def run(_), do: {:error, :usage}

  defp diff_plan_changes(%CityPlan{} = orig, %CityPlan{} = edited) do
    city_name_zh = if edited.display_name != orig.display_name, do: edited.display_name, else: nil

    orig_gates =
      orig.networks.nodes
      |> Enum.filter(&(&1.kind == "gate"))
      |> Enum.with_index()
      |> Map.new(fn {n, idx} -> {n.id, {idx, n}} end)

    gate_overrides =
      edited.networks.nodes
      |> Enum.filter(&(&1.kind == "gate"))
      |> Enum.flat_map(fn n ->
        case Map.get(orig_gates, n.id) do
          {idx, old} when old.pos_xz != n.pos_xz or old.label_zh != n.label_zh ->
            [%{gate_index: idx, node_id: n.id, angle_rad: 0.0, name_zh: n.label_zh}]

          _ ->
            []
        end
      end)

    orig_districts =
      orig.districts
      |> Enum.with_index()
      |> Map.new(fn {d, idx} -> {d.id, {idx, d}} end)

    district_renames =
      edited.districts
      |> Enum.flat_map(fn d ->
        case Map.get(orig_districts, d.id) do
          {idx, old} when old.name_zh != d.name_zh ->
            [%{district_index: idx, name_zh: d.name_zh}]

          _ ->
            []
        end
      end)

    %{
      city_name_zh: city_name_zh,
      gate_overrides: gate_overrides,
      district_renames: district_renames
    }
  end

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

  defp parse_opts(["--rules", p | rest], acc),
    do: parse_opts(rest, %{acc | rules: p})

  defp parse_opts(["--required" | rest], acc),
    do: parse_opts(rest, %{acc | required: true})

  defp parse_opts([_ | rest], acc), do: parse_opts(rest, acc)
end
