defmodule CharacterServer.Economy.HubPolicy do
  @moduledoc """
  全局系统功能（经济切片 E4a / 水平扩展 D1）：区域枢纽准入、声望阶梯费率与组织分润裁决器。

  场景无关边界：空间载体距离校验由调用方通过 `opts[:proximity_check_fn]` 注入（如
  `WorldServer.ServiceDirectory`），本模块仅做纯三维坐标几何校验、声望准入与组织费率计算，
  零依赖 `scene_server`、`voxel_region` 与 `world_server`。
  """

  alias DataService.{Economy, Orgs, Reputation}
  alias MmoContracts.Reputation, as: RepContract

  @default_broker_fee_bps 150
  @default_sales_tax_bps 250
  @default_org_fee_share_bps 2_000
  @default_radius_m 6.0

  @type quote :: %{
          reputation_score: integer(),
          standing_tier: RepContract.tier(),
          standing_tier_code: 0..5,
          org_relation: RepContract.org_relation(),
          broker_fee_bps: non_neg_integer(),
          sales_tax_bps: non_neg_integer(),
          hub_org_id: pos_integer() | nil,
          hub_org_share_bps: non_neg_integer(),
          guild_id: pos_integer() | nil,
          guild_tax_bps: non_neg_integer()
        }

  @doc "完整 XYZ 距离与同 Scene 校验；若调用方注入 `:proximity_check_fn` 则优先按存活载体裁决。"
  @spec check_proximity(map(), keyword()) ::
          :ok
          | {:error,
             :wrong_hub_scene | :hub_out_of_range | :service_unavailable | :position_unavailable}
  def check_proximity(hub, opts) when is_map(hub) and is_list(opts) do
    case Keyword.fetch(opts, :scene_id) do
      {:ok, sid} when sid != hub.scene_id ->
        {:error, :wrong_hub_scene}

      _ ->
        case Keyword.get(opts, :position) do
          nil ->
            if Keyword.get(opts, :skip_proximity, false),
              do: :ok,
              else: {:error, :position_unavailable}

          {px, py, pz} ->
            case Keyword.get(opts, :proximity_check_fn) do
              fun when is_function(fun, 4) ->
                case fun.(:market, hub.hub_id, hub.scene_id, {px, py, pz}) do
                  :ok -> :ok
                  {:error, :service_out_of_range} -> {:error, :hub_out_of_range}
                  {:error, _} = err -> err
                  :no_carriers -> check_static_radius(hub, {px, py, pz})
                end

              _ ->
                check_static_radius(hub, {px, py, pz})
            end
        end
    end
  end

  defp check_static_radius(hub, {px, py, pz}) do
    {hx, hy, hz} = hub.position
    dx = px - hx
    dy = py - hy
    dz = pz - hz
    dist = :math.sqrt(dx * dx + dy * dy + dz * dz)

    if dist <= Map.get(hub, :radius_m, @default_radius_m),
      do: :ok,
      else: {:error, :hub_out_of_range}
  end

  @doc "执行枢纽准入、声望阶梯费率、组织折扣与金库分润裁决。"
  @spec authorize_and_quote(map(), pos_integer(), keyword()) :: {:ok, quote()} | {:error, term()}
  def authorize_and_quote(hub, cid, opts \\ [])
      when is_map(hub) and is_integer(cid) and cid > 0 and is_list(opts) do
    with :ok <- check_proximity(hub, opts) do
      hub_org_id = Map.get(hub, :org_id)
      base_broker = Map.get(hub, :broker_fee_bps, @default_broker_fee_bps)
      base_tax = Map.get(hub, :sales_tax_bps, @default_sales_tax_bps)
      hub_org_share_bps = Map.get(hub, :org_fee_share_bps, @default_org_fee_share_bps)

      rep_score = Reputation.score(cid, hub_org_id)
      org_ctx = Orgs.character_hub_context(cid, hub_org_id)

      with {:ok, rates} <-
             RepContract.effective_fee_rates(
               base_broker,
               base_tax,
               rep_score,
               org_ctx.org_relation
             ) do
        resolver =
          Application.get_env(:character_server, :market_fee_resolver) ||
            Application.get_env(:world_server, :market_fee_resolver)

        {broker_bps, tax_bps} =
          case resolver do
            fun when is_function(fun, 2) -> fun.(hub_org_id, cid)
            _ -> {rates.broker_fee_bps, rates.sales_tax_bps}
          end

        {:ok,
         %{
           reputation_score: rep_score,
           standing_tier: rates.tier,
           standing_tier_code: rates.tier_code,
           org_relation: org_ctx.org_relation,
           broker_fee_bps: broker_bps,
           sales_tax_bps: tax_bps,
           hub_org_id: hub_org_id,
           hub_org_share_bps: hub_org_share_bps,
           guild_id: org_ctx.guild_id,
           guild_tax_bps: org_ctx.guild_tax_bps
         }}
      end
    end
  end

  @doc "只读读取枢纽金库与角色所属公会金库余额（外部访客脱敏为 0）。"
  @spec treasury_balances(quote()) :: %{
          hub_org_balance: non_neg_integer(),
          guild_org_balance: non_neg_integer()
        }
  def treasury_balances(quote) when is_map(quote) do
    hub_bal =
      if quote.org_relation == :own and is_integer(quote.hub_org_id) and quote.hub_org_id > 0,
        do: Economy.balance({:org, quote.hub_org_id}),
        else: 0

    guild_bal =
      if is_integer(quote.guild_id) and quote.guild_id > 0,
        do: Economy.balance({:org, quote.guild_id}),
        else: 0

    %{hub_org_balance: hub_bal, guild_org_balance: guild_bal}
  end
end
