defmodule WorldGenesis.SekaiSkeleton do
  @moduledoc """
  分类：全局系统功能。从已打包的 Sekai `.vxatlas` v2 图集自动派生声明式创世清单骨架（`genesis.json`）。

  读取 `.vxatlas` 的地理配准元数据与 `.vxp` 空间放置分桶（聚落、山口、矿点），确定性生成可通过
  `WorldGenesis.preflight/2` 的创世骨架：
  - `sekai_source`：锁定源世界指纹与锚点/朝向/比例尺，供开服与预检强制同源校验；
  - `orgs`：按聚落所属政体（`polity_zh`）去重生成国家组织；
  - `sovereignty_hierarchies`：可选绑定同源 `sovereignty_hierarchy.json`；
  - `world_features.beacons` 默认空。须先在地形地块安放 beacon_anchor，再以微格坐标注册锚心石，禁止直接使用聚落或山口的米坐标；
  - `world_features.protection_regions`：为每个聚落压平台地生成官方保留体素保护区；
  - `world_features.parcels`：按调用方提供的地块清单（如城市/跨河桥梁 `.vxparcel`）挂入创世安装表。
  """

  alias VoxelRegion.SekaiAtlas

  @doc """
  从 `.vxatlas` 目录生成创世清单 Map（JSON 字符串键，可直接序列化或交由 `WorldGenesis.preflight/2` 校验）。

  可选项：
  - `:world_pack` — 创世包标识（默认 `atlas.atlas_id`）
  - `:world_id` — 主权世界 ID（默认 `"main"`）
  - `:sovereignty_hierarchy_file` — 关联的 `sovereignty_hierarchy.json` 相对/绝对路径
  - `:sovereignty_level` — 消费层级（`"outpost" | "territory" | "district" | "sector" | "region"`，默认 `"territory"`）
  - `:beacons` — 已安放锚心石的灯塔记录列表，core 为微格坐标
  - `:parcels` — 附加静态地块列表 `[%{"key" => ..., "path" => ..., "delta_m" => [dx, dy, dz]}]`
  """
  @spec generate(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def generate(atlas_dir, opts \\ []) when is_binary(atlas_dir) do
    with {:ok, atlas} <- SekaiAtlas.open(atlas_dir),
         :ok <- VoxelRegion.SekaiProvenance.require_fingerprint(atlas) do
      {min_x, max_x, min_z, max_z} = atlas_world_bounds(atlas)

      with {:ok, buckets} <-
             SekaiAtlas.fetch_placements_for_box(atlas, {min_x, max_x}, {min_z, max_z}) do
        settlements =
          buckets
          |> Enum.flat_map(&Map.get(&1, "settlements", []))
          |> Enum.uniq_by(& &1["id"])
          |> Enum.sort_by(& &1["id"])

        world_pack = Keyword.get(opts, :world_pack, atlas.atlas_id)
        world_id = Keyword.get(opts, :world_id, "main")
        sovereignty_file = Keyword.get(opts, :sovereignty_hierarchy_file)
        sovereignty_level = Keyword.get(opts, :sovereignty_level, "territory")
        parcels = Keyword.get(opts, :parcels, [])

        orgs = build_orgs(settlements)
        beacons = Keyword.get(opts, :beacons, [])
        protection_regions = build_protection_regions(settlements)

        hierarchies =
          if is_binary(sovereignty_file) and sovereignty_file != "" do
            [
              %{
                "world_id" => world_id,
                "file" => sovereignty_file,
                "level" => sovereignty_level
              }
            ]
          else
            []
          end

        manifest = %{
          "schema_version" => 1,
          "world_pack" => world_pack,
          "sekai_source" => %{
            "atlas_id" => atlas.atlas_id,
            "source_fingerprint_hex" => atlas.source_fingerprint_hex,
            "anchor_lat_deg" => atlas.anchor_lat_deg,
            "anchor_lon_deg" => atlas.anchor_lon_deg,
            "heading_deg" => atlas.heading_deg,
            "horizontal_scale" => atlas.horizontal_scale,
            "vertical_scale" => atlas.vertical_scale,
            "sea_level_m" => atlas.sea_level_m
          },
          "orgs" => orgs,
          "standings" => [],
          "sovereignty_hierarchies" => hierarchies,
          "sovereignty_zones" => [],
          "stewards" => [],
          "residents" => [],
          "parties" => [],
          "hubs" => [],
          "world_features" => %{
            "parcels" => parcels,
            "protection_regions" => protection_regions,
            "beacons" => beacons,
            "service_anchors" => []
          }
        }

        {:ok, manifest}
      end
    end
  end

  @doc "从 `.vxatlas` 生成创世骨架并原子写入 JSON 文件。"
  @spec generate_file(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def generate_file(atlas_dir, out_path, opts \\ [])
      when is_binary(atlas_dir) and is_binary(out_path) do
    with {:ok, manifest} <- generate(atlas_dir, opts) do
      File.mkdir_p!(Path.dirname(out_path))
      tmp = out_path <> ".tmp"
      File.write!(tmp, Jason.encode!(manifest, pretty: true))
      File.rename!(tmp, out_path)
      {:ok, manifest}
    end
  end

  # ---- 内部派生 ----

  defp atlas_world_bounds(%SekaiAtlas{} = atlas) do
    min_x = atlas.tile_min_x * atlas.tile_size_m
    max_x = (atlas.tile_max_x + 1) * atlas.tile_size_m
    min_z = atlas.tile_min_z * atlas.tile_size_m
    max_z = (atlas.tile_max_z + 1) * atlas.tile_size_m
    {min_x, max_x, min_z, max_z}
  end

  defp build_orgs(settlements) do
    settlements
    |> Enum.map(& &1["polity_zh"])
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&String.trim/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn polity ->
      %{
        "kind" => "nation",
        "name" => polity,
        "tax_rate_bps" => 500
      }
    end)
  end

  defp build_protection_regions(settlements) do
    Enum.map(settlements, fn s ->
      cx = round(s["x"] || 0.0)
      cz = round(s["z"] || 0.0)
      r = max(16, round(s["plateau_radius_m"] || 64.0))

      %{
        "holder" => "reserved",
        "min_xz" => [cx - r, cz - r],
        "max_xz" => [cx + r, cz + r]
      }
    end)
  end
end
