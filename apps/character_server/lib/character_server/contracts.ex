defmodule CharacterServer.Contracts do
  @moduledoc """
  全局系统功能（经济切片 E4b / 水平扩展 D1）：场景无关的多物料打包合约编排器。

  职责：
  - 复用 `CharacterServer.Market.fetch_hub/1` 与 `CharacterServer.Economy.HubPolicy.authorize_and_quote/3`
    做唯一枢纽距离、同 Scene 与声望准入/费率裁决；
  - `create` / `accept` / `cancel` 全部在单库 PostgreSQL ACID 事务内原子扣料与记账，零跨 World Saga；
  - 所有交割复用 `market_deliveries` 待领交付箱，支持离线承接与幂等领取。
  """

  require Logger

  alias CharacterServer.Economy.HubPolicy
  alias CharacterServer.Market, as: HubMarket
  alias DataService.Contracts

  @doc "查询指定枢纽对角色可见的合约视图，以及声望、有效费率、公会税与金库余额摘要。"
  @spec query(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(hub_id, cid, opts \\ []) when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    with {:ok, hub} <- HubMarket.fetch_hub(hub_id),
         {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
      contracts = Contracts.query_hub(hub_id, cid, opts)
      treasuries = HubPolicy.treasury_balances(quote)

      {:ok,
       %{
         hub_id: hub_id,
         reputation_score: quote.reputation_score,
         standing_tier: quote.standing_tier,
         standing_tier_code: quote.standing_tier_code,
         broker_fee_bps: quote.broker_fee_bps,
         sales_tax_bps: quote.sales_tax_bps,
         guild_tax_bps: quote.guild_tax_bps,
         hub_org_share_bps: quote.hub_org_share_bps,
         hub_org_balance: treasuries.hub_org_balance,
         guild_org_balance: treasuries.guild_org_balance,
         contracts: contracts
       }}
    end
  end

  @doc "执行一条合约动作（`create(1)` / `accept(2)` / `cancel(3)`）并返回结构化结果。"
  @spec execute(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(req, opts \\ []) when is_map(req) and is_list(opts) do
    hub_id = Map.get(req, :hub_id)
    cid = Map.get(req, :cid)
    action = Map.get(req, :action)
    request_id = Map.get(req, :request_id, 0)

    with {:ok, hub} <- HubMarket.fetch_hub(hub_id),
         {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
      sid =
        Keyword.get(opts, :settlement_id) ||
          "contract:#{hub_id}:#{cid}:#{request_id}:#{System.unique_integer([:positive, :monotonic])}"

      result =
        case action do
          a when a in [:create, 1] ->
            handle_create(hub, req, cid, quote, sid)

          a when a in [:accept, 2] ->
            handle_accept(hub, req, cid, quote, sid)

          a when a in [:cancel, 3] ->
            handle_cancel(hub, req, cid)

          _ ->
            {:error, :invalid_contract_action}
        end

      log_contract_action(hub_id, cid, action, request_id, result)
      result
    end
  end

  defp handle_create(hub, req, cid, quote, sid) do
    create_input = %{
      hub_id: hub.hub_id,
      issuer_cid: cid,
      assignee_cid: Map.get(req, :assignee_cid, 0),
      offer_currency: Map.get(req, :offer_currency, 0),
      ask_currency: Map.get(req, :ask_currency, 0),
      offer_assets: Map.get(req, :offer_assets, []),
      ask_assets: Map.get(req, :ask_assets, []),
      ttl_hours: Map.get(req, :ttl_hours, 72),
      broker_fee_bps: quote.broker_fee_bps,
      hub_org_id: quote.hub_org_id,
      org_fee_share_bps: quote.hub_org_share_bps,
      settlement_id: sid
    }

    with {:ok, res} <- Contracts.create_contract(create_input) do
      {:ok,
       %{
         contract_id: res.contract_id,
         balance: res.balance,
         world_seq: 0,
         assets_changed: create_input.offer_assets != []
       }}
    end
  end

  defp handle_accept(hub, req, cid, quote, sid) do
    contract_id = Map.get(req, :contract_id)

    with true <- (is_integer(contract_id) and contract_id > 0) || {:error, :invalid_contract},
         {:ok, res} <-
           Contracts.accept_contract(%{
             hub_id: hub.hub_id,
             acceptor_cid: cid,
             contract_id: contract_id,
             sales_tax_bps: quote.sales_tax_bps,
             hub_org_id: quote.hub_org_id,
             org_fee_share_bps: quote.hub_org_share_bps,
             settlement_id: sid
           }) do
      {:ok,
       %{
         contract_id: res.contract_id,
         balance: res.balance,
         world_seq: 0,
         assets_changed: true
       }}
    end
  end

  defp handle_cancel(hub, req, cid) do
    contract_id = Map.get(req, :contract_id)

    with true <- (is_integer(contract_id) and contract_id > 0) || {:error, :invalid_contract},
         {:ok, res} <- Contracts.cancel_contract(hub.hub_id, cid, contract_id) do
      {:ok, %{contract_id: res.contract_id, balance: res.balance, world_seq: 0}}
    end
  end

  defp log_contract_action(hub_id, cid, action, request_id, result) do
    case result do
      {:ok, res} ->
        Logger.info(
          "contract_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=ok contract_id=#{res.contract_id} balance=#{res.balance}"
        )

      {:error, reason} ->
        Logger.info(
          "contract_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=error reason=#{inspect(reason)}"
        )
    end
  end
end
