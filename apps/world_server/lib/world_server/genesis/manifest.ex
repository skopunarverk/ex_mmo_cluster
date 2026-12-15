defmodule WorldServer.Genesis.Manifest do
  @moduledoc """
  全局系统功能（World Genesis）：声明式世界创世包解析与规范化器（可读取配套层级文件，不写库）。

  负责将挂载目录中的 `genesis.json`（或测试传入的内存 map）一次性解析为统一内部契约结构，
  由 `WorldServer.Genesis.Preflight` 做跨系统交叉校验，再由 `WorldServer.Genesis` 幂等收敛到各权威域。

  `sovereignty_hierarchies` 为每个世界选择 territory、district 或 province 一层。
  手工同号声明仅在省略几何时继承自动单元。手工几何优先，完全被覆盖的纯自动区仅记录清理键。
  层内归属及手工跨区归属必须唯一，手工同区的矩形与单元按并集处理。
  """

  alias MmoContracts.Sovereignty

  @schema_version 1
  @cell_range -2_147_483_648..2_147_483_647

  @type t :: %{
          schema_version: pos_integer(),
          world_pack: String.t(),
          base_dir: String.t() | nil,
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

  @doc "从磁盘 JSON 文件加载并规范化创世清单。"
  @spec load_file(String.t()) :: {:ok, t()} | {:error, term()}
  def load_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, data} when is_map(data) ->
            parse(data, base_dir: Path.dirname(path))

          {:ok, _} ->
            {:error, {:invalid_manifest_json, :root_must_be_object}}

          {:error, reason} ->
            {:error, {:invalid_manifest_json, reason}}
        end

      {:error, reason} ->
        {:error, {:manifest_read_failed, path, reason}}
    end
  end

  @doc "将原始 JSON map（字符串键或原子键）规范化为内部创世清单结构。"
  @spec parse(map(), keyword()) :: {:ok, t()} | {:error, term()}
  def parse(raw, opts \\ []) when is_map(raw) do
    schema_version = fetch(raw, "schema_version", :schema_version, @schema_version)
    world_pack = fetch(raw, "world_pack", :world_pack, nil)

    cond do
      schema_version != @schema_version ->
        {:error, {:unsupported_schema_version, schema_version}}

      not (is_binary(world_pack) and byte_size(String.trim(world_pack)) > 0) ->
        {:error, {:invalid_field, :world_pack}}

      true ->
        with {:ok, auth} <- parse_auth(fetch(raw, "auth", :auth, nil)),
             {:ok, orgs} <- parse_list(fetch(raw, "orgs", :orgs, []), &parse_org/1, :orgs),
             {:ok, standings} <-
               parse_list(fetch(raw, "standings", :standings, []), &parse_standing/1, :standings),
             {:ok, hierarchies} <-
               parse_list(
                 fetch(raw, "sovereignty_hierarchies", :sovereignty_hierarchies, []),
                 &parse_hierarchy/1,
                 :sovereignty_hierarchies
               ),
             :ok <- unique_keys(hierarchies, :world_id, :duplicate_sovereignty_hierarchy),
             {:ok, generated} <-
               parse_list(hierarchies, &load_hierarchy(&1, opts[:base_dir]), :sovereignty_hierarchies),
             {:ok, explicit} <-
               parse_list(
                 fetch(raw, "sovereignty_zones", :sovereignty_zones, []),
                 &parse_sovereignty_zone/1,
                 :sovereignty_zones
               ),
             {:ok, occupied} <- index_cells(explicit, :explicit),
             {zones, swallowed} = merge_zones(List.flatten(generated), explicit, occupied),
             {:ok, stewards} <-
               parse_list(fetch(raw, "stewards", :stewards, []), &parse_steward/1, :stewards),
             {:ok, residents} <-
               parse_list(fetch(raw, "residents", :residents, []), &parse_resident/1, :residents),
             {:ok, parties} <-
               parse_list(fetch(raw, "parties", :parties, []), &parse_party/1, :parties),
             {:ok, hubs} <- parse_list(fetch(raw, "hubs", :hubs, []), &parse_hub/1, :hubs),
             {:ok, world_features} <-
               parse_world_features(fetch(raw, "world_features", :world_features, %{})) do
          {:ok,
           %{
             schema_version: schema_version,
             world_pack: String.trim(world_pack),
             base_dir: Keyword.get(opts, :base_dir),
             auth: auth,
             orgs: orgs,
             standings: standings,
             sovereignty_hierarchies: hierarchies,
             sovereignty_zones: zones,
             swallowed_sovereignty_zones: swallowed,
             stewards: stewards,
             residents: residents,
             parties: parties,
             hubs: hubs,
             world_features: world_features
           }}
        end
    end
  end

  # ---- 各子段解析 ----

  defp parse_auth(nil), do: {:ok, nil}

  defp parse_auth(raw) when is_map(raw) do
    invite_required = fetch(raw, "invite_required", :invite_required, nil)
    admin_emails = fetch(raw, "admin_emails", :admin_emails, [])
    initial_invites = fetch(raw, "initial_invites", :initial_invites, nil)

    with :ok <- check_optional_bool(invite_required, :invite_required),
         :ok <- check_string_list(admin_emails, :admin_emails),
         {:ok, parsed_invites} <- parse_initial_invites(initial_invites) do
      {:ok,
       %{
         invite_required: invite_required,
         admin_emails: Enum.map(admin_emails, &String.trim/1),
         initial_invites: parsed_invites
       }}
    end
  end

  defp parse_auth(_), do: {:error, {:invalid_field, :auth}}

  defp parse_initial_invites(nil), do: {:ok, nil}

  defp parse_initial_invites(raw) when is_map(raw) do
    batch = fetch(raw, "batch", :batch, nil)
    count = fetch(raw, "count", :count, 0)
    max_uses = fetch(raw, "max_uses", :max_uses, 1)
    ttl_days = fetch(raw, "ttl_days", :ttl_days, nil)
    codes = fetch(raw, "codes", :codes, nil)

    cond do
      not non_empty_string?(batch) ->
        {:error, {:invalid_field, :initial_invites_batch}}

      codes != nil and not (is_list(codes) and codes != [] and Enum.all?(codes, &non_empty_string?/1)) ->
        {:error, {:invalid_field, :initial_invites_codes}}

      codes == nil and not (is_integer(count) and count in 1..100) ->
        {:error, {:invalid_field, :initial_invites_count}}

      not (is_integer(max_uses) and max_uses > 0) ->
        {:error, {:invalid_field, :initial_invites_max_uses}}

      ttl_days != nil and not (is_integer(ttl_days) and ttl_days > 0) ->
        {:error, {:invalid_field, :initial_invites_ttl_days}}

      true ->
        {:ok,
         %{
           batch: String.trim(batch),
           count: if(codes, do: length(codes), else: count),
           max_uses: max_uses,
           ttl_days: ttl_days,
           codes: codes
         }}
    end
  end

  defp parse_initial_invites(_), do: {:error, {:invalid_field, :initial_invites}}

  defp parse_org(raw) when is_map(raw) do
    kind = parse_org_kind(fetch(raw, "kind", :kind, nil))
    name = fetch(raw, "name", :name, nil)
    nation_name = fetch(raw, "nation_name", :nation_name, nil)
    tax_bps = fetch(raw, "tax_bps", :tax_bps, 0)
    initial_treasury = fetch(raw, "initial_treasury", :initial_treasury, 0)

    cond do
      kind == :invalid ->
        {:error, {:invalid_org, :kind}}

      not non_empty_string?(name) ->
        {:error, {:invalid_org, :name}}

      nation_name != nil and not non_empty_string?(nation_name) ->
        {:error, {:invalid_org, :nation_name}}

      not (is_integer(tax_bps) and tax_bps >= 0 and tax_bps <= 2_000) ->
        {:error, {:invalid_org, :tax_bps}}

      not (is_integer(initial_treasury) and initial_treasury >= 0) ->
        {:error, {:invalid_org, :initial_treasury}}

      true ->
        {:ok,
         %{
           kind: kind,
           name: String.trim(name),
           nation_name: if(nation_name, do: String.trim(nation_name), else: nil),
           tax_bps: tax_bps,
           initial_treasury: initial_treasury
         }}
    end
  end

  defp parse_org(_), do: {:error, {:invalid_org, :not_a_map}}

  defp parse_standing(raw) when is_map(raw) do
    from = fetch(raw, "from", :from, nil)
    to = fetch(raw, "to", :to, nil)
    relation = parse_relation(fetch(raw, "relation", :relation, nil))
    locked = fetch(raw, "locked", :locked, false)
    source = fetch(raw, "source", :source, "genesis")

    cond do
      not non_empty_string?(from) or not non_empty_string?(to) ->
        {:error, {:invalid_standing, :endpoints}}

      relation == :invalid ->
        {:error, {:invalid_standing, :relation}}

      not is_boolean(locked) ->
        {:error, {:invalid_standing, :locked}}

      not non_empty_string?(source) ->
        {:error, {:invalid_standing, :source}}

      true ->
        {:ok,
         %{
           from: String.trim(from),
           to: String.trim(to),
           relation: relation,
           locked: locked,
           source: String.trim(source)
         }}
    end
  end

  defp parse_standing(_), do: {:error, {:invalid_standing, :not_a_map}}

  # PostgreSQL varchar(255) 按 Unicode 码点计数，组合字符可能含多个码点。
  defp zone_text?(value) do
    non_empty_string?(value) and not String.contains?(value, <<0>>) and
      length(String.codepoints(String.trim(value))) <= 255
  end

  defp parse_hierarchy(raw) when is_map(raw) do
    world_id = fetch(raw, "world_id", :world_id, nil)
    file = fetch(raw, "file", :file, nil)
    level = fetch(raw, "level", :level, "territory")

    cond do
      not zone_text?(world_id) ->
        {:error, {:invalid_sovereignty_hierarchy, :world_id}}

      not non_empty_string?(file) ->
        {:error, {:invalid_sovereignty_hierarchy, :file}}

      level not in ~w(territory district province) ->
        {:error, {:invalid_sovereignty_hierarchy, :level, level}}

      true ->
        {:ok, %{world_id: String.trim(world_id), file: String.trim(file), level: level}}
    end
  end

  defp parse_hierarchy(_), do: {:error, {:invalid_sovereignty_hierarchy, :not_a_map}}

  defp unique_keys(items, key, reason) do
    Enum.reduce_while(items, MapSet.new(), fn item, seen ->
      value = Map.fetch!(item, key)

      if MapSet.member?(seen, value),
        do: {:halt, {:error, {reason, value}}},
        else: {:cont, MapSet.put(seen, value)}
    end)
    |> case do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  defp load_hierarchy(%{file: file, level: level, world_id: world}, base_dir) do
    with {:ok, path} <- hierarchy_path(file, base_dir),
         {:ok, bytes} <- File.read(path),
         {:ok, data} <- Jason.decode(bytes),
         {:ok, rows} <- hierarchy_rows(data, level),
         {:ok, zones} <- parse_list(rows, &parse_generated_zone(&1, world), :zones),
         :ok <- unique_keys(zones, :zone_id, :duplicate_zone_id),
         {:ok, _} <- index_cells(zones, :hierarchy) do
      {:ok, zones}
    else
      {:error, reason} -> {:error, {:sovereignty_hierarchy, world, file, level, reason}}
    end
  end

  defp hierarchy_path(file, base_dir) do
    cond do
      Path.type(file) == :absolute -> {:ok, file}
      non_empty_string?(base_dir) -> {:ok, Path.join(base_dir, file)}
      true -> {:error, :missing_base_dir}
    end
  end

  defp hierarchy_rows(data, level) when is_map(data) do
    cond do
      data["schema_version"] !== 1 -> {:error, :invalid_schema_version}
      data["unit_size_m"] !== Sovereignty.unit_size_m() -> {:error, :invalid_unit_size_m}
      not is_map(data["levels"]) -> {:error, :invalid_levels}
      not is_list(data["levels"][level]) -> {:error, :invalid_level_rows}
      true -> {:ok, data["levels"][level]}
    end
  end

  defp hierarchy_rows(_, _), do: {:error, :root_must_be_object}

  defp parse_generated_zone(%{"units" => [_ | _] = units} = raw, world) do
    # 层级文件仅提供分区属性与单元；世界、主权归属和矩形只由创世清单指定。
    if Map.has_key?(raw, "unit_count") and raw["unit_count"] !== length(units) do
      {:error, {:invalid_unit_count, raw["zone_id"]}}
    else
      raw
      |> Map.take(~w(zone_id name security_tier tax_bps land_policy units))
      |> Map.put("world_id", world)
      |> parse_sovereignty_zone(:hierarchy)
    end
  end

  defp parse_generated_zone(_raw, _world), do: {:error, :missing_or_empty_units}

  @doc "读取清单接纳时已合并去重的完整单元，保留原始矩形和单元字段供诊断。"
  @spec zone_cells(map()) :: [{integer(), integer()}]
  def zone_cells(%{cells: cells}), do: cells

  # 自动层级连区内重复也拒绝；手工同号多次声明留给 Preflight 诊断。
  defp index_cells(zones, source) do
    Enum.reduce_while(zones, {:ok, %{}}, fn zone, {:ok, owners} ->
      result =
        Enum.reduce_while(zone.cells, {:ok, owners}, fn cell, {:ok, acc} ->
          key = {zone.world_id, cell}

          case Map.fetch(acc, key) do
            :error ->
              {:cont, {:ok, Map.put(acc, key, zone.zone_id)}}

            {:ok, id} when source == :explicit and id == zone.zone_id ->
              {:cont, {:ok, acc}}

            {:ok, id} ->
              reason =
                {:overlapping_sovereignty_zone_cells, zone.world_id, id, zone.zone_id, cell}

              {:halt, {:error, reason}}
          end
        end)

      case result do
        {:ok, _} -> {:cont, result}
        {:error, _} -> {:halt, result}
      end
    end)
  end

  defp merge_zones(generated, [], _occupied), do: {generated, []}

  defp merge_zones(generated, explicit, occupied) do
    key = &{&1.world_id, &1.zone_id}
    replaced = MapSet.new(explicit, key)

    # 先扣除手工几何，再继承剩余单元，避免后置改名把高安城覆盖回去。
    generated =
      for zone <- generated do
        units = Enum.reject(zone.units, &Map.has_key?(occupied, {zone.world_id, &1}))
        %{zone | units: units, cells: units}
      end

    {overridden, remaining} = Enum.split_with(generated, &MapSet.member?(replaced, key.(&1)))
    inherited = Map.new(overridden, &{key.(&1), &1.units})

    # 同号手工区即使清空了原几何也由自身替换，不能在收尾时再删除其新格。
    {swallowed, active} = Enum.split_with(remaining, &(&1.units == []))
    {active ++ inherit_units(explicit, inherited), Enum.map(swallowed, key)}
  end

  # 不折叠手工声明，重复键及其国家引用交给 Preflight 一并诊断。
  defp inherit_units(explicit, inherited) do
    Enum.map(explicit, fn
      %{units: nil} = zone ->
        units = Map.get(inherited, {zone.world_id, zone.zone_id}, [])
        %{zone | units: units, cells: units}

      zone ->
        zone
    end)
  end

  defp parse_sovereignty_zone(raw, source \\ :explicit)

  defp parse_sovereignty_zone(raw, source) when is_map(raw) do
    world_id = fetch(raw, "world_id", :world_id, nil)
    zone_id = fetch(raw, "zone_id", :zone_id, nil)
    name = fetch(raw, "name", :name, nil)
    sovereign_name = fetch(raw, "sovereign_name", :sovereign_name, nil)

    tier =
      Sovereignty.normalize_security_tier(fetch(raw, "security_tier", :security_tier, "null_sec"))

    tax_bps = fetch(raw, "tax_bps", :tax_bps, 0)
    land_policy = fetch(raw, "land_policy", :land_policy, %{})
    raw_rects = fetch(raw, "rects", :rects, [])
    raw_units = fetch(raw, "units", :units, [])

    cond do
      not zone_text?(world_id) ->
        {:error, {:invalid_sovereignty_zone, :world_id}}

      not (is_integer(zone_id) and zone_id in 1..65_535) ->
        {:error, {:invalid_sovereignty_zone, world_id, :zone_id}}

      not zone_text?(name) ->
        {:error, {:invalid_sovereignty_zone, world_id, zone_id, :name}}

      sovereign_name != nil and not non_empty_string?(sovereign_name) ->
        {:error, {:invalid_sovereignty_zone, world_id, zone_id, :sovereign_name}}

      match?({:error, _}, tier) ->
        {:error, {:invalid_sovereignty_zone, world_id, zone_id, :security_tier}}

      not (is_integer(tax_bps) and tax_bps in 0..2_000) ->
        {:error, {:invalid_sovereignty_zone, world_id, zone_id, :tax_bps}}

      not is_map(land_policy) ->
        {:error, {:invalid_sovereignty_zone, world_id, zone_id, :land_policy}}

      true ->
        {:ok, security_tier} = tier
        inherit? = not Enum.any?(["rects", :rects, "units", :units], &Map.has_key?(raw, &1))

        with {:ok, rects} <-
               parse_list(
                 raw_rects,
                 &parse_xz_rect/1,
                 {:sovereignty_zone_rects, world_id, zone_id}
               ),
             {:ok, units} <-
               parse_list(raw_units, &parse_unit/1, {:sovereignty_zone_units, world_id, zone_id}) do
          cells =
            case source do
              :hierarchy ->
                units

              :explicit ->
                expanded =
                  Enum.flat_map(rects, fn {lo, hi} -> Sovereignty.cells_in_rect(lo, hi) end)

                Enum.uniq(expanded ++ units)
            end

          {:ok,
           %{
             world_id: String.trim(world_id),
             zone_id: zone_id,
             name: String.trim(name),
             sovereign_name: if(sovereign_name, do: String.trim(sovereign_name), else: nil),
             security_tier: security_tier,
             tax_bps: tax_bps,
             land_policy: land_policy,
             rects: rects,
             cells: cells,
             units: if(inherit?, do: nil, else: units)
           }}
        end
    end
  end

  defp parse_sovereignty_zone(_, _), do: {:error, {:invalid_sovereignty_zone, :not_a_map}}

  defp parse_steward(raw) when is_map(raw) do
    key = fetch(raw, "key", :key, nil)
    name = fetch(raw, "name", :name, nil)
    org_name = fetch(raw, "org_name", :org_name, nil)

    cond do
      not non_empty_string?(key) ->
        {:error, {:invalid_steward, :key}}

      not non_empty_string?(name) ->
        {:error, {:invalid_steward, :name}}

      org_name != nil and not non_empty_string?(org_name) ->
        {:error, {:invalid_steward, :org_name}}

      true ->
        {:ok,
         %{
           key: String.trim(key),
           name: String.trim(name),
           org_name: if(org_name, do: String.trim(org_name), else: nil)
         }}
    end
  end

  defp parse_steward(_), do: {:error, {:invalid_steward, :not_a_map}}

  defp parse_resident(raw) when is_map(raw) do
    name = fetch(raw, "name", :name, nil)
    scene_id = fetch(raw, "scene_id", :scene_id, nil)
    spawn = parse_vec3(fetch(raw, "spawn", :spawn, nil))
    brain = fetch(raw, "brain", :brain, "mind_core")
    params = fetch(raw, "params", :params, %{})
    org_name = fetch(raw, "org_name", :org_name, nil)
    order_names = fetch(raw, "order_names", :order_names, [])
    initial_currency = fetch(raw, "initial_currency", :initial_currency, 0)
    genesis_supply = fetch(raw, "genesis_supply", :genesis_supply, nil)

    cond do
      not non_empty_string?(name) ->
        {:error, {:invalid_resident, :name}}

      not (is_integer(scene_id) and scene_id > 0) ->
        {:error, {:invalid_resident, name, :scene_id}}

      spawn == :invalid ->
        {:error, {:invalid_resident, name, :spawn}}

      not non_empty_string?(brain) ->
        {:error, {:invalid_resident, name, :brain}}

      not is_map(params) ->
        {:error, {:invalid_resident, name, :params}}

      org_name != nil and not non_empty_string?(org_name) ->
        {:error, {:invalid_resident, name, :org_name}}

      not (is_list(order_names) and Enum.all?(order_names, &non_empty_string?/1)) ->
        {:error, {:invalid_resident, name, :order_names}}

      not (is_integer(initial_currency) and initial_currency >= 0) ->
        {:error, {:invalid_resident, name, :initial_currency}}

      true ->
        with {:ok, supply} <- parse_genesis_supply(genesis_supply, name),
             {:ok, services} <-
               parse_list(
                 fetch(raw, "services", :services, []),
                 &parse_npc_service/1,
                 {:resident_services, name}
               ) do
          {:ok,
           %{
             name: String.trim(name),
             scene_id: scene_id,
             spawn: spawn,
             brain: String.trim(brain),
             params: params,
             org_name: if(org_name, do: String.trim(org_name), else: nil),
             order_names: Enum.map(order_names, &String.trim/1),
             initial_currency: initial_currency,
             genesis_supply: supply,
             services: services
           }}
        end
    end
  end

  defp parse_resident(_), do: {:error, {:invalid_resident, :not_a_map}}

  defp parse_genesis_supply(nil, _name), do: {:ok, nil}

  defp parse_genesis_supply(raw, name) when is_map(raw) do
    supply_id = fetch(raw, "supply_id", :supply_id, nil)
    units = fetch(raw, "units_per_material", :units_per_material, nil)
    materials = fetch(raw, "materials", :materials, nil)

    cond do
      not non_empty_string?(supply_id) ->
        {:error, {:invalid_resident_supply, name, :supply_id}}

      materials != nil and is_map(materials) ->
        parsed =
          Enum.reduce_while(materials, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
            id =
              cond do
                is_integer(k) -> k
                is_binary(k) ->
                  case Integer.parse(String.trim(k)) do
                    {n, ""} -> n
                    _ -> -1
                  end
                true -> -1
              end

            if id > 0 and is_integer(v) and v > 0 do
              {:cont, {:ok, Map.put(acc, id, v)}}
            else
              {:halt, {:error, {:invalid_resident_supply, name, :materials}}}
            end
          end)

        with {:ok, mat_map} <- parsed do
          {:ok, %{supply_id: String.trim(supply_id), materials: mat_map, units_per_material: nil}}
        end

      is_integer(units) and units > 0 ->
        {:ok, %{supply_id: String.trim(supply_id), materials: nil, units_per_material: units}}

      true ->
        {:error, {:invalid_resident_supply, name, :units_per_material}}
    end
  end

  defp parse_genesis_supply(_, name), do: {:error, {:invalid_resident_supply, name, :not_a_map}}

  defp parse_party(raw) when is_map(raw) do
    slug = fetch(raw, "slug", :slug, nil)
    name = fetch(raw, "name", :name, nil)
    leader_name = fetch(raw, "leader_name", :leader_name, nil)
    member_names = fetch(raw, "member_names", :member_names, [])

    cond do
      not non_empty_string?(slug) ->
        {:error, {:invalid_party, :slug}}

      not non_empty_string?(name) ->
        {:error, {:invalid_party, :name}}

      not non_empty_string?(leader_name) ->
        {:error, {:invalid_party, :leader_name}}

      not (is_list(member_names) and Enum.all?(member_names, &non_empty_string?/1)) ->
        {:error, {:invalid_party, :member_names}}

      true ->
        {:ok,
         %{
           slug: String.trim(slug),
           name: String.trim(name),
           leader_name: String.trim(leader_name),
           member_names: Enum.map(member_names, &String.trim/1)
         }}
    end
  end

  defp parse_party(_), do: {:error, {:invalid_party, :not_a_map}}

  defp parse_hub(raw) when is_map(raw) do
    hub_id = fetch(raw, "hub_id", :hub_id, nil)
    name = fetch(raw, "name", :name, nil)
    scene_id = fetch(raw, "scene_id", :scene_id, nil)
    org_name = fetch(raw, "org_name", :org_name, nil)
    org_id = fetch(raw, "org_id", :org_id, nil)
    position = parse_vec3(fetch(raw, "position", :position, nil))
    radius_m = fetch(raw, "radius_m", :radius_m, 6.0)
    broker_fee_bps = fetch(raw, "broker_fee_bps", :broker_fee_bps, 150)
    sales_tax_bps = fetch(raw, "sales_tax_bps", :sales_tax_bps, 250)
    org_fee_share_bps = fetch(raw, "org_fee_share_bps", :org_fee_share_bps, 2_000)
    unit_packs = parse_unit_packs(fetch(raw, "unit_packs", :unit_packs, %{}))

    cond do
      not non_empty_string?(hub_id) ->
        {:error, {:invalid_hub, :hub_id}}

      not non_empty_string?(name) ->
        {:error, {:invalid_hub, hub_id, :name}}

      not (is_integer(scene_id) and scene_id > 0) ->
        {:error, {:invalid_hub, hub_id, :scene_id}}

      position == :invalid ->
        {:error, {:invalid_hub, hub_id, :position}}

      not (is_number(radius_m) and radius_m > 0) ->
        {:error, {:invalid_hub, hub_id, :radius_m}}

      not (is_integer(broker_fee_bps) and broker_fee_bps >= 0 and broker_fee_bps <= 10_000) ->
        {:error, {:invalid_hub, hub_id, :broker_fee_bps}}

      not (is_integer(sales_tax_bps) and sales_tax_bps >= 0 and sales_tax_bps <= 10_000) ->
        {:error, {:invalid_hub, hub_id, :sales_tax_bps}}

      not (is_integer(org_fee_share_bps) and org_fee_share_bps >= 0 and
               org_fee_share_bps <= 10_000) ->
        {:error, {:invalid_hub, hub_id, :org_fee_share_bps}}

      unit_packs == :invalid ->
        {:error, {:invalid_hub, hub_id, :unit_packs}}

      true ->
        with {:ok, seed_orders} <-
               parse_list(
                 fetch(raw, "seed_orders", :seed_orders, []),
                 &parse_seed_order/1,
                 {:seed_orders, hub_id}
               ),
             {:ok, seed_contracts} <-
               parse_list(
                 fetch(raw, "seed_contracts", :seed_contracts, []),
                 &parse_seed_contract/1,
                 {:seed_contracts, hub_id}
               ) do
          {:ok,
           %{
             hub_id: String.trim(hub_id),
             name: String.trim(name),
             scene_id: scene_id,
             org_name: if(non_empty_string?(org_name), do: String.trim(org_name), else: nil),
             org_id: if(is_integer(org_id) and org_id > 0, do: org_id, else: nil),
             position: position,
             radius_m: radius_m * 1.0,
             broker_fee_bps: broker_fee_bps,
             sales_tax_bps: sales_tax_bps,
             org_fee_share_bps: org_fee_share_bps,
             unit_packs: unit_packs,
             seed_orders: seed_orders,
             seed_contracts: seed_contracts
           }}
        end
    end
  end

  defp parse_hub(_), do: {:error, {:invalid_hub, :not_a_map}}

  defp parse_seed_order(raw) when is_map(raw) do
    seed_key = fetch(raw, "seed_key", :seed_key, nil)
    side = parse_side(fetch(raw, "side", :side, nil))
    asset_kind = fetch(raw, "asset_kind", :asset_kind, 1)
    asset_id = fetch(raw, "asset_id", :asset_id, nil)
    unit_pack = fetch(raw, "unit_pack", :unit_pack, 4096)
    unit_price = fetch(raw, "unit_price", :unit_price, nil)
    target_qty = fetch(raw, "target_qty", :target_qty, nil)
    tier = fetch(raw, "tier", :tier, nil)

    cond do
      not non_empty_string?(seed_key) ->
        {:error, {:invalid_seed_order, :seed_key}}

      side == :invalid ->
        {:error, {:invalid_seed_order, seed_key, :side}}

      asset_kind != 1 ->
        {:error, {:invalid_seed_order, seed_key, :asset_kind}}

      not (is_integer(asset_id) and asset_id > 0) ->
        {:error, {:invalid_seed_order, seed_key, :asset_id}}

      not (is_integer(unit_pack) and unit_pack > 0) ->
        {:error, {:invalid_seed_order, seed_key, :unit_pack}}

      not (is_integer(unit_price) and unit_price > 0) ->
        {:error, {:invalid_seed_order, seed_key, :unit_price}}

      not (is_integer(target_qty) and target_qty > 0) ->
        {:error, {:invalid_seed_order, seed_key, :target_qty}}

      true ->
        {:ok,
         %{
           seed_key: String.trim(seed_key),
           side: side,
           asset_kind: asset_kind,
           asset_id: asset_id,
           unit_pack: unit_pack,
           unit_price: unit_price,
           target_qty: target_qty,
           tier: tier
         }}
    end
  end

  defp parse_seed_order(_), do: {:error, {:invalid_seed_order, :not_a_map}}

  defp parse_seed_contract(raw) when is_map(raw) do
    seed_key = fetch(raw, "seed_key", :seed_key, nil)
    steward_key = fetch(raw, "steward_key", :steward_key, nil)
    title = fetch(raw, "title", :title, "")
    offer_currency = fetch(raw, "offer_currency", :offer_currency, 0)
    ask_currency = fetch(raw, "ask_currency", :ask_currency, 0)
    ttl_hours = fetch(raw, "ttl_hours", :ttl_hours, 72)
    raw_assets = fetch(raw, "ask_assets", :ask_assets, [])

    cond do
      not non_empty_string?(seed_key) ->
        {:error, {:invalid_seed_contract, :seed_key}}

      not non_empty_string?(steward_key) ->
        {:error, {:invalid_seed_contract, seed_key, :steward_key}}

      not (is_integer(offer_currency) and offer_currency >= 0) ->
        {:error, {:invalid_seed_contract, seed_key, :offer_currency}}

      not (is_integer(ask_currency) and ask_currency >= 0) ->
        {:error, {:invalid_seed_contract, seed_key, :ask_currency}}

      not (is_integer(ttl_hours) and ttl_hours in 1..168) ->
        {:error, {:invalid_seed_contract, seed_key, :ttl_hours}}

      true ->
        with {:ok, ask_assets} <-
               parse_list(raw_assets, &parse_contract_asset/1, {:ask_assets, seed_key}) do
          {:ok,
           %{
             seed_key: String.trim(seed_key),
             steward_key: String.trim(steward_key),
             title: if(is_binary(title), do: title, else: ""),
             offer_currency: offer_currency,
             ask_currency: ask_currency,
             ask_assets: ask_assets,
             ttl_hours: ttl_hours
           }}
        end
    end
  end

  defp parse_seed_contract(_), do: {:error, {:invalid_seed_contract, :not_a_map}}

  defp parse_contract_asset(raw) when is_map(raw) do
    kind = fetch(raw, "kind", :kind, 1)
    id = fetch(raw, "id", :id, nil)
    amount = fetch(raw, "amount", :amount, nil)

    if kind == 1 and is_integer(id) and id > 0 and is_integer(amount) and amount > 0 do
      {:ok, %{kind: 1, id: id, amount: amount}}
    else
      {:error, {:invalid_contract_asset, raw}}
    end
  end

  defp parse_contract_asset(raw), do: {:error, {:invalid_contract_asset, raw}}

  defp parse_world_features(nil),
    do: {:ok, %{parcels: [], protection_regions: [], beacons: [], service_anchors: []}}

  defp parse_world_features(raw) when is_map(raw) do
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

  defp parse_world_features(_), do: {:error, {:invalid_field, :world_features}}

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
      not non_empty_string?(key) or not non_empty_string?(id) -> {:error, {:invalid_beacon, :id}}
      not non_empty_string?(name) -> {:error, {:invalid_beacon, id, :name}}
      core == :invalid -> {:error, {:invalid_beacon, id, :core}}
      landing == :invalid -> {:error, {:invalid_beacon, id, :landing}}
      true ->
        {:ok, %{key: String.trim(key), id: String.trim(id), name: String.trim(name), core: core, landing: landing}}
    end
  end

  defp parse_beacon(_), do: {:error, {:invalid_beacon, :not_a_map}}

  defp parse_npc_service(raw) when is_map(raw) do
    kind = fetch(raw, "service_kind", :service_kind, nil)
    target_id = fetch(raw, "target_id", :target_id, nil)
    label = fetch(raw, "label", :label, nil)
    reach_m = fetch(raw, "reach_m", :reach_m, MmoContracts.Services.default_reach_m())

    with {:ok, parsed_kind} <- MmoContracts.Services.parse_service_kind(kind),
         true <- non_empty_string?(target_id) and byte_size(String.trim(target_id)) <= 64,
         true <- non_empty_string?(label) and byte_size(String.trim(label)) <= 64,
         true <- MmoContracts.Services.valid_reach?(reach_m) do
      {:ok,
       %{
         service_kind: parsed_kind,
         target_id: String.trim(target_id),
         label: String.trim(label),
         reach_m: reach_m * 1.0
       }}
    else
      _ -> {:error, :invalid_npc_service}
    end
  end

  defp parse_npc_service(_), do: {:error, :invalid_npc_service}

  defp parse_service_anchor(raw) when is_map(raw) do
    key = fetch(raw, "key", :key, nil)
    id = fetch(raw, "id", :id, key)
    scene_id = fetch(raw, "scene_id", :scene_id, nil)
    kind = fetch(raw, "service_kind", :service_kind, nil)
    target_id = fetch(raw, "target_id", :target_id, nil)
    label = fetch(raw, "label", :label, nil)
    core = parse_int_vec3(fetch(raw, "core", :core, nil))
    reach_m = fetch(raw, "reach_m", :reach_m, MmoContracts.Services.default_reach_m())

    with {:ok, parsed_kind} <- MmoContracts.Services.parse_service_kind(kind),
         true <- non_empty_string?(key) and non_empty_string?(id),
         true <- is_nil(scene_id) or (is_integer(scene_id) and scene_id > 0),
         true <- non_empty_string?(target_id) and byte_size(String.trim(target_id)) <= 64,
         true <- non_empty_string?(label) and byte_size(String.trim(label)) <= 64,
         true <- core != :invalid,
         true <- MmoContracts.Services.valid_reach?(reach_m) do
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

  # ---- 通用小工具 ----

  defp parse_list(list, fun, _field) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp parse_list(_, _fun, field), do: {:error, {:invalid_field, field}}

  defp parse_org_kind(k) when k in ["nation", :nation], do: :nation
  defp parse_org_kind(k) when k in ["guild", :guild], do: :guild
  defp parse_org_kind(k) when k in ["order", :order], do: :order
  defp parse_org_kind(_), do: :invalid

  defp parse_unit([x, z]) when x in @cell_range and z in @cell_range, do: {:ok, {x, z}}
  defp parse_unit(other), do: {:error, {:invalid_sovereignty_unit, other}}

  defp parse_xz_rect([min_x, min_z, max_x, max_z]),
    do: parse_xz_rect({{min_x, min_z}, {max_x, max_z}})

  defp parse_xz_rect({{min_x, min_z}, {max_x, max_z}})
       when is_integer(min_x) and is_integer(min_z) and is_integer(max_x) and is_integer(max_z) do
    rect = {{min_x, min_z}, {max_x, max_z}}
    {x0, z0} = Sovereignty.cell_of(min_x, min_z)
    {x1, z1} = Sovereignty.cell_of(max_x, max_z)

    cond do
      min_x > max_x or min_z > max_z ->
        {:error, {:inverted_rect, rect}}

      x0 not in @cell_range or x1 not in @cell_range or
        z0 not in @cell_range or z1 not in @cell_range ->
        {:error, {:rect_cell_out_of_range, rect}}

      true ->
        {:ok, rect}
    end
  end

  defp parse_xz_rect(other), do: {:error, {:invalid_xz_rect, other}}

  defp parse_relation(r) when r in ["friendly", :friendly], do: :friendly
  defp parse_relation(r) when r in ["neutral", :neutral], do: :neutral
  defp parse_relation(r) when r in ["hostile", :hostile], do: :hostile
  defp parse_relation(_), do: :invalid

  defp parse_side(s) when s in ["buy", :buy], do: :buy
  defp parse_side(s) when s in ["sell", :sell], do: :sell
  defp parse_side(_), do: :invalid

  defp parse_vec3([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {x * 1.0, y * 1.0, z * 1.0}

  defp parse_vec3({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {x * 1.0, y * 1.0, z * 1.0}

  defp parse_vec3(_), do: :invalid

  defp parse_int_vec3([x, y, z]) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {x, y, z}

  defp parse_int_vec3({x, y, z}) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {x, y, z}

  defp parse_int_vec3(_), do: :invalid

  defp parse_int_vec2([x, z]) when is_integer(x) and is_integer(z), do: {x, z}
  defp parse_int_vec2({x, z}) when is_integer(x) and is_integer(z), do: {x, z}
  defp parse_int_vec2(_), do: :invalid

  defp parse_unit_packs(map) when is_map(map) do
    Enum.reduce_while(map, %{}, fn {k, v}, acc ->
      parsed_k =
        cond do
          is_integer(k) and k > 0 -> {:ok, k}
          is_binary(k) ->
            case Integer.parse(String.trim(k)) do
              {id, ""} when id > 0 -> {:ok, id}
              _ -> :error
            end
          true -> :error
        end

      case {parsed_k, is_integer(v) and v > 0} do
        {{:ok, id}, true} -> {:cont, Map.put(acc, id, v)}
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp parse_unit_packs(_), do: :invalid

  defp check_optional_bool(nil, _field), do: :ok
  defp check_optional_bool(v, _field) when is_boolean(v), do: :ok
  defp check_optional_bool(_, field), do: {:error, {:invalid_field, field}}

  defp check_string_list(list, _field) when is_list(list) do
    if Enum.all?(list, &non_empty_string?/1), do: :ok, else: {:error, :invalid_string_list}
  end

  defp check_string_list(_, field), do: {:error, {:invalid_field, field}}

  defp non_empty_string?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0

  defp fetch(map, str_key, atom_key, default) do
    cond do
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      true -> default
    end
  end
end
