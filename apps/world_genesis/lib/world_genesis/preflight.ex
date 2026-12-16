defmodule WorldGenesis.Preflight do
  @moduledoc """
  创世清单离线预检器（Preflight Check）。

  在任何数据库写入或世界状态变更之前，按正交域一次性收集全部声明式不变量违规：
  1. Society：组织重名与上下级类型、外交端点存在性、32 m 主权分区 ID 唯一性与单元零重叠；
  2. Economy：执事唯一性、枢纽归属与边界、材质 ID 合法性与 `VOXIM_PRODUCTION_MATERIALS` 白名单、
     同枢纽买卖价差及跨枢纽无风险防套利检查；
  3. Residents：常驻居民重名、组织/公共行会匹配、创世物资白名单、队伍 slug 唯一性；
  4. WorldFeatures：保护区持有人合法性、地块键唯一性与文件存在性、服务锚点/NPC 服务绑定校验。
  """

  alias MmoContracts.VoxelMaterialCatalog
  alias WorldGenesis.Domains.{Economy, Residents, Society, WorldFeatures}
  alias WorldGenesis.Manifest

  @type issue :: %{code: atom(), path: String.t(), message: String.t()}

  @doc """
  执行完整静态预检；全部通过返回 `:ok`，否则返回 `{:error, issues}`。

  可选项：
  - `:production_materials` — `MapSet` 或整数列表；若提供则严格校验所有可交易材质均在白名单中；
  - `:known_materials` — 覆盖默认 `MmoContracts.VoxelMaterialCatalog` 材质集合（测试用）；
  - `:sekai_atlas_dir` — 绑定图集后须检查源声明及每份主权文件；未绑定时仅静态检查清单。
  - `:scene_bounds` — `%{scene_id => {{min_x, min_y, min_z}, {max_x, max_y, max_z}}}`。
  """
  @spec validate(Manifest.t(), keyword()) :: :ok | {:error, [issue()]}
  def validate(manifest, opts \\ []) when is_map(manifest) do
    known_materials = Keyword.get_lazy(opts, :known_materials, &catalog_material_ids/0)

    prod_materials =
      case Keyword.get(opts, :production_materials) do
        nil -> nil
        %MapSet{} = set -> set
        list when is_list(list) -> MapSet.new(list)
      end

    scene_bounds = Keyword.get(opts, :scene_bounds, %{})

    {org_map, issues} = Society.validate_orgs(manifest.orgs, [])
    issues = Society.validate_standings(manifest.standings, org_map, issues)
    issues = Society.validate_sovereignty_zones(manifest.sovereignty_zones, org_map, issues)
    {steward_keys, issues} = Economy.validate_stewards(manifest.stewards, org_map, issues)

    issues =
      Residents.validate_residents(
        manifest.residents,
        org_map,
        known_materials,
        prod_materials,
        issues
      )

    issues = WorldFeatures.validate_services(manifest, org_map, scene_bounds, issues)
    issues = Residents.validate_parties(manifest.parties, issues)

    issues =
      Economy.validate_hubs(
        manifest.hubs,
        org_map,
        steward_keys,
        known_materials,
        prod_materials,
        scene_bounds,
        issues
      )

    issues =
      WorldFeatures.validate(manifest.world_features, org_map, manifest.base_dir, issues)

    issues = validate_sekai_provenance(manifest, opts, issues)

    case Enum.reverse(issues) do
      [] -> :ok
      list -> {:error, list}
    end
  end

  defp validate_sekai_provenance(manifest, opts, issues) do
    atlas_dir =
      Keyword.get(opts, :sekai_atlas_dir) ||
        Application.get_env(:voxel_region, :sekai_atlas_dir)

    cond do
      # 未绑定图集时仅按 Manifest 执行离线结构检查。显式指定空目录须失败。
      is_nil(atlas_dir) ->
        issues

      is_nil(manifest.sekai_source) ->
        [
          %{code: :missing_sekai_source, path: "sekai_source", message: "绑定图集时创世清单必须声明 Sekai 源信息"}
          | issues
        ]

      true ->
        paths =
          Enum.map(manifest.sovereignty_hierarchies, fn %{file: file} ->
            if manifest.base_dir, do: Path.expand(file, manifest.base_dir), else: file
          end)

        case VoxelRegion.SekaiProvenance.verify_bundle(atlas_dir,
               genesis_source: manifest.sekai_source,
               sovereignty_paths: paths
             ) do
          :ok ->
            issues

          {:error, errs} when is_list(errs) ->
            Enum.reduce(errs, issues, fn err, acc ->
              [
                %{
                  code: err.code,
                  path: "sekai_source.#{err.artifact}",
                  message: err.message
                }
                | acc
              ]
            end)

          {:error, reason} ->
            [
              %{
                code: :sekai_atlas_unreadable,
                path: "sekai_source",
                message: "无法读取 Sekai 地形图集 #{atlas_dir}：#{inspect(reason)}"
              }
              | issues
            ]
        end
    end
  end

  defp catalog_material_ids do
    VoxelMaterialCatalog.table()
    |> Enum.map(& &1["id"])
    |> Enum.reject(&(&1 == 0))
    |> MapSet.new()
  end
end
