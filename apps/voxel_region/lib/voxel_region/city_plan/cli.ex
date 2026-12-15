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
  - `export-vxpl <plan.json> --out <city.vxpl> [--site-vxpl <path> | --flat-y <int> --flat-mat <int>] [--prefab-dir <dir>]` —
    在隔离作者 World 落地编译产物并导出标准 `"VXPL"` 包，返回耗时与包体积基线；
  - `export-override <orig.json> <edited.json> --out <override.json>` —
    对比前后两版总规，经 `GeoAnchor` 反变换导出未量化 `CityLocalOverride` v1 回写补丁。
  """

  alias MmoContracts.CityPlan
  alias MmoContracts.CityPlan.LocalOverride
  alias VoxelRegion.CityPlan.{Author, BulkFill, Compiler}
  alias VoxelRegion.{ParcelCodec, Prefab}

  @site_opts %{flat_y: 0, flat_mat: 11, site_vxpl: nil, prefab_dir: nil, out: nil}

  @doc "执行命令行参数，返回 `{:ok, summary_map}` 或 `{:error, reason}`。"
  @spec run([String.t()]) :: {:ok, map()} | {:error, term()}
  def run(["validate", path | rest]) do
    with {:ok, _} <- parse_opts(rest, %{}),
         {:ok, json} <- File.read(path),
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
    with {:ok, opts} <-
           parse_opts(rest, %{prefab_dir: nil, rules: nil, out: nil, required: false}),
         true <- is_binary(opts.prefab_dir) or {:error, :missing_prefab_dir},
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
    t0 = System.monotonic_time(:millisecond)

    with {:ok, opts} <- parse_opts(rest, @site_opts),
         {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json),
         {:ok, parcel} <- load_site(plan.bounds_macro_xyz, opts),
         site = Compiler.site_from_parcel(parcel),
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
    with {:ok, opts} <- parse_opts(rest, @site_opts),
         true <- is_binary(opts.out) or {:error, :missing_out},
         {:ok, json} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(json),
         {:ok, parcel} <- load_site(plan.bounds_macro_xyz, opts) do
      Author.export_offline(plan, parcel, opts)
    end
  end

  def run(["export-override", orig_path, edited_path | rest]) do
    with {:ok, opts} <- parse_opts(rest, %{out: nil}),
         {:ok, orig_json} <- File.read(orig_path),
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

  defp load_site(_bounds, %{site_vxpl: path}) when is_binary(path),
    do: ParcelCodec.read_file(path)

  defp load_site({{x0, y0, z0}, {x1, y1, z1}} = box, %{flat_y: fy, flat_mat: mat}) do
    cells =
      for x <- x0..(x1 - 1), z <- z0..(z1 - 1), y <- y0..(y1 - 1), into: %{} do
        {{x, y, z}, if(y <= fy, do: {mat, <<>>}, else: {0, <<>>})}
      end

    {:ok, %{seq: 0, box: box, cells: cells}}
  end

  defp load_catalog(nil), do: %{}
  defp load_catalog(dir), do: Prefab.load(dir)

  # 各命令的默认值同时声明允许的选项。先检查显式传入的键，再补默认值。
  defp parse_opts(args, defaults) do
    allowed =
      Map.new(defaults, fn {key, _} ->
        {"--" <> String.replace(Atom.to_string(key), "_", "-"), key}
      end)

    with {:ok, given} <- collect_opts(args, allowed, %{}) do
      if Map.has_key?(given, :site_vxpl) and
           (Map.has_key?(given, :flat_y) or Map.has_key?(given, :flat_mat)) do
        {:error, :conflicting_site_options}
      else
        {:ok, Map.merge(defaults, given)}
      end
    end
  end

  defp collect_opts([], _, given), do: {:ok, given}

  defp collect_opts([flag | args], allowed, given) do
    key = allowed[flag]

    cond do
      is_nil(key) ->
        {:error, {:unknown_option, flag}}

      Map.has_key?(given, key) ->
        {:error, {:duplicate_option, flag}}

      key == :required ->
        collect_opts(args, allowed, Map.put(given, key, true))

      args == [] or hd(args) == "" or String.starts_with?(hd(args), "--") ->
        {:error, {:missing_option_value, flag}}

      true ->
        [value | rest] = args

        with {:ok, parsed} <- option_value(key, value, flag) do
          collect_opts(rest, allowed, Map.put(given, key, parsed))
        end
    end
  end

  defp option_value(key, value, flag) when key in [:flat_y, :flat_mat] do
    case Integer.parse(value) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:invalid_option_value, flag, value}}
    end
  end

  defp option_value(_, value, _), do: {:ok, value}
end
