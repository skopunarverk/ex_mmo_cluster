defmodule WorldGenesis do
  @moduledoc """
  声明式公测世界创世编排根（World Genesis Orchestrator）。

  作为独立 Umbrella App `apps/world_genesis` 的唯一对外入口，单向编排以下正交域：
  1. `Domains.Auth` — 公测注册策略、首批邀请码批次与管理员引导；
  2. `Domains.Society` — 国家 / 公会 / 公共行会、税率、外交立场与 32 m 行政主权分区；
  3. `Domains.Economy` — 官方执事、多枢纽市集配置、分层防套利种子挂单与周期委托合约；
  4. `Domains.Residents` — 常驻 NPC 居民、组织/行会归属、启动资金/物资、创世队伍与服务绑定；
  5. `Domains.WorldFeatures` — 静态地块、体素保护区、传送灯塔与服务锚点；
  6. 全局零和账本守恒审计与只读就绪度诊断面（`audit/1`）。

  所有写操作具备强幂等性，且任何前置预检违规或零和异常都会显式失败并阻止开服。
  """

  require Logger

  alias DataService.CityProjects
  alias WorldGenesis.Domains.{Auth, Economy, Residents, Society, WorldFeatures}
  alias WorldGenesis.{Manifest, Preflight}

  @doc "离线加载并执行创世清单静态预检（零数据库写入），通过返回 `{:ok, summary}`。"
  @spec preflight(String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def preflight(source, opts \\ []) do
    with {:ok, manifest} <- load_manifest(source, opts),
         :ok <- Preflight.validate(manifest, preflight_opts(opts)) do
      {:ok, manifest_summary(manifest)}
    end
  end

  @doc "离线预检失败时直接抛异常（供 Release CLI 与 CI 门禁使用），通过返回清单摘要。"
  @spec preflight!(String.t() | map(), keyword()) :: map()
  def preflight!(source, opts \\ []) do
    case preflight(source, opts) do
      {:ok, summary} -> summary
      {:error, reason} -> raise "world_genesis_preflight_failed: #{inspect(reason, pretty: true)}"
    end
  end

  @doc """
  执行创世收敛（幂等），返回 `{:ok, report}` 或 `{:error, reason}`。

  可选项：
  - `:production_materials` — 覆盖校验用可交易材质白名单；
  - `:scene_bounds` — `%{scene_id => {{x0, y0, z0}, {x1, y1, z1}}}`；
  - `:world` — 可选 `VoxelRegion.World` 进程（提供时应用 `world_features` 与居民 `genesis_supply`）；
  - `:sovereignty_server` — 可选 `WorldServer.Sovereignty` 进程；
  - `:party_server` — 可选 `WorldServer.Party` 进程；
  - `:now` — 注入确定性时间戳（测试用）。
  """
  @spec apply(String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply(source, opts \\ []) do
    prod_set = resolve_production_materials(opts)

    with {:ok, manifest} <- load_manifest(source, opts),
         :ok <- Preflight.validate(manifest, preflight_opts(opts, prod_set)),
         now = Keyword.get(opts, :now, DateTime.utc_now()),
         auth_report = Auth.converge(manifest.auth, DateTime.to_unix(now, :second)),
         {org_ids, org_kinds, org_report} =
           Society.converge_orgs(manifest.world_pack, manifest.orgs, manifest.standings),
         {:ok, sovereignty_report} <- Society.converge_sovereignty(manifest, org_ids, opts) do
      {steward_cids, steward_report} = Economy.converge_stewards(manifest.stewards, org_ids, org_kinds)

      resident_report =
        Residents.converge_residents(
          manifest.world_pack,
          manifest.residents,
          org_ids,
          prod_set,
          opts
        )

      party_report = Residents.converge_parties(manifest.parties, opts)

      %{hubs_configured: hubs_configured, market_seed: seed_report} =
        Economy.converge_hubs(manifest.hubs, org_ids, steward_cids, now)

      world_report =
        WorldFeatures.converge(manifest.world_features, org_ids, manifest.base_dir, opts)

      economy_audit = DataService.Economy.audit_zero_sum()

      report = %{
        world_pack: manifest.world_pack,
        auth: auth_report,
        orgs: org_report,
        sovereignty: sovereignty_report,
        stewards: steward_report,
        residents: resident_report,
        parties: party_report,
        hubs_configured: hubs_configured,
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

  @doc "执行创世收敛，失败时直接抛异常（fail-fast）。"
  @spec apply!(String.t() | map(), keyword()) :: map()
  def apply!(source, opts \\ []) do
    case __MODULE__.apply(source, opts) do
      {:ok, report} -> report
      {:error, reason} -> raise "world_genesis_failed: #{inspect(reason, pretty: true)}"
    end
  end

  @doc "`apply/2` 的语义别名（保留向后易读性）。"
  @spec bootstrap(String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def bootstrap(source, opts \\ []), do: __MODULE__.apply(source, opts)

  @doc "`apply!/2` 的语义别名。"
  @spec bootstrap!(String.t() | map(), keyword()) :: map()
  def bootstrap!(source, opts \\ []), do: __MODULE__.apply!(source, opts)

  @doc "只读 CLI 诊断面：汇总当前全服初始数据与运行就绪度。"
  @spec audit(keyword()) :: map()
  def audit(opts \\ []) do
    prod_set = resolve_production_materials(opts)
    auth_info = Auth.audit()
    society_info = Society.audit()
    org_id_set = MapSet.new(society_info.org_rows, & &1.id)
    economy_info = Economy.audit(org_id_set, prod_set)
    residents_info = Residents.audit()
    economy_audit = economy_info.economy_audit

    %{
      auth_invite_required: auth_info.auth_invite_required,
      orgs_count: society_info.orgs_count,
      orders_count: society_info.orders_count,
      sovereignty_zones_count: society_info.sovereignty_zones_count,
      sovereignty_cells_count: society_info.sovereignty_cells_count,
      npc_specs_count: residents_info.npc_specs_count,
      hubs: economy_info.hubs,
      city_projects_count: length(CityProjects.list_all()),
      economy_audit: economy_audit,
      ok:
        economy_audit.ok and
          Enum.all?(economy_info.hubs, fn h ->
            h.org_exists and h.open_seed_orders > 0 and h.missing_production_materials == []
          end)
    }
  end

  # ---- 内部辅助 ----

  defp manifest_summary(m) do
    %{
      world_pack: m.world_pack,
      orgs: length(m.orgs),
      standings: length(m.standings),
      sovereignty_zones: length(m.sovereignty_zones),
      sovereignty_cells: Enum.sum(Enum.map(m.sovereignty_zones, &length(Manifest.zone_cells(&1)))),
      stewards: length(m.stewards),
      residents: length(m.residents),
      parties: length(m.parties),
      hubs: length(m.hubs),
      seed_orders: Enum.sum(Enum.map(m.hubs, &length(&1.seed_orders))),
      seed_contracts: Enum.sum(Enum.map(m.hubs, &length(&1.seed_contracts)))
    }
  end

  defp load_manifest(path, _opts) when is_binary(path), do: Manifest.load_file(path)

  defp load_manifest(%{world_pack: _, orgs: _, hubs: _} = parsed, _opts), do: {:ok, parsed}

  defp load_manifest(raw, opts) when is_map(raw), do: Manifest.parse(raw, opts)

  defp preflight_opts(opts, prod_set \\ nil) do
    resolved_prod = prod_set || resolve_production_materials(opts)

    opts
    |> Keyword.take([:known_materials, :scene_bounds, :sekai_atlas_dir])
    |> maybe_put(:production_materials, resolved_prod)
  end

  defp maybe_put(kw, _k, nil), do: kw
  defp maybe_put(kw, k, v), do: Keyword.put(kw, k, v)

  defp resolve_production_materials(opts) do
    case Keyword.fetch(opts, :production_materials) do
      {:ok, nil} ->
        nil

      {:ok, %MapSet{} = set} ->
        set

      {:ok, list} when is_list(list) ->
        MapSet.new(list)

      :error ->
        case Application.get_env(:voxel_region, :production_materials) do
          %MapSet{} = set ->
            set

          list when is_list(list) and list != [] ->
            MapSet.new(list)

          _ ->
            case System.get_env("VOXIM_PRODUCTION_MATERIALS") do
              nil ->
                nil

              "" ->
                nil

              raw ->
                raw
                |> String.split([",", " "], trim: true)
                |> Enum.flat_map(fn s ->
                  case Integer.parse(s) do
                    {i, ""} when i > 0 -> [i]
                    _ -> []
                  end
                end)
                |> case do
                  [] -> nil
                  ids -> MapSet.new(ids)
                end
            end
        end
    end
  end
end
