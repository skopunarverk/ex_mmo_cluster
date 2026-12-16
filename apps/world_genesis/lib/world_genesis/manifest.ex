defmodule WorldGenesis.Manifest do
  @moduledoc """
  创世清单（World Genesis Manifest）声明式 Schema 编排解析器。

  本模块作为清单入口的单一解析门面，在信任边界完成顶层字段校验并将各正交段委托给
  `WorldGenesis.Domains.{Auth, Society, Economy, Residents, WorldFeatures}` 解析为不可变的
  类型化结构；所有字段兼容 JSON 字符串键与 Elixir 原子键（便于测试夹具构造）。
  """

  import WorldGenesis.ParseHelpers

  alias WorldGenesis.Domains.{Auth, Economy, Residents, Society, WorldFeatures}

  @schema_version 1

  @type t :: %{
          schema_version: pos_integer(),
          world_pack: String.t(),
          base_dir: String.t() | nil,
          sekai_source: map() | nil,
          auth: map() | nil,
          orgs: [map()],
          standings: [map()],
          sovereignty_hierarchies: [map()],
          sovereignty_zones: [map()],
          swallowed_sovereignty_zones: [{String.t(), pos_integer()}],
          stewards: [map()],
          residents: [map()],
          parties: [map()],
          hubs: [map()],
          world_features: map()
        }

  @doc "从 JSON 文件加载并解析创世清单，记录 `base_dir` 以支持相对地块与地理分区路径。"
  @spec load_file(String.t()) :: {:ok, t()} | {:error, term()}
  def load_file(path) when is_binary(path) do
    expanded = Path.expand(path)

    with {:ok, raw} <- File.read(expanded),
         {:ok, decoded} <- Jason.decode(raw),
         {:ok, manifest} <- parse(decoded, base_dir: Path.dirname(expanded)) do
      {:ok, manifest}
    else
      {:error, :enoent} -> {:error, {:genesis_file_not_found, expanded}}
      {:error, %Jason.DecodeError{} = err} -> {:error, {:invalid_json, Exception.message(err)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "解析内存中的清单 Map（同时支持 JSON 字符串键与原子键）。"
  @spec parse(map(), keyword()) :: {:ok, t()} | {:error, term()}
  def parse(raw, opts \\ [])

  def parse(raw, opts) when is_map(raw) do
    base_dir = Keyword.get(opts, :base_dir)
    schema_version = fetch(raw, "schema_version", :schema_version, @schema_version)
    world_pack = fetch(raw, "world_pack", :world_pack, nil)

    with :ok <- check_schema_version(schema_version),
         :ok <- check_non_empty_string(world_pack, :world_pack),
         {:ok, sekai_source} <- parse_sekai_source(fetch(raw, "sekai_source", :sekai_source, nil)),
         {:ok, auth} <- Auth.parse(fetch(raw, "auth", :auth, nil)),
         {:ok, orgs} <- Society.parse_orgs(fetch(raw, "orgs", :orgs, [])),
         {:ok, standings} <- Society.parse_standings(fetch(raw, "standings", :standings, [])),
         {:ok, sovereignty} <-
           Society.parse_sovereignty(
             fetch(raw, "sovereignty_hierarchies", :sovereignty_hierarchies, []),
             fetch(raw, "sovereignty_zones", :sovereignty_zones, []),
             base_dir
           ),
         {:ok, stewards} <- Economy.parse_stewards(fetch(raw, "stewards", :stewards, [])),
         {:ok, residents} <- Residents.parse_residents(fetch(raw, "residents", :residents, [])),
         {:ok, parties} <- Residents.parse_parties(fetch(raw, "parties", :parties, [])),
         {:ok, hubs} <- Economy.parse_hubs(fetch(raw, "hubs", :hubs, [])),
         {:ok, world_features} <-
           WorldFeatures.parse(fetch(raw, "world_features", :world_features, nil)) do
      {:ok,
       %{
         schema_version: schema_version,
         world_pack: String.trim(world_pack),
         base_dir: base_dir,
         sekai_source: sekai_source,
         auth: auth,
         orgs: orgs,
         standings: standings,
         sovereignty_hierarchies: sovereignty.hierarchies,
         sovereignty_zones: sovereignty.zones,
         swallowed_sovereignty_zones: sovereignty.swallowed,
         stewards: stewards,
         residents: residents,
         parties: parties,
         hubs: hubs,
         world_features: world_features
       }}
    end
  end

  def parse(_, _opts), do: {:error, {:invalid_manifest, :not_a_map}}

  @doc "读取已合并去重后的行政主权分区 32 m 单元坐标列表。"
  @spec zone_cells(map()) :: [{integer(), integer()}]
  def zone_cells(zone), do: Society.zone_cells(zone)

  defp check_schema_version(@schema_version), do: :ok
  defp check_schema_version(v), do: {:error, {:unsupported_schema_version, v}}

  defp check_non_empty_string(v, field) do
    if non_empty_string?(v), do: :ok, else: {:error, {:missing_or_invalid_field, field}}
  end

  defp parse_sekai_source(nil), do: {:ok, nil}

  defp parse_sekai_source(raw) when is_map(raw) do
    atlas_id = fetch(raw, "atlas_id", :atlas_id, nil)
    fp = fetch(raw, "source_fingerprint_hex", :source_fingerprint_hex, nil)

    if non_empty_string?(atlas_id) and non_empty_string?(fp) do
      {:ok,
       %{
         atlas_id: String.trim(atlas_id),
         source_fingerprint_hex: String.trim(fp) |> String.downcase(),
         anchor_lat_deg: fetch(raw, "anchor_lat_deg", :anchor_lat_deg, nil),
         anchor_lon_deg: fetch(raw, "anchor_lon_deg", :anchor_lon_deg, nil),
         heading_deg: fetch(raw, "heading_deg", :heading_deg, nil),
         horizontal_scale: fetch(raw, "horizontal_scale", :horizontal_scale, nil),
         vertical_scale: fetch(raw, "vertical_scale", :vertical_scale, nil),
         sea_level_m: fetch(raw, "sea_level_m", :sea_level_m, nil)
       }}
    else
      {:error, {:invalid_field, :sekai_source}}
    end
  end

  defp parse_sekai_source(_), do: {:error, {:invalid_field, :sekai_source}}
end
