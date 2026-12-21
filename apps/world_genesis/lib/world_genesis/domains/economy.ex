defmodule WorldGenesis.Domains.Economy do
  @moduledoc """
  创世正交域（Economy）：官方执事 NPC、多枢纽市集配置、分层 NPC 种子挂单、
  周期委托合约、跨枢纽无风险防套利校验与全局零和账本审计。
  """

  import WorldGenesis.ParseHelpers

  alias DataService.{CharacterStore, Economy, Orders, Orgs, Repo}

  # ---- 解析 ----

  @doc "解析 `stewards` 官方执事列表。"
  @spec parse_stewards(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_stewards(raw), do: parse_list(raw, &parse_steward/1, :stewards)

  @doc "解析 `hubs` 市集枢纽及挂单/合约模板。"
  @spec parse_hubs(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_hubs(raw), do: parse_list(raw, &parse_hub/1, :hubs)

  # ---- 预检 ----

  @doc "校验执事键/名唯一性与组织存在性，返回 `{steward_keys, issues}`。"
  @spec validate_stewards([map()], map(), [map()]) :: {MapSet.t(), [map()]}
  def validate_stewards(stewards, org_map, issues) do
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

  @doc "校验全部市集枢纽、材质白名单、同枢纽买卖价差与执事合约引用。"
  @spec validate_hubs([map()], map(), MapSet.t(), MapSet.t(), MapSet.t() | nil, map(), [map()]) ::
          [map()]
  def validate_hubs(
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

    validate_cross_hub_arbitrage(hubs, issues)
  end

  @doc "校验材质 ID 属于目录且落入 `VOXIM_PRODUCTION_MATERIALS` 白名单。"
  @spec validate_material_id(integer(), MapSet.t(), MapSet.t() | nil, String.t(), [map()]) ::
          [map()]
  def validate_material_id(asset_id, known_materials, prod_materials, path, errs) do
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

  # ---- 收敛 ----

  @doc "幂等收敛官方执事 NPC 角色及其组织/公共行会归属。"
  @spec converge_stewards([map()], map(), map()) :: {map(), map()}
  def converge_stewards(stewards, org_ids, org_kinds) do
    cids =
      Enum.reduce(stewards, %{}, fn st, acc ->
        {:ok, char} = CharacterStore.ensure_npc(st.name)

        if st.org_name do
          org_id = Map.fetch!(org_ids, st.org_name)

          case Map.fetch!(org_kinds, st.org_name) do
            :order -> {:ok, _} = Orders.register(char.id, org_id)
            _ -> {:ok, _} = Orgs.join(char.id, org_id)
          end
        end

        Map.put(acc, st.key, char.id)
      end)

    {cids, %{total: map_size(cids), cids: cids}}
  end

  @doc "解析并写入运行期市集枢纽与执事种子合约配置，立即执行一次补单。"
  @spec converge_hubs([map()], map(), map(), DateTime.t()) :: %{
          hubs_configured: non_neg_integer(),
          market_seed: map()
        }
  def converge_hubs(hubs, org_ids, steward_cids, now) do
    {resolved_hubs, resolved_contracts} =
      Enum.reduce(hubs, {%{}, %{}}, fn hub, {hub_acc, contract_acc} ->
        resolved_org_id =
          cond do
            hub.org_name != nil -> Map.fetch!(org_ids, hub.org_name)
            hub.org_id != nil -> hub.org_id
            true -> nil
          end

        resolved_hub = %{
          hub_id: hub.hub_id,
          name: hub.name,
          scene_id: hub.scene_id,
          org_id: resolved_org_id,
          org_name: hub.org_name,
          position: hub.position,
          radius_m: hub.radius_m,
          broker_fee_bps: hub.broker_fee_bps,
          sales_tax_bps: hub.sales_tax_bps,
          org_fee_share_bps: hub.org_fee_share_bps,
          unit_packs: hub.unit_packs,
          seed_orders: hub.seed_orders
        }

        resolved_contracts =
          Enum.map(hub.seed_contracts, fn c ->
            %{
              seed_key: c.seed_key,
              title: c.title,
              issuer_cid: Map.fetch!(steward_cids, c.steward_key),
              offer_currency: c.offer_currency,
              ask_currency: c.ask_currency,
              ask_assets: c.ask_assets,
              ttl_hours: c.ttl_hours
            }
          end)

        next_contracts =
          if resolved_contracts == [],
            do: contract_acc,
            else: Map.put(contract_acc, hub.hub_id, resolved_contracts)

        {Map.put(hub_acc, hub.hub_id, resolved_hub), next_contracts}
      end)

    Application.put_env(:character_server, :market_hubs, resolved_hubs)
    Application.put_env(:character_server, :market_seed_contracts, resolved_contracts)

    seed_report = CharacterServer.Market.seed_all_hubs_with_report(now: now)
    %{hubs_configured: map_size(resolved_hubs), market_seed: seed_report}
  end

  @doc "只读审计全部枢纽的活跃种子挂单、执事合约、白名单匹配与全局零和账本。"
  @spec audit(MapSet.t(), MapSet.t() | nil) :: %{hubs: [map()], economy_audit: map()}
  def audit(org_id_set, prod_set) do
    hub_stats =
      Enum.map(CharacterServer.Market.hubs(), fn {hub_id, hub} ->
        [[open_seed_orders]] =
          Ecto.Adapters.SQL.query!(
            Repo,
            "SELECT count(*) FROM market_orders WHERE hub_id = $1 AND owner_kind = 'npc_seed' AND status = 'open'",
            [hub_id]
          ).rows

        [[open_seed_contracts]] =
          Ecto.Adapters.SQL.query!(
            Repo,
            "SELECT count(*) FROM economy_contracts WHERE hub_id = $1 AND seed_key IS NOT NULL AND status = 'open'",
            [hub_id]
          ).rows

        configured_assets =
          hub
          |> Map.get(:seed_orders, [])
          |> Enum.map(& &1.asset_id)
          |> Enum.uniq()

        missing_from_prod =
          if prod_set == nil,
            do: [],
            else: Enum.reject(configured_assets, &MapSet.member?(prod_set, &1))

        %{
          hub_id: hub_id,
          name: hub.name,
          scene_id: hub.scene_id,
          org_id: hub.org_id,
          org_exists: hub.org_id != nil and MapSet.member?(org_id_set, hub.org_id),
          open_seed_orders: open_seed_orders,
          open_seed_contracts: open_seed_contracts,
          missing_production_materials: missing_from_prod
        }
      end)

    %{hubs: hub_stats, economy_audit: Economy.audit_zero_sum()}
  end

  # ---- 内部解析与校验辅助 ----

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

      not (is_integer(broker_fee_bps) and broker_fee_bps in 0..10_000) ->
        {:error, {:invalid_hub, hub_id, :broker_fee_bps}}

      not (is_integer(sales_tax_bps) and sales_tax_bps in 0..10_000) ->
        {:error, {:invalid_hub, hub_id, :sales_tax_bps}}

      not (is_integer(org_fee_share_bps) and org_fee_share_bps in 0..10_000) ->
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
      not non_empty_string?(seed_key) -> {:error, {:invalid_seed_order, :seed_key}}
      side == :invalid -> {:error, {:invalid_seed_order, seed_key, :side}}
      asset_kind != 1 -> {:error, {:invalid_seed_order, seed_key, :asset_kind}}
      not (is_integer(asset_id) and asset_id > 0) -> {:error, {:invalid_seed_order, seed_key, :asset_id}}
      not (is_integer(unit_pack) and unit_pack > 0) -> {:error, {:invalid_seed_order, seed_key, :unit_pack}}
      not (is_integer(unit_price) and unit_price > 0) -> {:error, {:invalid_seed_order, seed_key, :unit_price}}
      not (is_integer(target_qty) and target_qty > 0) -> {:error, {:invalid_seed_order, seed_key, :target_qty}}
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
      not non_empty_string?(seed_key) -> {:error, {:invalid_seed_contract, :seed_key}}
      not non_empty_string?(steward_key) -> {:error, {:invalid_seed_contract, seed_key, :steward_key}}
      not (is_integer(offer_currency) and offer_currency >= 0) -> {:error, {:invalid_seed_contract, seed_key, :offer_currency}}
      not (is_integer(ask_currency) and ask_currency >= 0) -> {:error, {:invalid_seed_contract, seed_key, :ask_currency}}
      not (is_integer(ttl_hours) and ttl_hours in 1..168) -> {:error, {:invalid_seed_contract, seed_key, :ttl_hours}}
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

    if kind == 1 and is_integer(id) and id > 0 and is_integer(amount) and amount > 0,
      do: {:ok, %{kind: 1, id: id, amount: amount}},
      else: {:error, {:invalid_contract_asset, raw}}
  end

  defp parse_contract_asset(raw), do: {:error, {:invalid_contract_asset, raw}}

  defp parse_side(s) when s in ["buy", :buy], do: :buy
  defp parse_side(s) when s in ["sell", :sell], do: :sell
  defp parse_side(_), do: :invalid

  defp parse_unit_packs(map) when is_map(map) do
    Enum.reduce_while(map, %{}, fn {k, v}, acc ->
      parsed_k =
        cond do
          is_integer(k) and k > 0 ->
            {:ok, k}

          is_binary(k) ->
            case Integer.parse(String.trim(k)) do
              {id, ""} when id > 0 -> {:ok, id}
              _ -> :error
            end

          true ->
            :error
        end

      case {parsed_k, is_integer(v) and v > 0} do
        {{:ok, id}, true} -> {:cont, Map.put(acc, id, v)}
        _ -> {:halt, :invalid}
      end
    end)
  end

  defp parse_unit_packs(_), do: :invalid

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

        updated =
          case order.side do
            :buy -> %{entry | max_buy: max_opt(entry.max_buy, order.unit_price)}
            :sell -> %{entry | min_sell: min_opt(entry.min_sell, order.unit_price)}
          end

        {MapSet.put(keys, order.seed_key), Map.put(prices, book_key, updated), acc}
      end)

    Enum.reduce(price_book, errs, fn {{asset_id, unit_pack}, %{max_buy: max_buy, min_sell: min_sell}},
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

  # 跨枢纽无风险套利门禁：任意枢纽 A 的 NPC 收购价不得 >= 另一枢纽 B 的 NPC 出售价。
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
          if c.offer_currency == 0 and c.ask_currency == 0 and c.ask_assets == [],
            do: [issue(:empty_contract, path, "合约 #{c.seed_key} 至少须包含货币或目标物料") | acc],
            else: acc

        asset_ids = Enum.map(c.ask_assets, & &1.id)

        acc =
          if length(asset_ids) != length(Enum.uniq(asset_ids)),
            do: [issue(:duplicate_contract_asset, path, "合约 #{c.seed_key} 包含重复材质条目") | acc],
            else: acc

        acc =
          Enum.reduce(asset_ids, acc, fn aid, inner ->
            validate_material_id(aid, known_materials, prod_materials, path, inner)
          end)

        {MapSet.put(keys, c.seed_key), acc}
      end)

    errs
  end

  defp max_opt(nil, v), do: v
  defp max_opt(a, v), do: max(a, v)

  defp min_opt(nil, v), do: v
  defp min_opt(a, v), do: min(a, v)
end
