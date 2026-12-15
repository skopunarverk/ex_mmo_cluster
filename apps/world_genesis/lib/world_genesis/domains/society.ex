defmodule WorldGenesis.Domains.Society do
  @moduledoc """
  创世正交域（Society）：国家、公会、跨国中立公共行会（`order`）、外交立场、
  32 m 行政主权分区与 Sekai 层级地理分区合并。
  """

  import WorldGenesis.ParseHelpers

  alias DataService.{Economy, Orders, Orgs, Repo}
  alias DataService.Sovereignty, as: SovereigntyStore
  alias MmoContracts.Sovereignty

  @cell_range -2_147_483_648..2_147_483_647

  # ---- 解析 ----

  @doc "解析 `orgs` 组织清单段。"
  @spec parse_orgs(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_orgs(raw), do: parse_list(raw, &parse_org/1, :orgs)

  @doc "解析 `standings` 外交立场清单段。"
  @spec parse_standings(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_standings(raw), do: parse_list(raw, &parse_standing/1, :standings)

  @doc "解析并合并 `sovereignty_hierarchies` 与手工 `sovereignty_zones`。"
  @spec parse_sovereignty(term(), term(), String.t() | nil) ::
          {:ok, %{hierarchies: [map()], zones: [map()], swallowed: [{String.t(), pos_integer()}]}}
          | {:error, term()}
  def parse_sovereignty(raw_hierarchies, raw_zones, base_dir) do
    with {:ok, hierarchies} <-
           parse_list(raw_hierarchies, &parse_hierarchy/1, :sovereignty_hierarchies),
         :ok <- unique_keys(hierarchies, :world_id, :duplicate_sovereignty_hierarchy),
         {:ok, generated} <-
           parse_list(hierarchies, &load_hierarchy(&1, base_dir), :sovereignty_hierarchies),
         {:ok, explicit} <-
           parse_list(raw_zones, &parse_sovereignty_zone/1, :sovereignty_zones),
         {:ok, occupied} <- index_cells(explicit, :explicit) do
      {zones, swallowed} = merge_zones(List.flatten(generated), explicit, occupied)
      {:ok, %{hierarchies: hierarchies, zones: zones, swallowed: swallowed}}
    end
  end

  @doc "读取已合并去重的分区完整 32 m 单元坐标列表。"
  @spec zone_cells(map()) :: [{integer(), integer()}]
  def zone_cells(%{cells: cells}), do: cells

  # ---- 预检 ----

  @doc "校验 `orgs` 唯一性与上下级类型合法性，返回 `{org_map, issues}`。"
  @spec validate_orgs([map()], [map()]) :: {%{String.t() => map()}, [map()]}
  def validate_orgs(orgs, issues) do
    {org_map, issues} =
      Enum.reduce(orgs, {%{}, issues}, fn org, {acc, errs} ->
        if Map.has_key?(acc, org.name) do
          {acc, [issue(:duplicate_org, "orgs.#{org.name}", "重复声明的组织名称：#{org.name}") | errs]}
        else
          {Map.put(acc, org.name, org), errs}
        end
      end)

    issues =
      Enum.reduce(orgs, issues, fn org, errs ->
        cond do
          org.kind in [:nation, :order] and org.nation_name != nil ->
            [
              issue(
                :nation_with_parent,
                "orgs.#{org.name}",
                "#{org.kind} #{org.name} 不得设置 nation_name"
              )
              | errs
            ]

          org.kind == :guild and org.nation_name != nil ->
            case Map.get(org_map, org.nation_name) do
              %{kind: :nation} ->
                errs

              %{kind: _other} ->
                [
                  issue(
                    :invalid_parent_org_kind,
                    "orgs.#{org.name}",
                    "公会 #{org.name} 的上级 #{org.nation_name} 不是国家"
                  )
                  | errs
                ]

              nil ->
                [
                  issue(
                    :unknown_org_reference,
                    "orgs.#{org.name}",
                    "公会 #{org.name} 引用了未声明的上级国家 #{org.nation_name}"
                  )
                  | errs
                ]
            end

          true ->
            errs
        end
      end)

    {org_map, issues}
  end

  @doc "校验 `standings` 外交端点存在性与非自指。"
  @spec validate_standings([map()], map(), [map()]) :: [map()]
  def validate_standings(standings, org_map, issues) do
    Enum.reduce(standings, issues, fn s, errs ->
      errs =
        if Map.has_key?(org_map, s.from),
          do: errs,
          else: [issue(:unknown_org_reference, "standings.#{s.from}", "立场起点组织 #{s.from} 未声明") | errs]

      errs =
        if Map.has_key?(org_map, s.to),
          do: errs,
          else: [issue(:unknown_org_reference, "standings.#{s.to}", "立场目标组织 #{s.to} 未声明") | errs]

      if s.from == s.to,
        do: [issue(:self_standing, "standings.#{s.from}", "组织 #{s.from} 不能对自己声明外交立场") | errs],
        else: errs
    end)
  end

  @doc "校验 32 m 行政主权分区唯一性与主权国家类型合法性。"
  @spec validate_sovereignty_zones([map()], map(), [map()]) :: [map()]
  def validate_sovereignty_zones(zones, org_map, issues) do
    {_, issues} =
      Enum.reduce(zones, {MapSet.new(), issues}, fn z, {seen, errs} ->
        key = {z.world_id, z.zone_id}
        path = "sovereignty_zones.#{z.world_id}.#{z.zone_id}"

        errs =
          if MapSet.member?(seen, key),
            do: [
              issue(:duplicate_sovereignty_zone, path, "世界 #{z.world_id} 重复声明分区 ID #{z.zone_id}")
              | errs
            ],
            else: errs

        errs =
          case z.sovereign_name do
            nil ->
              errs

            sov_name ->
              case Map.get(org_map, sov_name) do
                %{kind: :nation} ->
                  errs

                %{kind: other} ->
                  [
                    issue(
                      :invalid_sovereign_org_kind,
                      path,
                      "分区 #{z.name} 主权政体 #{sov_name} 类型为 #{other}，必须为 nation"
                    )
                    | errs
                  ]

                nil ->
                  [
                    issue(
                      :unknown_org_reference,
                      path,
                      "分区 #{z.name} 引用了未声明的主权国家 #{sov_name}"
                    )
                    | errs
                  ]
              end
          end

        {MapSet.put(seen, key), errs}
      end)

    issues
  end

  # ---- 收敛 ----

  @doc "幂等收敛国家、公会、公共行会、税率、外交立场与一次性组织启动金库。"
  @spec converge_orgs(String.t(), [map()], [map()]) :: {map(), map(), map()}
  def converge_orgs(world_pack, orgs, standings) do
    nations = Enum.filter(orgs, &(&1.kind == :nation))
    guilds = Enum.filter(orgs, &(&1.kind == :guild))
    orders = Enum.filter(orgs, &(&1.kind == :order))

    {org_ids, org_kinds} =
      Enum.reduce(nations, {%{}, %{}}, fn org, {ids, kinds} ->
        {:ok, row} = Orgs.ensure_nation(org.name)
        apply_org_extras(world_pack, row.id, org)
        {Map.put(ids, org.name, row.id), Map.put(kinds, org.name, :nation)}
      end)

    {org_ids, org_kinds} =
      Enum.reduce(guilds, {org_ids, org_kinds}, fn org, {ids, kinds} ->
        nation_id = if org.nation_name, do: Map.fetch!(ids, org.nation_name), else: nil
        {:ok, row} = Orgs.ensure_guild(org.name, nation_id)
        apply_org_extras(world_pack, row.id, org)
        {Map.put(ids, org.name, row.id), Map.put(kinds, org.name, :guild)}
      end)

    {org_ids, org_kinds} =
      Enum.reduce(orders, {org_ids, org_kinds}, fn org, {ids, kinds} ->
        {:ok, row} = Orders.ensure_order(org.name)
        apply_org_extras(world_pack, row.id, org)
        {Map.put(ids, org.name, row.id), Map.put(kinds, org.name, :order)}
      end)

    Enum.each(standings, fn s ->
      from_id = Map.fetch!(org_ids, s.from)
      to_id = Map.fetch!(org_ids, s.to)
      {:ok, _} = Orgs.put_standing(from_id, to_id, s.relation, s.locked, s.source)
    end)

    report = %{
      total: map_size(org_ids),
      nations: length(nations),
      guilds: length(guilds),
      orders: length(orders),
      standings: length(standings),
      ids: org_ids
    }

    {org_ids, org_kinds, report}
  end

  @doc "幂等收敛 32 m 行政主权分区与单元网格，并同步刷新运行中的 `WorldServer.Sovereignty` ETS。"
  @spec converge_sovereignty(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def converge_sovereignty(manifest, org_ids, opts) do
    zones = manifest.sovereignty_zones
    sov_server = Keyword.get(opts, :sovereignty_server, WorldServer.Sovereignty)
    use_server? = alive_server?(sov_server)

    {seed, clear} =
      if use_server? do
        {&WorldServer.Sovereignty.seed_zone_with_cells(sov_server, &1, &2),
         &WorldServer.Sovereignty.replace_zone_cells(sov_server, &1, &2, [])}
      else
        {&SovereigntyStore.seed_zone_with_cells/2,
         &SovereigntyStore.replace_zone_cells(&1, &2, [])}
      end

    report = %{zones: length(zones), cells: 0, hierarchies: manifest.sovereignty_hierarchies}

    Enum.reduce_while(zones, {:ok, report}, fn z, {:ok, acc} ->
      owner = if z.sovereign_name, do: Map.fetch!(org_ids, z.sovereign_name)
      attrs = Map.take(z, [:world_id, :zone_id, :name, :security_tier, :tax_bps, :land_policy])
      cells = zone_cells(z)

      case seed.(Map.put(attrs, :sovereign_id, owner), cells) do
        {:ok, _} ->
          {:cont, {:ok, %{acc | cells: acc.cells + length(cells)}}}

        {:error, {stage, reason}} ->
          {:halt, {:error, {:sovereignty_zone_failed, z.world_id, z.zone_id, stage, reason}}}
      end
    end)
    |> case do
      {:ok, _} = result ->
        Enum.reduce_while(manifest.swallowed_sovereignty_zones, result, fn {world, id}, acc ->
          case clear.(world, id) do
            {:ok, _} ->
              {:cont, acc}

            {:error, :zone_not_found} ->
              {:cont, acc}

            {:error, reason} ->
              {:halt,
               {:error, {:sovereignty_zone_failed, world, id, :clear_swallowed_zone, reason}}}
          end
        end)

      {:error, _} = error ->
        error
    end
  end

  @doc "只读审计当前全服组织、公共行会与主权分区数量。"
  @spec audit() :: map()
  def audit do
    org_rows = Orgs.list_all()

    [[sovereignty_zones_count]] =
      Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM sovereignty_zones", []).rows

    [[sovereignty_cells_count]] =
      Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM sovereignty_zone_cells", []).rows

    %{
      org_rows: org_rows,
      orgs_count: length(org_rows),
      orders_count: Enum.count(org_rows, &(&1.kind == "order")),
      sovereignty_zones_count: sovereignty_zones_count,
      sovereignty_cells_count: sovereignty_cells_count
    }
  end

  # ---- 内部解析实现 ----

  defp apply_org_extras(world_pack, org_id, org) do
    {:ok, _} = Orgs.set_tax_bps(org_id, org.tax_bps)

    if org.initial_treasury > 0 do
      {:ok, _} =
        Economy.grant(
          "genesis:org_treasury:#{world_pack}:#{org.name}",
          {:org, org_id},
          org.initial_treasury,
          %{world_pack: world_pack, org_name: org.name}
        )
    end
  end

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

  defp zone_text?(value) do
    non_empty_string?(value) and not String.contains?(value, <<0>>) and
      length(String.codepoints(String.trim(value))) <= 255
  end

  @hierarchy_levels ~w(outpost territory district sector region)

  defp parse_hierarchy(raw) when is_map(raw) do
    world_id = fetch(raw, "world_id", :world_id, nil)
    file = fetch(raw, "file", :file, nil)
    level = fetch(raw, "level", :level, "territory")

    cond do
      not zone_text?(world_id) -> {:error, {:invalid_sovereignty_hierarchy, :world_id}}
      not non_empty_string?(file) -> {:error, {:invalid_sovereignty_hierarchy, :file}}
      level not in @hierarchy_levels -> {:error, {:invalid_sovereignty_hierarchy, :level, level}}
      true -> {:ok, %{world_id: String.trim(world_id), file: String.trim(file), level: level}}
    end
  end

  defp parse_hierarchy(_), do: {:error, {:invalid_sovereignty_hierarchy, :not_a_map}}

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
              {:halt,
               {:error, {:overlapping_sovereignty_zone_cells, zone.world_id, id, zone.zone_id, cell}}}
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

    generated =
      for zone <- generated do
        units = Enum.reject(zone.units, &Map.has_key?(occupied, {zone.world_id, &1}))
        %{zone | units: units, cells: units}
      end

    {overridden, remaining} = Enum.split_with(generated, &MapSet.member?(replaced, key.(&1)))
    inherited = Map.new(overridden, &{key.(&1), &1.units})
    {swallowed, active} = Enum.split_with(remaining, &(&1.units == []))
    {active ++ inherit_units(explicit, inherited), Enum.map(swallowed, key)}
  end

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

  defp parse_org_kind(k) when k in ["nation", :nation], do: :nation
  defp parse_org_kind(k) when k in ["guild", :guild], do: :guild
  defp parse_org_kind(k) when k in ["order", :order], do: :order
  defp parse_org_kind(_), do: :invalid

  defp parse_relation(r) when r in ["friendly", :friendly], do: :friendly
  defp parse_relation(r) when r in ["neutral", :neutral], do: :neutral
  defp parse_relation(r) when r in ["hostile", :hostile], do: :hostile
  defp parse_relation(_), do: :invalid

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
end
