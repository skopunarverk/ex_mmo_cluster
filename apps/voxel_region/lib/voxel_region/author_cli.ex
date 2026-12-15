defmodule VoxelRegion.AuthorCli.CatalogPaths do
  @moduledoc "离线作者命令和隔离 World 共用的发布路径。部署配置优先于开发默认值。"

  @properties Path.expand("../../../../../Voxim/Content/Voxel/Properties", __DIR__)
  @coverage "d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199"

  @doc "材质属性目录。"
  def properties do
    Application.get_env(:voxel_region, :property_catalog_path) ||
      Path.join(@properties, "Playable/Published/#{@coverage}.json")
  end

  @doc "热环境发布值。"
  def thermal do
    Application.get_env(:voxel_region, :thermal_environment_path) ||
      Path.join(@properties, "thermal-environment.json")
  end
end

defmodule VoxelRegion.AuthorCli do
  @moduledoc """
  Linux 离线作者入口。只转换命令行和 JSON 表示，规则由各目录与编译器持有。
  创世预检由 umbrella 脚本注入。目录选项优先于部署配置，开发默认使用
  Voxim 的 DA_MaterialCoverageV1 发布版本与 DA_ThermalEnvironment 导出值。
  魔法文件只接受 ir_hex。报价按原地形成、全局环境计算，不代表在线施法许可。
  """

  alias MmoContracts.VoxelMaterialCatalog, as: Materials
  alias VoxelRegion.AuthorCli.CatalogPaths
  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  alias VoxelRegion.World.Catalogs

  @root Path.expand("../../../..", __DIR__)
  @schemas %{
    "city_plan" => "city-plan-v1",
    "genesis" => "genesis-v1",
    "prefab_ops" => "prefab-ops-v1",
    "magic_program" => "magic-program-v2"
  }

  @doc "执行离线作者命令，不打印或退出进程。"
  @spec run([String.t()]) :: {:ok, map()} | {:error, term()}
  def run(argv), do: execute(argv, nil)

  defp execute(argv, preflight) do
    case argv do
      ["genesis", "preflight", path] when is_function(preflight, 1) ->
        with {:ok, summary} <- preflight.(path), do: {:ok, Map.put(summary, :status, "ok")}

      _ ->
        dispatch(argv)
    end
  rescue
    error ->
      {:error,
       %{kind: "exception", type: inspect(error.__struct__), message: Exception.message(error)}}
  catch
    :exit, reason -> {:error, %{kind: "exit", message: Exception.format_exit(reason)}}
  end

  @doc "写出单条 JSON，失败以非零状态退出。脚本可指定独立输出文件和创世预检函数。"
  def main(argv, opts \\ []) do
    emit(execute(argv, opts[:preflight]), opts[:output])
  rescue
    error -> emit({:error, Exception.message(error)}, opts[:output])
  end

  defp emit({:error, reason}, output) do
    detail =
      if is_binary(reason) or is_list(reason) or match?(%{kind: _}, reason),
        do: reason,
        else: inspect(reason)

    emit({:ok, %{status: "error", reason: detail}}, output)
    System.halt(1)
  end

  defp emit({:ok, payload}, output) do
    json = Jason.encode!(payload)
    if output, do: File.write!(output, [json, "\n"]), else: IO.puts(json)
  end

  defp dispatch(["city-plan" | args]), do: VoxelRegion.CityPlan.Cli.run(args)

  defp dispatch(["schema", name]) do
    case @schemas[name] do
      nil ->
        {:error, {:unknown_schema, name}}

      stem ->
        read_json(Path.join(@root, "docs/30-reference/authoring/schemas/#{stem}.schema.json"))
    end
  end

  defp dispatch(["materials", "list" | args]) do
    with {:ok, opts} <- options(args, filter: :string, authorable_only: :boolean) do
      catalog = properties(opts)
      filter = String.downcase(Keyword.get(opts, :filter, ""))

      rows =
        for row <- Materials.table(),
            m = material(row, catalog),
            !opts[:authorable_only] or m.prefab_macro,
            Enum.any?([m.name, m.display_name], &String.contains?(String.downcase(&1), filter)),
            do: m

      {:ok, %{status: "ok", digest_hex: hex(catalog.digest), materials: rows}}
    end
  end

  defp dispatch(["materials", "show", value | args]) do
    with {:ok, opts} <- options(args, []),
         {id, ""} <- Integer.parse(value) do
      case Enum.find(Materials.table(), &(&1["id"] == id)) do
        nil ->
          {:error, {:unknown_material, id}}

        row ->
          catalog = properties(opts)
          view = Map.put(material(row, catalog), :properties, Map.fetch!(catalog.materials, id))
          {:ok, %{status: "ok", digest_hex: hex(catalog.digest), material: view}}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, {:invalid_material_id, value}}
    end
  end

  defp dispatch(["magic", "catalog" | args]) do
    with {:ok, opts} <- options(args, []) do
      catalog = magic(opts)

      # 发布目录只为预设提供独立显示名，符号沿用目录的规范名称（id）。
      symbols =
        for {_, s} <- Enum.sort(catalog.symbols) do
          %{
            id: s.id,
            name: s.id,
            index: s.index,
            category: s.section,
            phase: s.phase,
            in_program: s.in_program,
            params: Enum.map(s.params, &Map.from_struct/1),
            ranges_by_param: ranges(s.ranges_by_param)
          }
        end

      presets =
        for p <- catalog.presets do
          %{
            id: p.id,
            name: p.name,
            digest_hex: hex(:crypto.hash(:sha256, p.program)),
            ir_hex: hex(p.program),
            byte_length: byte_size(p.program)
          }
        end

      {:ok,
       %{
         status: "ok",
         digest_hex: hex(catalog.digest),
         version: catalog.version,
         symbols: symbols,
         presets: presets
       }}
    end
  end

  defp dispatch(["magic", "validate" | args]) do
    # 保留重复输入，让 input/2 拒绝歧义，防止后一个选项覆盖前一个。
    with {:ok, opts} <- options(args, hex: :keep, preset: :keep, file: :keep),
         catalog = magic(opts),
         {:ok, bytes} <- input(Keyword.delete(opts, :catalog), catalog),
         {:ok, program} <- Program.diagnose_ir(bytes, catalog),
         :ok <- quotable(program) do
      site = quote_site()
      quote = Cost.quote_structure(program, catalog, site)

      summary = %{
        kind: program.kind,
        byte_length: byte_size(bytes),
        groups: length(program.groups),
        action: program.action && program.action.id
      }

      case quote.rejects do
        [] ->
          {:ok,
           %{
             status: "ok",
             catalog_digest: hex(catalog.digest),
             valid: true,
             program_summary: summary,
             site: site,
             quote: quote
           }}

        rejects ->
          {:error, rejects}
      end
    end
  end

  defp dispatch(_), do: {:error, :usage}

  defp options(args, switches) do
    case OptionParser.parse(args, strict: [{:catalog, :string} | switches]) do
      {opts, [], []} -> {:ok, opts}
      _ -> {:error, {:invalid_options, args}}
    end
  end

  defp properties(opts) do
    Catalogs.load_properties(property_catalog_path: opts[:catalog] || CatalogPaths.properties())
  end

  defp material(%{"id" => id, "name" => name}, catalog) do
    p = Map.fetch!(catalog.materials, id)
    support = Materials.supports_attachments?(id)
    # Voxim VoxelMaterialPalette.h 的 MaterialCanAuthorPrefab 按粒度开放三种叶材。
    micro = support or name == "bamboo_leaves"

    %{
      id: id,
      name: name,
      display_name: p["display_name"],
      category: p["tags"],
      density_kg_m3: p["density_kg_m3"],
      supports_attachments: support,
      prefab_macro: micro or name in ["willow_leaves", "peach_leaves"],
      prefab_micro: micro,
      prefab_attachment: support,
      phase_transition_kelvin: p["phase_transition_kelvin"],
      ignition_kelvin: p["ignition_kelvin"],
      heat_resistance_kelvin: p["heat_resistance_kelvin"]
    }
  end

  defp magic(opts) do
    Catalog.load(
      opts[:catalog] || Application.get_env(:voxel_region, :magic_catalog_path) ||
        Catalog.published_path()
    )
  end

  # IR 允许目录放开多组，但当前 Cost 只能给动作或单组结构报价。
  defp quotable(%Program{groups: [_, _ | _]}), do: {:error, :multi_group_quote_unsupported}
  defp quotable(_), do: :ok

  # 依赖其他参数的槽区间在 Catalog 内为元组，JSON 发布格式为两元素数组。
  defp ranges({low, high}), do: [low, high]
  defp ranges(map), do: Map.new(map, fn {key, value} -> {key, ranges(value)} end)

  defp quote_site do
    %{config: config} =
      Catalogs.load_thermal_environment(thermal_environment_path: CatalogPaths.thermal())

    %{
      formation_distance_m: 0.0,
      ambient_k: config["ambient_kelvin"],
      exchange_w_per_m2_k: config["environment_w_per_m2_k"],
      emissivity: config["emissivity"]
    }
  end

  defp input([preset: id], catalog) do
    case Enum.find(catalog.presets, &(&1.id == id)) do
      nil -> {:error, {:unknown_preset, id}}
      preset -> {:ok, preset.program}
    end
  end

  defp input([file: path], catalog) do
    with {:ok, data} <- read_json(path) do
      case data do
        %{"ir_hex" => hex} when map_size(data) == 1 and is_binary(hex) ->
          input([hex: hex], catalog)

        _ ->
          {:error, :expected_ir_hex_object}
      end
    end
  end

  defp input([hex: value], _) do
    case Base.decode16(value, case: :mixed) do
      :error -> {:error, :invalid_hex}
      ok -> ok
    end
  end

  defp input(_, _), do: {:error, :expected_one_of_hex_preset_file}

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp read_json(path) do
    with {:ok, bytes} <- File.read(path), do: Jason.decode(bytes)
  end
end
