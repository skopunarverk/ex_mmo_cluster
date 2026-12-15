defmodule WorldGenesis.Domains.WorldFeatures do
  @moduledoc """
  创世正交域（WorldFeatures）：物理世界地标与边界——静态地块（`parcels`）、
  体素保护区（`protection_regions`，支持 `:reserved` / `{:guild, id}` / `{:order, id}`）、
  传送灯塔（`beacons`）与场景服务锚点（`service_anchors`）。
  """

  import WorldGenesis.ParseHelpers

  # ---- 解析 ----

  @doc "解析清单中的 `world_features` 物理世界特性段。"
  @spec parse(term()) :: {:ok, map()} | {:error, term()}
  def parse(nil),
    do: {:ok, %{parcels: [], protection_regions: [], beacons: [], service_anchors: []}}

  def parse(raw) when is_map(raw) do
    with {:ok, parcels} <-
           parse_list(fetch(raw, "parcels", :parcels, []), &parse_parcel/1, :parcels),
         {:ok, regions} <-
           parse_list(
             fetch(raw, "protection_regions", :protection_regions, []),
             &parse_protection_region/1,
             :protection_regions
           ),
         {:ok, beacons} <-
           parse_list(fetch(raw, "beacons", :beacons, []), &parse_beacon/1, :beacons),
         {:ok, service_anchors} <-
           parse_list(
             fetch(raw, "service_anchors", :service_anchors, []),
             &parse_service_anchor/1,
             :service_anchors
           ) do
      {:ok,
       %{
         parcels: parcels,
         protection_regions: regions,
         beacons: beacons,
         service_anchors: service_anchors
       }}
    end
  end

  def parse(_), do: {:error, {:invalid_field, :world_features}}

  # ---- 预检 ----

  @doc "校验保护区持有人类型、地块安装键唯一性与相对路径文件存在性。"
  @spec validate(map(), map(), String.t() | nil, [map()]) :: [map()]
  def validate(features, org_map, base_dir, errs) do
    errs =
      Enum.reduce(features.protection_regions, errs, fn region, acc ->
        case region.holder do
          {:guild_name, name} ->
            case Map.get(org_map, name) do
              %{kind: :guild} ->
                acc

              %{kind: other} ->
                [
                  issue(
                    :invalid_protection_holder_kind,
                    "world_features.protection_regions",
                    "公会保护区引用的 #{name} 类型为 #{other}，必须为 guild"
                  )
                  | acc
                ]

              nil ->
                [
                  issue(
                    :unknown_org_reference,
                    "world_features.protection_regions",
                    "保护区引用了未声明的公会 #{name}"
                  )
                  | acc
                ]
            end

          {:order_name, name} ->
            case Map.get(org_map, name) do
              %{kind: :order} ->
                acc

              %{kind: other} ->
                [
                  issue(
                    :invalid_protection_holder_kind,
                    "world_features.protection_regions",
                    "公共行会飞地引用的 #{name} 类型为 #{other}，必须为 order"
                  )
                  | acc
                ]

              nil ->
                [
                  issue(
                    :unknown_org_reference,
                    "world_features.protection_regions",
                    "公共行会飞地引用了未声明的行会 #{name}"
                  )
                  | acc
                ]
            end

          _ ->
            acc
        end
      end)

    {_, errs} =
      Enum.reduce(features.parcels, {MapSet.new(), errs}, fn parcel, {keys, acc} ->
        path = "world_features.parcels.#{parcel.key}"

        acc =
          if MapSet.member?(keys, parcel.key),
            do: [issue(:duplicate_parcel_key, path, "重复地块键：#{parcel.key}") | acc],
            else: acc

        acc =
          if is_binary(base_dir) do
            resolved = resolve_path(base_dir, parcel.path)

            if File.regular?(resolved),
              do: acc,
              else: [issue(:missing_parcel_file, path, "地块文件不存在：#{resolved}") | acc]
          else
            acc
          end

        {MapSet.put(keys, parcel.key), acc}
      end)

    errs
  end

  @doc "校验常驻 NPC 服务入口与物理服务锚点（仅在服务入口非空或服务目录模块就绪时执行）。"
  @spec validate_services(map(), map(), map(), [map()]) :: [map()]
  def validate_services(manifest, orgs, scene_bounds, issues) do
    anchors = Map.get(manifest.world_features, :service_anchors, [])

    npcs =
      for r <- manifest.residents,
          s <- Map.get(r, :services, []),
          do: {r.scene_id, {r.name, s.service_kind, s.target_id}, s}

    physical = for a <- anchors, do: {a.scene_id, "anchor:" <> a.id, a}
    entries = npcs ++ physical

    if entries == [] do
      issues
    else
      do_validate_services(manifest, anchors, entries, orgs, scene_bounds, issues)
    end
  end

  # ---- 收敛 ----

  @doc "幂等应用物理世界特性（仅在 `VoxelRegion.World` 进程存活时执行）。"
  @spec converge(map(), map(), String.t() | nil, keyword()) :: map()
  def converge(
        %{parcels: [], protection_regions: [], beacons: [], service_anchors: []},
        _org_ids,
        _base_dir,
        _opts
      ),
      do: %{applied: false, parcels: 0, protection_regions: 0, beacons: 0, service_anchors: 0}

  def converge(features, org_ids, base_dir, opts) do
    world = Keyword.get(opts, :world) || Process.whereis(VoxelRegion.World)

    if is_nil(world) do
      %{applied: false, skipped: :world_not_running}
    else
      parcels_ok =
        Enum.count(features.parcels, fn p ->
          full_path =
            if is_binary(base_dir) and Path.type(p.path) != :absolute,
              do: Path.expand(p.path, base_dir),
              else: p.path

          {:ok, parcel} = VoxelRegion.ParcelCodec.read_file(full_path)
          {:ok, _receipt} = VoxelRegion.World.parcel_install(world, p.key, parcel, p.delta_m)
          true
        end)

      regions_ok =
        case features.protection_regions do
          [] ->
            0

          list ->
            resolved =
              Enum.map(list, fn r ->
                holder =
                  case r.holder do
                    {:guild_name, name} -> {:guild, Map.fetch!(org_ids, name)}
                    {:order_name, name} -> {:order, Map.fetch!(org_ids, name)}
                    other -> other
                  end

                %{holder: holder, min: r.min, max: r.max}
              end)

            case VoxelRegion.World.author_regions(world, resolved) do
              {:ok, _} -> length(resolved)
              # 重复执行创世时保护区已存在则幂等跳过，绝不覆盖玩家既有产权。
              {:error, :region_overlap} -> 0
              {:error, reason} -> raise "genesis_author_regions_failed: #{inspect(reason)}"
            end
        end

      beacons_ok =
        Enum.count(features.beacons, fn b ->
          record = %{id: b.id, name: b.name, core: b.core, landing: b.landing}
          {:ok, _} = VoxelRegion.World.beacon_install(world, b.key, record)
          true
        end)

      service_anchors_ok =
        install_service_anchors(world, Map.get(features, :service_anchors, []))

      %{
        applied: true,
        parcels: parcels_ok,
        protection_regions: regions_ok,
        beacons: beacons_ok,
        service_anchors: service_anchors_ok
      }
    end
  end

  # ---- 内部解析与校验辅助 ----

  defp install_service_anchors(_world, []), do: 0

  defp install_service_anchors(world, anchors) do
    if Code.ensure_loaded?(VoxelRegion.World) and
         function_exported?(VoxelRegion.World, :service_anchor_install, 3) do
      Enum.count(anchors, fn a ->
        record = %{
          id: a.id,
          scene_id: a.scene_id,
          service_kind: a.service_kind,
          target_id: a.target_id,
          label: a.label,
          core: a.core,
          reach_m: a.reach_m
        }

        {:ok, _} = apply(VoxelRegion.World, :service_anchor_install, [world, a.key, record])
        true
      end)
    else
      0
    end
  end

  defp do_validate_services(manifest, anchors, entries, orgs, scene_bounds, issues) do
    hubs = Map.new(manifest.hubs, &{&1.hub_id, &1.scene_id})

    ids =
      Enum.uniq(
        WorldServer.Topology.configured_scene_ids() ++
          Map.keys(scene_bounds) ++
          Map.values(hubs) ++
          Enum.map(manifest.residents, & &1.scene_id) ++ Enum.map(anchors, & &1.scene_id)
      )
      |> Enum.reject(&is_nil/1)

    issues =
      Enum.reduce(entries, issues, fn {scene, id, s}, errs ->
        path = "services.#{inspect(id)}"

        cond do
          is_nil(scene) and (s.service_kind == :market or length(ids) != 1) ->
            [issue(:missing_service_scene, path, "市集锚点和非单场景锚点必须指定 scene_id") | errs]

          not valid_endpoint_text?(id, s) ->
            [issue(:invalid_endpoint_text, path, "入口字段超长或非 UTF-8") | errs]

          s.service_kind == :market and
              (not Map.has_key?(hubs, s.target_id) or
                 (scene != nil and hubs[s.target_id] != scene)) ->
            [issue(:unknown_service_hub, path, "本场景不存在市集 #{s.target_id}") | errs]

          s.service_kind == :adventurer_guild and not match?(%{kind: :order}, orgs[s.target_id]) ->
            [issue(:invalid_service_order, path, "目标不是公共行会 #{s.target_id}") | errs]

          true ->
            errs
        end
      end)

    issues =
      if Enum.uniq_by(anchors, & &1.key) != anchors or
           Enum.uniq_by(entries, &elem(&1, 1)) != entries,
         do: [issue(:duplicate_endpoint, "services", "重复锚点安装键或入口身份") | issues],
         else: issues

    counts = Enum.frequencies_by(entries, &elem(&1, 0))
    max_ep = max_service_endpoints()

    if Map.get(counts, nil, 0) + Enum.max(Map.values(Map.delete(counts, nil)), fn -> 0 end) >
         max_ep,
       do: [issue(:too_many_endpoints, "services", "场景服务入口过多") | issues],
       else: issues
  end

  defp valid_endpoint_text?(id, s) do
    endpoint_id =
      if is_binary(id) do
        id
      else
        if Code.ensure_loaded?(WorldServer.ServiceDirectory) and
             function_exported?(WorldServer.ServiceDirectory, :npc_endpoint_id, 2) do
          apply(WorldServer.ServiceDirectory, :npc_endpoint_id, [
            18_446_744_073_709_551_615,
            s
          ])
        else
          "npc:18446744073709551615:#{s.service_kind}:#{s.target_id}"
        end
      end

    if Code.ensure_loaded?(MmoContracts.Services) and
         function_exported?(MmoContracts.Services, :valid_endpoint_text?, 3) do
      apply(MmoContracts.Services, :valid_endpoint_text?, [endpoint_id, s.target_id, s.label])
    else
      String.valid?(endpoint_id) and String.valid?(s.target_id) and String.valid?(s.label)
    end
  end

  defp max_service_endpoints do
    if Code.ensure_loaded?(MmoContracts.Services) and
         function_exported?(MmoContracts.Services, :max_endpoints, 0) do
      apply(MmoContracts.Services, :max_endpoints, [])
    else
      64
    end
  end

  defp parse_parcel(raw) when is_map(raw) do
    key = fetch(raw, "key", :key, nil)
    path = fetch(raw, "path", :path, nil)
    delta = parse_int_vec3(fetch(raw, "delta_m", :delta_m, [0, 0, 0]))

    cond do
      not non_empty_string?(key) -> {:error, {:invalid_parcel, :key}}
      not non_empty_string?(path) -> {:error, {:invalid_parcel, key, :path}}
      delta == :invalid -> {:error, {:invalid_parcel, key, :delta_m}}
      true -> {:ok, %{key: String.trim(key), path: String.trim(path), delta_m: delta}}
    end
  end

  defp parse_parcel(_), do: {:error, {:invalid_parcel, :not_a_map}}

  defp parse_protection_region(raw) when is_map(raw) do
    holder = fetch(raw, "holder", :holder, "reserved")
    min_xz = parse_int_vec2(fetch(raw, "min_xz", :min_xz, nil))
    max_xz = parse_int_vec2(fetch(raw, "max_xz", :max_xz, nil))
    org_name = fetch(raw, "org_name", :org_name, nil)

    holder_spec =
      cond do
        holder in ["reserved", :reserved] ->
          :reserved

        holder in ["guild", :guild] and non_empty_string?(org_name) ->
          {:guild_name, String.trim(org_name)}

        holder in ["order", :order] and non_empty_string?(org_name) ->
          {:order_name, String.trim(org_name)}

        true ->
          :invalid
      end

    cond do
      holder_spec == :invalid ->
        {:error, {:invalid_protection_region, :holder}}

      min_xz == :invalid or max_xz == :invalid ->
        {:error, {:invalid_protection_region, :bounds}}

      elem(min_xz, 0) > elem(max_xz, 0) or elem(min_xz, 1) > elem(max_xz, 1) ->
        {:error, {:invalid_protection_region, :inverted_bounds}}

      true ->
        {:ok, %{holder: holder_spec, min: min_xz, max: max_xz}}
    end
  end

  defp parse_protection_region(_), do: {:error, {:invalid_protection_region, :not_a_map}}

  defp parse_beacon(raw) when is_map(raw) do
    key = fetch(raw, "key", :key, nil)
    id = fetch(raw, "id", :id, key)
    name = fetch(raw, "name", :name, nil)
    core = parse_int_vec3(fetch(raw, "core", :core, nil))
    landing = parse_vec3(fetch(raw, "landing", :landing, nil))

    cond do
      not non_empty_string?(key) or not non_empty_string?(id) ->
        {:error, {:invalid_beacon, :id}}

      not non_empty_string?(name) ->
        {:error, {:invalid_beacon, id, :name}}

      core == :invalid ->
        {:error, {:invalid_beacon, id, :core}}

      landing == :invalid ->
        {:error, {:invalid_beacon, id, :landing}}

      true ->
        {:ok,
         %{
           key: String.trim(key),
           id: String.trim(id),
           name: String.trim(name),
           core: core,
           landing: landing
         }}
    end
  end

  defp parse_beacon(_), do: {:error, {:invalid_beacon, :not_a_map}}

  defp parse_service_anchor(raw) when is_map(raw) do
    key = fetch(raw, "key", :key, nil)
    id = fetch(raw, "id", :id, key)
    scene_id = fetch(raw, "scene_id", :scene_id, nil)
    kind = fetch(raw, "service_kind", :service_kind, nil)
    target_id = fetch(raw, "target_id", :target_id, nil)
    label = fetch(raw, "label", :label, nil)
    core = parse_int_vec3(fetch(raw, "core", :core, nil))
    reach_m = fetch(raw, "reach_m", :reach_m, default_service_reach_m())

    with {:ok, parsed_kind} <- parse_service_kind(kind),
         true <- non_empty_string?(key) and non_empty_string?(id),
         true <- is_nil(scene_id) or (is_integer(scene_id) and scene_id > 0),
         true <- non_empty_string?(target_id) and byte_size(String.trim(target_id)) <= 64,
         true <- non_empty_string?(label) and byte_size(String.trim(label)) <= 64,
         true <- core != :invalid,
         true <- valid_service_reach?(reach_m) do
      {:ok,
       %{
         key: String.trim(key),
         id: String.trim(id),
         scene_id: scene_id,
         service_kind: parsed_kind,
         target_id: String.trim(target_id),
         label: String.trim(label),
         core: core,
         reach_m: reach_m * 1.0
       }}
    else
      _ -> {:error, {:invalid_service_anchor, id || key}}
    end
  end

  defp parse_service_anchor(_), do: {:error, {:invalid_service_anchor, :not_a_map}}

  defp default_service_reach_m do
    if Code.ensure_loaded?(MmoContracts.Services) and
         function_exported?(MmoContracts.Services, :default_reach_m, 0) do
      apply(MmoContracts.Services, :default_reach_m, [])
    else
      4.0
    end
  end

  defp parse_service_kind(kind) do
    if Code.ensure_loaded?(MmoContracts.Services) and
         function_exported?(MmoContracts.Services, :parse_service_kind, 1) do
      apply(MmoContracts.Services, :parse_service_kind, [kind])
    else
      case kind do
        k when k in ["market", :market] -> {:ok, :market}
        k when k in ["adventurer_guild", :adventurer_guild] -> {:ok, :adventurer_guild}
        _ -> {:error, :invalid_service_kind}
      end
    end
  end

  defp valid_service_reach?(reach_m) do
    if Code.ensure_loaded?(MmoContracts.Services) and
         function_exported?(MmoContracts.Services, :valid_reach?, 1) do
      apply(MmoContracts.Services, :valid_reach?, [reach_m])
    else
      is_number(reach_m) and reach_m > 0
    end
  end

  defp resolve_path(base_dir, path) do
    if Path.type(path) == :absolute, do: path, else: Path.expand(path, base_dir)
  end
end
