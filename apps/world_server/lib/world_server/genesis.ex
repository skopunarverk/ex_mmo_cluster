defmodule WorldServer.Genesis do
  @moduledoc """
  全局系统功能（World Genesis）：全新开服声明式、幂等创世引导编排器。

  按严格 DAG 顺序收敛全服初始数据，所有步骤均以自然键幂等执行，绝不覆盖玩家历史变更：
  1. 解析清单并执行 `WorldServer.Genesis.Preflight` 启动前交叉校验（有错即显式失败，不带病开服）；
  2. 收敛账号注册策略与一次性初始邀请码批次（Genesis-Once）；
  3. 收敛国家、公会、非排他公共行会（`orgs` `nation`/`guild`/`order`）、税率、外交立场（`org_standings`）与一次性组织启动金库；
  4. 收敛 32 m 国家行政主权分区与网格（`sovereignty_zones` / `sovereignty_zone_cells`，并同步进存活的 `WorldServer.Sovereignty` ETS 索引）；
  5. 收敛官方执事 NPC 角色、声明式常驻居民（`npc_specs` + 一次性运营资金 + 可选 `genesis_supply` 物资）与创世队伍（`parties`）；
  6. 解析各枢纽 `org_name -> org_id`，写入运行时 `:world_server, :market_hubs` 与
     `:world_server, :market_seed_contracts`，立即执行 `WorldServer.Market.seed_all_hubs_with_report/1`；
  7. （若运行中提供 `VoxelRegion.World`）按 Genesis-Once 语义安装初始地块、安全区/行会飞地保护区与公共传送信标；
  8. 执行 `DataService.Economy.audit_zero_sum/0` 守恒自检并输出结构化 `report`。

  提供等价 CLI 诊断面 `audit/1` 供运维/自动化验收直接读取全服就绪状态。
  """

  require Logger

  alias DataService.{
    AccountStore,
    CharacterStore,
    CityProjects,
    Economy,
    NpcSpecs,
    Orders,
    Orgs,
    Repo
  }

  alias DataService.Sovereignty, as: SovereigntyStore
  alias WorldServer.Genesis.{Manifest, Preflight}

  @invite_alphabet "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

  @doc """
  执行创世引导，失败时抛出带完整诊断信息的 `RuntimeError`（供发布启动门禁使用）。

  `source` 可为 JSON 文件路径（binary）或已解码 map。
  """
  @spec bootstrap!(String.t() | map(), keyword()) :: map()
  def bootstrap!(source, opts \\ []) do
    case bootstrap(source, opts) do
      {:ok, report} ->
        report

      {:error, reason} ->
        raise "world_genesis_failed: #{inspect(reason, pretty: true)}"
    end
  end

  @doc """
  执行创世引导，返回 `{:ok, report}` 或 `{:error, reason}`。

  可选项：
  - `:production_materials` — 覆盖校验用可交易材质白名单（默认读取 `:voxel_region, :production_materials` 或 `VOXIM_PRODUCTION_MATERIALS`）；
  - `:scene_bounds` — `%{scene_id => {{x0,y0,z0}, {x1,y1,z1}}}`；
  - `:world` — 可选 `VoxelRegion.World` 进程（提供时应用 `world_features` 与居民 `genesis_supply`）；
  - `:sovereignty_server` — 可选 `WorldServer.Sovereignty` 进程（默认 `WorldServer.Sovereignty`）；
  - `:party_server` — 可选 `WorldServer.Party` 进程（默认 `WorldServer.Party`）；
  - `:now` — 注入确定性时间戳（测试用）。
  """
  @spec bootstrap(String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def bootstrap(source, opts \\ []) do
    with {:ok, manifest} <- load_manifest(source, opts),
         :ok <- Preflight.validate(manifest, preflight_opts(opts)),
         now = Keyword.get(opts, :now, DateTime.utc_now()),
         auth_report = apply_auth(manifest.auth, DateTime.to_unix(now, :second)),
         {org_ids, org_kinds, org_report} =
           apply_orgs(manifest.world_pack, manifest.orgs, manifest.standings),
         {:ok, sovereignty_report} <- apply_sovereignty_zones(manifest, org_ids, opts) do
      {steward_cids, steward_report} = apply_stewards(manifest.stewards, org_ids, org_kinds)

      resident_report =
        apply_residents(manifest.world_pack, manifest.residents, org_ids, opts)

      party_report = apply_parties(manifest.parties, opts)

      {resolved_hubs, resolved_contracts} =
        build_hub_configs(manifest.hubs, org_ids, steward_cids)

      Application.put_env(:world_server, :market_hubs, resolved_hubs)
      Application.put_env(:world_server, :market_seed_contracts, resolved_contracts)

      manifest.residents
      |> build_npc_service_bindings(resident_report.cids)
      |> WorldServer.ServiceDirectory.put_npc_bindings()

      seed_report = WorldServer.Market.seed_all_hubs_with_report(now: now)
      world_report = apply_world_features(manifest.world_features, org_ids, manifest.base_dir, opts)
      economy_audit = Economy.audit_zero_sum()

      report = %{
        world_pack: manifest.world_pack,
        auth: auth_report,
        orgs: org_report,
        sovereignty: sovereignty_report,
        stewards: steward_report,
        residents: resident_report,
        parties: party_report,
        hubs_configured: map_size(resolved_hubs),
        market_seed: seed_report,
        world_features: world_report,
        economy_audit: economy_audit
      }

      if economy_audit.total_balance != 0 or economy_audit.tx_imbalanced_count != 0 or
           economy_audit.orphan_escrows != 0 do
        {:error, {:economy_audit_failed, economy_audit}}
      else
        Logger.info(
          "world_genesis_ready world_pack=#{manifest.world_pack} orgs=#{org_report.total} " <>
            "zones=#{sovereignty_report.zones} cells=#{sovereignty_report.cells} " <>
            "hierarchies=#{inspect(sovereignty_report.hierarchies)} stewards=#{steward_report.total} " <>
            "residents=#{resident_report.total} hubs=#{report.hubs_configured} " <>
            "seed_orders=#{seed_report.orders} seed_contracts_created=#{seed_report.contracts.created} " <>
            "seed_contracts_refreshed=#{seed_report.contracts.refreshed}"
        )

        {:ok, report}
      end
    end
  end

  @doc """
  只读 CLI 诊断面：汇总当前全服初始数据与运行就绪度（供运维/自动化验收检查）。
  """
  @spec audit(keyword()) :: map()
  def audit(opts \\ []) do
    hubs = WorldServer.Market.hubs()
    prod_set = resolve_production_materials(opts)

    org_rows = Orgs.list_all()
    org_id_set = MapSet.new(org_rows, & &1.id)
    orders_count = Enum.count(org_rows, &(&1.kind == "order"))

    [[sovereignty_zones_count]] =
      Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM sovereignty_zones", []).rows

    [[sovereignty_cells_count]] =
      Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM sovereignty_zone_cells", []).rows

    npc_specs_count = length(NpcSpecs.list())

    hub_stats =
      Enum.map(hubs, fn {hub_id, hub} ->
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
          if prod_set == nil do
            []
          else
            Enum.reject(configured_assets, &MapSet.member?(prod_set, &1))
          end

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

    economy_audit = Economy.audit_zero_sum()

    %{
      auth_invite_required: AccountStore.policy(),
      orgs_count: length(org_rows),
      orders_count: orders_count,
      sovereignty_zones_count: sovereignty_zones_count,
      sovereignty_cells_count: sovereignty_cells_count,
      npc_specs_count: npc_specs_count,
      hubs: hub_stats,
      city_projects_count: length(CityProjects.list_all()),
      economy_audit: economy_audit,
      ok:
        economy_audit.ok and
          Enum.all?(hub_stats, fn h ->
            h.org_exists and h.open_seed_orders > 0 and h.missing_production_materials == []
          end)
    }
  end

  # ---- 内部步骤实现 ----

  defp load_manifest(path, _opts) when is_binary(path), do: Manifest.load_file(path)

  defp load_manifest(map, opts) when is_map(map),
    do: Manifest.parse(map, Keyword.take(opts, [:base_dir]))

  defp load_manifest(other, _opts), do: {:error, {:invalid_genesis_source, other}}

  defp preflight_opts(opts) do
    prod = resolve_production_materials(opts)

    []
    |> maybe_kw(:production_materials, prod)
    |> maybe_kw(:scene_bounds, Keyword.get(opts, :scene_bounds))
    |> maybe_kw(:known_material_ids, Keyword.get(opts, :known_material_ids))
  end

  defp resolve_production_materials(opts) do
    case Keyword.fetch(opts, :production_materials) do
      {:ok, nil} ->
        nil

      {:ok, %MapSet{} = set} ->
        if MapSet.size(set) > 0, do: set, else: nil

      {:ok, list} when is_list(list) ->
        if list != [], do: MapSet.new(list), else: nil

      :error ->
        case Application.get_env(:voxel_region, :production_materials) do
          list when is_list(list) and list != [] ->
            MapSet.new(list)

          _ ->
            case System.get_env("VOXIM_PRODUCTION_MATERIALS") do
              raw when is_binary(raw) and raw != "" ->
                raw
                |> String.split(",", trim: true)
                |> Enum.flat_map(fn item ->
                  case Integer.parse(String.trim(item)) do
                    {id, ""} when id > 0 -> [id]
                    _ -> []
                  end
                end)
                |> MapSet.new()

              _ ->
                nil
            end
        end
    end
  end

  # Stage 2: Auth 注册策略与一次性初始邀请批次（Genesis-Once）。
  defp apply_auth(nil, _now_unix), do: %{configured: false}

  defp apply_auth(auth, now_unix) do
    policy_changed =
      if is_boolean(auth.invite_required) and AccountStore.policy() != auth.invite_required do
        :ok = AccountStore.set_policy(auth.invite_required, "genesis", now_unix)
        true
      else
        false
      end

    invites_created =
      case auth.initial_invites do
        nil ->
          0

        inv ->
          existing =
            Ecto.Adapters.SQL.query!(
              Repo,
              "SELECT count(*) FROM auth_invites WHERE batch = $1",
              [inv.batch]
            ).rows

          case existing do
            [[count]] when count > 0 ->
              0

            _ ->
              expires_at =
                if is_integer(inv.ttl_days),
                  do: now_unix + inv.ttl_days * 86_400,
                  else: nil

              codes = inv.codes || for(_ <- 1..inv.count, do: random_invite_code())

              records =
                Enum.map(codes, fn code ->
                  normalized = code |> String.trim() |> String.upcase() |> String.replace("-", "")

                  %{
                    id: Ecto.UUID.generate(),
                    digest: :crypto.hash(:sha256, normalized),
                    hint: code
                  }
                end)

              :ok =
                AccountStore.create_invites(
                  records,
                  "genesis",
                  inv.batch,
                  expires_at,
                  now_unix,
                  inv.max_uses
                )

              length(records)
          end
      end

    admins_granted =
      Enum.count(auth.admin_emails, fn email ->
        normalized = email |> String.trim() |> String.downcase()

        case AccountStore.grant_admin(normalized, true, "genesis", now_unix) do
          :ok -> true
          {:error, :not_found} -> false
          _ -> false
        end
      end)

    %{
      configured: true,
      invite_required: AccountStore.policy(),
      policy_changed: policy_changed,
      invites_created: invites_created,
      admins_granted: admins_granted
    }
  end

  # Stage 3: 国家、公会、非排他公共行会（order）、税率、外交立场与一次性启动金库。
  defp apply_orgs(world_pack, orgs, standings) do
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

    {org_ids, org_kinds,
     %{
       total: map_size(org_ids),
       nations: length(nations),
       guilds: length(guilds),
       orders: length(orders),
       standings: length(standings),
       ids: org_ids
     }}
  end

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

  # Stage 4: 32m 国家主权分区与网格（幂等落 PG 并同步进存活的 WorldServer.Sovereignty ETS）。
  defp apply_sovereignty_zones(manifest, org_ids, opts) do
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
      cells = Manifest.zone_cells(z)

      case seed.(Map.put(attrs, :sovereign_id, owner), cells) do
        {:ok, _} ->
          {:cont, {:ok, %{acc | cells: acc.cells + length(cells)}}}

        {:error, {stage, reason}} ->
          {:halt, {:error, {:sovereignty_zone_failed, z.world_id, z.zone_id, stage, reason}}}
      end
    end)
    |> case do
      {:ok, _} = result ->
        # 手工区已接管重叠格。只清理被吞没区仍持有的历史格，新库不创建空区。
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

  # Stage 5a: 官方执事 NPC（真实 character 行 + 组织或公共行会归属）。
  defp apply_stewards(stewards, org_ids, org_kinds) do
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

  # Stage 5b: 声明式常驻居民 NPC（npc_specs + 组织/行会 + 一次性资金 + 可选创世物资）。
  defp apply_residents(_world_pack, [], _org_ids, _opts),
    do: %{total: 0, funded: 0, supplied: 0, cids: %{}}

  defp apply_residents(world_pack, residents, org_ids, opts) do
    world = Keyword.get(opts, :world) || Process.whereis(VoxelRegion.World)
    prod_set = resolve_production_materials(opts)

    Enum.reduce(residents, %{total: 0, funded: 0, supplied: 0, cids: %{}}, fn r, acc ->
      {:ok, char} = CharacterStore.ensure_npc(r.name)

      if r.org_name do
        {:ok, _} = Orgs.join(char.id, Map.fetch!(org_ids, r.org_name))
      end

      Enum.each(r.order_names, fn order_name ->
        {:ok, _} = Orders.register(char.id, Map.fetch!(org_ids, order_name))
      end)

      :ok =
        NpcSpecs.upsert(char.id, %{
          scene_id: r.scene_id,
          spawn: r.spawn,
          brain: r.brain,
          params: r.params
        })

      funded_inc =
        if r.initial_currency > 0 do
          {:ok, _} =
            Economy.grant(
              "genesis:npc_wallet:#{world_pack}:#{r.name}",
              {:character, char.id},
              r.initial_currency,
              %{world_pack: world_pack, npc_name: r.name}
            )

          1
        else
          0
        end

      supplied_inc =
        case {r.genesis_supply, world} do
          {%{supply_id: sid, materials: %{} = mats}, w} when not is_nil(w) and map_size(mats) > 0 ->
            {:ok, _} = VoxelRegion.World.material_supply(w, char.id, sid, mats)
            1

          {%{supply_id: sid, units_per_material: units}, w}
          when not is_nil(w) and is_integer(units) and units > 0 ->
            mat_ids =
              if prod_set != nil do
                MapSet.to_list(prod_set)
              else
                VoxelRegion.World.material_balances(w, char.id) |> Enum.map(& &1.material)
              end

            if mat_ids != [] do
              grants = Map.new(mat_ids, &{&1, units})
              {:ok, _} = VoxelRegion.World.material_supply(w, char.id, sid, grants)
              1
            else
              0
            end

          _ ->
            0
        end

      %{
        total: acc.total + 1,
        funded: acc.funded + funded_inc,
        supplied: acc.supplied + supplied_inc,
        cids: Map.put(acc.cids, r.name, char.id)
      }
    end)
  end

  defp apply_parties([], _opts), do: %{configured: 0, ensured: 0}

  defp apply_parties(parties, opts) do
    party_server = Keyword.get(opts, :party_server, WorldServer.Party)

    if alive_server?(party_server) do
      ensured =
        Enum.count(parties, fn p ->
          {:ok, leader} = CharacterStore.ensure_npc(p.leader_name)

          member_cids =
            Enum.map(p.member_names, fn name ->
              {:ok, c} = CharacterStore.ensure_npc(name)
              c.id
            end)

          case WorldServer.Party.ensure_party(
                 party_server,
                 p.slug,
                 p.name,
                 leader.id,
                 member_cids
               ) do
            {:ok, _} -> true
            _ -> false
          end
        end)

      %{configured: length(parties), ensured: ensured}
    else
      %{configured: length(parties), ensured: 0, skipped: :party_server_not_running}
    end
  end

  # Stage 6: 解析枢纽 org_name -> org_id，与执事合约 steward_key -> issuer_cid。
  defp build_hub_configs(hubs, org_ids, steward_cids) do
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
        if resolved_contracts == [] do
          contract_acc
        else
          Map.put(contract_acc, hub.hub_id, resolved_contracts)
        end

      {Map.put(hub_acc, hub.hub_id, resolved_hub), next_contracts}
    end)
  end

  # Stage 7: 物理世界创世（仅在 World 进程可用时执行，每项均幂等）。
  defp apply_world_features(
         %{parcels: [], protection_regions: [], beacons: [], service_anchors: []},
         _org_ids,
         _base_dir,
         _opts
       ),
       do: %{applied: false, parcels: 0, protection_regions: 0, beacons: 0, service_anchors: 0}

  defp apply_world_features(features, org_ids, base_dir, opts) do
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
              # 已存在保护区（重跑创世）时保持幂等跳过，绝不覆盖既有产权。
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
        Enum.count(Map.get(features, :service_anchors, []), fn a ->
          record = %{
            id: a.id,
            scene_id: a.scene_id,
            service_kind: a.service_kind,
            target_id: a.target_id,
            label: a.label,
            core: a.core,
            reach_m: a.reach_m
          }

          {:ok, _} = VoxelRegion.World.service_anchor_install(world, a.key, record)
          true
        end)

      %{
        applied: true,
        parcels: parcels_ok,
        protection_regions: regions_ok,
        beacons: beacons_ok,
        service_anchors: service_anchors_ok
      }
    end
  end

  defp build_npc_service_bindings(residents, cids) do
    for r <- residents,
        s <- Map.get(r, :services, []) do
      %{
        scene_id: r.scene_id,
        npc_cid: Map.fetch!(cids, r.name),
        npc_name: r.name,
        service_kind: s.service_kind,
        target_id: s.target_id,
        label: s.label,
        reach_m: s.reach_m
      }
    end
  end

  defp alive_server?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive_server?(name) when is_atom(name), do: Process.whereis(name) != nil
  defp alive_server?(_), do: false

  defp random_invite_code do
    <<bits::bitstring-size(25), _::7>> = :crypto.strong_rand_bytes(4)
    code = for <<index::5 <- bits>>, into: "", do: <<:binary.at(@invite_alphabet, index)>>
    if code =~ ~r/[A-Z]/ and code =~ ~r/[2-9]/, do: code, else: random_invite_code()
  end

  defp maybe_kw(kw, _k, nil), do: kw
  defp maybe_kw(kw, k, v), do: Keyword.put(kw, k, v)
end
