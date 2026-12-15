defmodule WorldServer.Genesis.Preflight do
  @moduledoc """
  全局系统功能（World Genesis）：开服创世清单的启动前交叉一致性校验器（纯函数，信任边界校验一次）。

  在应用创世或开放玩家流量前一次性拦截全部跨系统错配，杜绝带病开服：
  1. 组织唯一性、公会隶属国家合法性、公共行会（`order`）无上级、外交立场端点合法性；
  2. 对层级与手工分区合并后的 `sovereignty_zones` 检查同世界唯一性与主权国家引用合法性；
  3. 执事 NPC 与常驻居民 NPC 唯一性及组织/行会归属合法性；
  4. 市集枢纽唯一性、所属组织存在性、可选 Scene 3D 边界校验；
  5. 全部 `seed_orders` 与 `seed_contracts` 引用的 `asset_id` 必须存在于 `VoxelMaterialCatalog`
     （非空气），且在显式提供 `production_materials` 白名单时必须 100% 落入白名单；
  6. 同枢纽与跨枢纽买卖价差防套利门禁：拦截同枢纽买价 >= 卖价及跨枢纽 NPC 收购价 >= 另一枢纽出售价；
  7. 保护区持有者引用（`guild` / `order` 类型匹配）与地块文件存在性检查。
  """

  alias MmoContracts.VoxelMaterialCatalog
  alias WorldServer.Genesis.Manifest

  @type issue :: %{code: atom(), path: String.t(), message: String.t()}

  @doc """
  执行全部跨系统交叉校验。通过返回 `:ok`，否则返回 `{:error, issues}`（列出全部发现项，便于一次修齐）。

  可选项：
  - `:production_materials` — `MapSet` 或整数列表；若非空，所有挂单/合约引用的材质必须落入此集合；
  - `:scene_bounds` — `%{scene_id => {{min_x, min_y, min_z}, {max_x, max_y, max_z}}}`；
  - `:known_material_ids` — 可选覆盖合法材质集合（默认取 `MmoContracts.VoxelMaterialCatalog`）。
  """
  @spec validate(Manifest.t(), keyword()) :: :ok | {:error, [issue()]}
  def validate(manifest, opts \\ []) when is_map(manifest) do
    known_materials =
      case Keyword.get(opts, :known_material_ids) do
        nil -> catalog_material_ids()
        list -> MapSet.new(list)
      end

    prod_materials =
      case Keyword.get(opts, :production_materials) do
        nil -> nil
        %MapSet{} = set -> if(MapSet.size(set) > 0, do: set, else: nil)
        list when is_list(list) -> if(list != [], do: MapSet.new(list), else: nil)
      end

    scene_bounds = Keyword.get(opts, :scene_bounds, %{})

    {org_map, issues} = validate_orgs(manifest.orgs, [])
    issues = validate_standings(manifest.standings, org_map, issues)

    issues =
      validate_sovereignty_zones(Map.get(manifest, :sovereignty_zones, []), org_map, issues)

    {steward_keys, issues} = validate_stewards(manifest.stewards, org_map, issues)

    issues =
      validate_residents(
        Map.get(manifest, :residents, []),
        org_map,
        known_materials,
        prod_materials,
        issues
      )

    issues = validate_services(manifest, org_map, scene_bounds, issues)
    issues = validate_parties(manifest.parties, issues)

    issues =
      validate_hubs(
        manifest.hubs,
        org_map,
        steward_keys,
        known_materials,
        prod_materials,
        scene_bounds,
        issues
      )

    issues = validate_cross_hub_arbitrage(manifest.hubs, issues)

    issues =
      validate_world_features(manifest.world_features, org_map, manifest.base_dir, issues)

    case Enum.reverse(issues) do
      [] -> :ok
      list -> {:error, list}
    end
  end

  # ---- 组织与立场校验 ----

  defp validate_orgs(orgs, issues) do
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

  defp validate_standings(standings, org_map, issues) do
    Enum.reduce(standings, issues, fn s, errs ->
      errs =
        if Map.has_key?(org_map, s.from) do
          errs
        else
          [issue(:unknown_org_reference, "standings.#{s.from}", "立场起点组织 #{s.from} 未声明") | errs]
        end

      errs =
        if Map.has_key?(org_map, s.to) do
          errs
        else
          [issue(:unknown_org_reference, "standings.#{s.to}", "立场目标组织 #{s.to} 未声明") | errs]
        end

      if s.from == s.to do
        [issue(:self_standing, "standings.#{s.from}", "组织 #{s.from} 不能对自己声明外交立场") | errs]
      else
        errs
      end
    end)
  end

  # ---- 32m 行政主权分区校验 ----

  defp validate_sovereignty_zones(zones, org_map, issues) do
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

  # ---- 执事、常驻居民与队伍校验 ----

  defp validate_stewards(stewards, org_map, issues) do
    {keys, _names, issues} =
      Enum.reduce(stewards, {MapSet.new(), MapSet.new(), issues}, fn st, {kset, nset, errs} ->
        errs =
          if MapSet.member?(kset, st.key),
            do: [issue(:duplicate_steward_key, "stewards.#{st.key}", "重复执事键：#{st.key}") | errs],
            else: errs

        errs =
          if MapSet.member?(nset, st.name),
            do: [issue(:duplicate_steward_name, "stewards.#{st.name}", "重复执事名：#{st.name}") | errs],
            else: errs

        errs =
          if st.org_name != nil and not Map.has_key?(org_map, st.org_name) do
            [
              issue(
                :unknown_org_reference,
                "stewards.#{st.key}",
                "执事 #{st.name} 引用了未声明的组织 #{st.org_name}"
              )
              | errs
            ]
          else
            errs
          end

        {MapSet.put(kset, st.key), MapSet.put(nset, st.name), errs}
      end)

    {keys, issues}
  end

  defp validate_residents(residents, org_map, known_materials, prod_materials, issues) do
    {_, issues} =
      Enum.reduce(residents, {MapSet.new(), issues}, fn r, {seen_names, errs} ->
        path = "residents.#{r.name}"

        errs =
          if MapSet.member?(seen_names, r.name),
            do: [issue(:duplicate_resident_name, path, "重复常驻居民名：#{r.name}") | errs],
            else: errs

        errs =
          case r.org_name do
            nil ->
              errs

            name ->
              case Map.get(org_map, name) do
                %{kind: kind} when kind in [:nation, :guild] ->
                  errs

                %{kind: other} ->
                  [
                    issue(
                      :invalid_resident_org_kind,
                      path,
                      "居民 #{r.name} 的政治组织 #{name} 类型为 #{other}（公共行会请写入 order_names）"
                    )
                    | errs
                  ]

                nil ->
                  [issue(:unknown_org_reference, path, "居民 #{r.name} 引用了未声明的组织 #{name}") | errs]
              end
          end

        errs =
          Enum.reduce(r.order_names, errs, fn order_name, acc ->
            case Map.get(org_map, order_name) do
              %{kind: :order} ->
                acc

              %{kind: other} ->
                [
                  issue(
                    :invalid_order_org_kind,
                    path,
                    "居民 #{r.name} 引用的行会 #{order_name} 类型为 #{other}，必须为 order"
                  )
                  | acc
                ]

              nil ->
                [
                  issue(
                    :unknown_org_reference,
                    path,
                    "居民 #{r.name} 引用了未声明的公共行会 #{order_name}"
                  )
                  | acc
                ]
            end
          end)

        errs =
          case r.genesis_supply do
            %{materials: %{} = mats} ->
              Enum.reduce(Map.keys(mats), errs, fn aid, acc ->
                validate_material_id(aid, known_materials, prod_materials, path, acc)
              end)

            _ ->
              errs
          end

        {MapSet.put(seen_names, r.name), errs}
      end)

    issues
  end

  defp validate_services(m, orgs, scene_bounds, issues) do
    anchors = m.world_features.service_anchors
    hubs = Map.new(m.hubs, &{&1.hub_id, &1.scene_id})

    ids =
      Enum.uniq(
        WorldServer.Topology.configured_scene_ids() ++
          Map.keys(scene_bounds) ++
          Map.values(hubs) ++
          Enum.map(m.residents, & &1.scene_id) ++ Enum.map(anchors, & &1.scene_id)
      )
      |> Enum.reject(&is_nil/1)

    # 居民名在创世时唯一映射到角色 ID。仅明确的单场景部署可接纳旧锚点。

    npcs =
      for r <- m.residents,
          s <- r.services,
          do: {r.scene_id, {r.name, s.service_kind, s.target_id}, s}

    physical = for a <- anchors, do: {a.scene_id, "anchor:" <> a.id, a}
    entries = npcs ++ physical

    issues =
      Enum.reduce(entries, issues, fn {scene, id, s}, errs ->
        path = "services.#{inspect(id)}"

        cond do
          is_nil(scene) and (s.service_kind == :market or length(ids) != 1) ->
            [issue(:missing_service_scene, path, "市集锚点和非单场景锚点必须指定 scene_id") | errs]

          not MmoContracts.Services.valid_endpoint_text?(
            if(is_binary(id),
              do: id,
              else: WorldServer.ServiceDirectory.npc_endpoint_id(18_446_744_073_709_551_615, s)
            ),
            s.target_id,
            s.label
          ) ->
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

    if Map.get(counts, nil, 0) + Enum.max(Map.values(Map.delete(counts, nil)), fn -> 0 end) >
         MmoContracts.Services.max_endpoints(),
       do: [issue(:too_many_endpoints, "services", "场景服务入口过多") | issues],
       else: issues
  end

  defp validate_parties(parties, issues) do
    {_, issues} =
      Enum.reduce(parties, {MapSet.new(), issues}, fn p, {slugs, errs} ->
        if MapSet.member?(slugs, p.slug) do
          {slugs,
           [issue(:duplicate_party_slug, "parties.#{p.slug}", "重复队伍 slug：#{p.slug}") | errs]}
        else
          {MapSet.put(slugs, p.slug), errs}
        end
      end)

    issues
  end

  # ---- 枢纽、盘口挂单与执事合约校验 ----

  defp validate_hubs(
         hubs,
         org_map,
         steward_keys,
         known_materials,
         prod_materials,
         scene_bounds,
         issues
       ) do
    {_, issues} =
      Enum.reduce(hubs, {MapSet.new(), issues}, fn hub, {seen_ids, errs} ->
        path = "hubs.#{hub.hub_id}"

        errs =
          if MapSet.member?(seen_ids, hub.hub_id),
            do: [issue(:duplicate_hub_id, path, "重复枢纽 ID：#{hub.hub_id}") | errs],
            else: errs

        errs =
          cond do
            hub.org_name != nil and not Map.has_key?(org_map, hub.org_name) ->
              [
                issue(
                  :unknown_org_reference,
                  path,
                  "枢纽 #{hub.hub_id} 引用了未声明组织 #{hub.org_name}"
                )
                | errs
              ]

            hub.org_name == nil and hub.org_id == nil ->
              [issue(:missing_hub_org, path, "枢纽 #{hub.hub_id} 必须指定 org_name 或 org_id") | errs]

            true ->
              errs
          end

        errs = validate_hub_bounds(hub, scene_bounds, path, errs)
        errs = validate_seed_orders(hub, known_materials, prod_materials, path, errs)

        errs =
          validate_seed_contracts(hub, steward_keys, known_materials, prod_materials, path, errs)

        {MapSet.put(seen_ids, hub.hub_id), errs}
      end)

    issues
  end

  defp validate_hub_bounds(hub, scene_bounds, path, errs) do
    case Map.get(scene_bounds, hub.scene_id) do
      {{min_x, min_y, min_z}, {max_x, max_y, max_z}} ->
        {x, y, z} = hub.position

        if x >= min_x and x <= max_x and y >= min_y and y <= max_y and z >= min_z and z <= max_z do
          errs
        else
          [
            issue(
              :hub_out_of_scene_bounds,
              path,
              "枢纽 #{hub.hub_id} 坐标 #{inspect(hub.position)} 超出 Scene #{hub.scene_id} 边界"
            )
            | errs
          ]
        end

      _ ->
        errs
    end
  end

  defp validate_seed_orders(hub, known_materials, prod_materials, hub_path, errs) do
    {_, price_book, errs} =
      Enum.reduce(hub.seed_orders, {MapSet.new(), %{}, errs}, fn order, {keys, prices, acc} ->
        path = "#{hub_path}.seed_orders.#{order.seed_key}"

        acc =
          if MapSet.member?(keys, order.seed_key),
            do: [issue(:duplicate_seed_key, path, "重复种子挂单键：#{order.seed_key}") | acc],
            else: acc

        acc = validate_material_id(order.asset_id, known_materials, prod_materials, path, acc)

        book_key = {order.asset_id, order.unit_pack}
        entry = Map.get(prices, book_key, %{max_buy: nil, min_sell: nil})

        updated_entry =
          case order.side do
            :buy -> %{entry | max_buy: max_opt(entry.max_buy, order.unit_price)}
            :sell -> %{entry | min_sell: min_opt(entry.min_sell, order.unit_price)}
          end

        {MapSet.put(keys, order.seed_key), Map.put(prices, book_key, updated_entry), acc}
      end)

    Enum.reduce(price_book, errs, fn {{asset_id, unit_pack},
                                      %{max_buy: max_buy, min_sell: min_sell}},
                                     acc ->
      if max_buy != nil and min_sell != nil and max_buy >= min_sell do
        [
          issue(
            :crossed_seed_spread,
            "#{hub_path}.asset_#{asset_id}",
            "枢纽 #{hub.hub_id} 材质 #{asset_id}(pack=#{unit_pack}) 买价 #{max_buy} >= 卖价 #{min_sell}，存在无限套利印钞漏洞"
          )
          | acc
        ]
      else
        acc
      end
    end)
  end

  # 跨枢纽无风险套利门禁：任意枢纽 A 的 NPC 收购价不得 >= 另一枢纽 B 的 NPC 出售价，防止跨区无限刷 faucet。
  defp validate_cross_hub_arbitrage(hubs, errs) do
    global_book =
      Enum.reduce(hubs, %{}, fn hub, acc ->
        Enum.reduce(hub.seed_orders, acc, fn order, inner ->
          key = {order.asset_id, order.unit_pack}
          entry = Map.get(inner, key, %{max_buy: nil, min_sell: nil})

          updated =
            case order.side do
              :buy ->
                if entry.max_buy == nil or order.unit_price > elem(entry.max_buy, 0),
                  do: %{entry | max_buy: {order.unit_price, hub.hub_id}},
                  else: entry

              :sell ->
                if entry.min_sell == nil or order.unit_price < elem(entry.min_sell, 0),
                  do: %{entry | min_sell: {order.unit_price, hub.hub_id}},
                  else: entry
            end

          Map.put(inner, key, updated)
        end)
      end)

    Enum.reduce(global_book, errs, fn {{asset_id, unit_pack}, entry}, acc ->
      case {entry.max_buy, entry.min_sell} do
        {{buy_p, buy_hub}, {sell_p, sell_hub}}
        when buy_hub != sell_hub and buy_p >= sell_p ->
          [
            issue(
              :cross_hub_seed_arbitrage,
              "hubs.cross_arbitrage.asset_#{asset_id}",
              "跨枢纽套利漏洞：材质 #{asset_id}(pack=#{unit_pack}) 在 #{buy_hub} 收购价 #{buy_p} >= 在 #{sell_hub} 出售价 #{sell_p}"
            )
            | acc
          ]

        _ ->
          acc
      end
    end)
  end

  defp validate_seed_contracts(hub, steward_keys, known_materials, prod_materials, hub_path, errs) do
    {_, errs} =
      Enum.reduce(hub.seed_contracts, {MapSet.new(), errs}, fn c, {keys, acc} ->
        path = "#{hub_path}.seed_contracts.#{c.seed_key}"

        acc =
          if MapSet.member?(keys, c.seed_key),
            do: [issue(:duplicate_seed_key, path, "重复种子合约键：#{c.seed_key}") | acc],
            else: acc

        acc =
          if MapSet.member?(steward_keys, c.steward_key),
            do: acc,
            else: [
              issue(
                :unknown_steward_key,
                path,
                "合约 #{c.seed_key} 引用了未声明的执事键 #{c.steward_key}"
              )
              | acc
            ]

        acc =
          if c.offer_currency == 0 and c.ask_currency == 0 and c.ask_assets == [] do
            [issue(:empty_contract, path, "合约 #{c.seed_key} 至少须包含货币或目标物料") | acc]
          else
            acc
          end

        asset_ids = Enum.map(c.ask_assets, & &1.id)

        acc =
          if length(asset_ids) != length(Enum.uniq(asset_ids)) do
            [issue(:duplicate_contract_asset, path, "合约 #{c.seed_key} 包含重复材质条目") | acc]
          else
            acc
          end

        acc =
          Enum.reduce(asset_ids, acc, fn aid, inner ->
            validate_material_id(aid, known_materials, prod_materials, path, inner)
          end)

        {MapSet.put(keys, c.seed_key), acc}
      end)

    errs
  end

  defp validate_material_id(asset_id, known_materials, prod_materials, path, errs) do
    errs =
      if asset_id > 0 and MapSet.member?(known_materials, asset_id) do
        errs
      else
        [issue(:unknown_material_id, path, "材质 ID #{asset_id} 不在 VoxelMaterialCatalog 中") | errs]
      end

    if prod_materials != nil and not MapSet.member?(prod_materials, asset_id) do
      [
        issue(
          :material_not_in_production_whitelist,
          path,
          "材质 ID #{asset_id} 未纳入 VOXIM_PRODUCTION_MATERIALS 白名单，运行时交易将被 World 拒绝"
        )
        | errs
      ]
    else
      errs
    end
  end

  defp validate_world_features(features, org_map, base_dir, errs) do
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

  defp resolve_path(base_dir, path) do
    if Path.type(path) == :absolute, do: path, else: Path.expand(path, base_dir)
  end

  defp catalog_material_ids do
    VoxelMaterialCatalog.table()
    |> Enum.map(& &1["id"])
    |> Enum.reject(&(&1 == 0))
    |> MapSet.new()
  end

  defp max_opt(nil, v), do: v
  defp max_opt(a, v), do: max(a, v)

  defp min_opt(nil, v), do: v
  defp min_opt(a, v), do: min(a, v)

  defp issue(code, path, message), do: %{code: code, path: path, message: message}
end
