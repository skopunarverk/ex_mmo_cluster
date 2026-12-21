defmodule CharacterServer.Market do
  @moduledoc """
  全局系统功能（经济切片 E3 / 水平扩展 D1）：场景无关的区域订单簿市场编排器。

  职责：
  - 维护区域市集枢纽配置（含默认青岚市集 `qinglan_market` 与 NPC 种子挂单表）；
  - 经由 `CharacterServer.Economy.HubPolicy` 执行枢纽距离（可注入存活载体校验）与声望阶梯费率裁决；
  - 全部 6 类市场动作（`place_buy` / `place_sell` / `instant_buy` / `instant_sell` / `cancel_order` / `claim_delivery`）
    均在单库 PostgreSQL ACID 事务内直接提交，彻底脱离 `VoxelRegion.World`。
  """

  require Logger

  alias CharacterServer.Economy.HubPolicy
  alias DataService.{Contracts, Market}

  @default_unit_pack 4096
  @default_broker_fee_bps 150
  @default_sales_tax_bps 250
  @default_org_fee_share_bps 2_000
  @default_radius_m 6.0

  @default_hubs %{
    "qinglan_market" => %{
      hub_id: "qinglan_market",
      name: "青岚市集",
      scene_id: 1,
      org_id: 1,
      position: {16.0, 517.0, 32.0},
      radius_m: @default_radius_m,
      broker_fee_bps: @default_broker_fee_bps,
      sales_tax_bps: @default_sales_tax_bps,
      org_fee_share_bps: @default_org_fee_share_bps,
      unit_packs: %{},
      seed_orders: [
        %{
          seed_key: "seed_buy_16",
          side: :buy,
          asset_kind: 1,
          asset_id: 16,
          unit_pack: 4096,
          unit_price: 25,
          target_qty: 200
        },
        %{
          seed_key: "seed_sell_16",
          side: :sell,
          asset_kind: 1,
          asset_id: 16,
          unit_pack: 4096,
          unit_price: 45,
          target_qty: 100
        },
        %{
          seed_key: "seed_buy_24",
          side: :buy,
          asset_kind: 1,
          asset_id: 24,
          unit_pack: 4096,
          unit_price: 60,
          target_qty: 120
        },
        %{
          seed_key: "seed_sell_24",
          side: :sell,
          asset_kind: 1,
          asset_id: 24,
          unit_pack: 4096,
          unit_price: 95,
          target_qty: 80
        },
        %{
          seed_key: "seed_buy_15",
          side: :buy,
          asset_kind: 1,
          asset_id: 15,
          unit_pack: 4096,
          unit_price: 12,
          target_qty: 300
        },
        %{
          seed_key: "seed_sell_15",
          side: :sell,
          asset_kind: 1,
          asset_id: 15,
          unit_pack: 4096,
          unit_price: 22,
          target_qty: 200
        },
        %{
          seed_key: "seed_buy_11",
          side: :buy,
          asset_kind: 1,
          asset_id: 11,
          unit_pack: 4096,
          unit_price: 4,
          target_qty: 500
        },
        %{
          seed_key: "seed_sell_11",
          side: :sell,
          asset_kind: 1,
          asset_id: 11,
          unit_pack: 4096,
          unit_price: 10,
          target_qty: 300
        }
      ]
    }
  }

  @doc "返回全部已配置枢纽（优先读取 `:character_server`，兼容回落 `:world_server` 配置）。"
  @spec hubs() :: %{String.t() => map()}
  def hubs do
    Application.get_env(:character_server, :market_hubs) ||
      Application.get_env(:world_server, :market_hubs) ||
      @default_hubs
  end

  @doc "查找枢纽配置。"
  @spec fetch_hub(String.t()) :: {:ok, map()} | {:error, :unknown_hub}
  def fetch_hub(hub_id) when is_binary(hub_id) do
    case Map.fetch(hubs(), hub_id) do
      {:ok, hub} -> {:ok, hub}
      :error -> {:error, :unknown_hub}
    end
  end

  def fetch_hub(_), do: {:error, :unknown_hub}

  @doc "声望费率挂点：返回 `{broker_fee_bps, sales_tax_bps}`。"
  @spec fee_rates(map(), pos_integer()) :: {non_neg_integer(), non_neg_integer()}
  def fee_rates(hub, cid) do
    case HubPolicy.authorize_and_quote(hub, cid, skip_proximity: true) do
      {:ok, q} ->
        {q.broker_fee_bps, q.sales_tax_bps}

      {:error, _} ->
        {Map.get(hub, :broker_fee_bps, @default_broker_fee_bps),
         Map.get(hub, :sales_tax_bps, @default_sales_tax_bps)}
    end
  end

  @doc "返回全部已配置的官方执事种子委托合约表（按 `hub_id` 分组）。"
  @spec seed_contracts() :: %{String.t() => [map()]}
  def seed_contracts do
    Application.get_env(:character_server, :market_seed_contracts) ||
      Application.get_env(:world_server, :market_seed_contracts) ||
      %{}
  end

  @doc "同步全部枢纽的 NPC 种子挂单与官方执事种子委托合约。"
  @spec seed_all_hubs(keyword()) :: :ok
  def seed_all_hubs(opts \\ []) do
    _report = seed_all_hubs_with_report(opts)
    :ok
  end

  @doc "同步全部枢纽的 NPC 种子挂单与官方执事委托合约，并返回结构化统计摘要。"
  @spec seed_all_hubs_with_report(keyword()) :: %{
          orders: non_neg_integer(),
          contracts: %{created: non_neg_integer(), refreshed: non_neg_integer()}
        }
  def seed_all_hubs_with_report(opts \\ []) do
    order_count =
      Enum.reduce(hubs(), 0, fn {hub_id, hub}, acc ->
        seeds = Map.get(hub, :seed_orders, [])
        :ok = Market.ensure_seed_orders(hub_id, seeds, opts)
        acc + length(seeds)
      end)

    contract_stats =
      Enum.reduce(seed_contracts(), %{created: 0, refreshed: 0}, fn {hub_id, seeds}, acc ->
        res = Contracts.ensure_seed_contracts(hub_id, seeds, opts)

        %{
          created: acc.created + res.created,
          refreshed: acc.refreshed + res.refreshed
        }
      end)

    %{orders: order_count, contracts: contract_stats}
  end

  @doc """
  查询指定枢纽的订单簿与个人待领箱视图（含同 Scene、完整 XYZ 距离与声望准入校验）。

  防谍策略（敌对清退边界）：当角色与枢纽所属势力处于敌对关系时，不查询也不下发任何盘口行情、
  挂单列表或费率细节（全部为空/0），仅返回该角色本人在本枢纽的既有待领交付箱条目。
  """
  @spec query(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(hub_id, cid, opts \\ []) when is_binary(hub_id) and is_integer(cid) and cid > 0 do
    with {:ok, hub} <- fetch_hub(hub_id) do
      case HubPolicy.authorize_and_quote(hub, cid, opts) do
        {:ok, quote} ->
          view = Market.query_hub(hub_id, cid, opts)

          {:ok,
           Map.merge(view, %{
             broker_fee_bps: quote.broker_fee_bps,
             sales_tax_bps: quote.sales_tax_bps,
             reputation_score: quote.reputation_score,
             standing_tier: quote.standing_tier,
             guild_tax_bps: quote.guild_tax_bps,
             hub_org_share_bps: quote.hub_org_share_bps
           })}

        {:error, :hub_hostile_access_denied} ->
          {:ok,
           %{
             hub_id: hub_id,
             buy_orders: [],
             sell_orders: [],
             my_orders: [],
             deliveries: Market.list_pending_deliveries(hub_id, cid),
             broker_fee_bps: 0,
             sales_tax_bps: 0,
             standing_tier: :hostile,
             hostile_locked: true
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc "执行一条市场动作并回传结构化结果（单库 PG ACID，零 World 调用）。"
  @spec execute(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(req, opts \\ []) when is_map(req) and is_list(opts) do
    hub_id = Map.get(req, :hub_id)
    cid = Map.get(req, :cid)
    action = Map.get(req, :action)
    request_id = Map.get(req, :request_id, 0)

    # 敌对清退例外：允许已敌对角色在枢纽范围内领走自己既有的待领交付箱货品，其余所有市集交易动作一律拦截。
    if action in [:claim_delivery, 6] do
      with {:ok, hub} <- fetch_hub(hub_id),
           :ok <- HubPolicy.check_proximity(hub, opts) do
        result = handle_claim_delivery(hub, req, cid)
        log_market_action(hub_id, cid, action, request_id, result)
        result
      end
    else
      with {:ok, hub} <- fetch_hub(hub_id),
           {:ok, quote} <- HubPolicy.authorize_and_quote(hub, cid, opts) do
        broker_fee_bps = quote.broker_fee_bps
        sales_tax_bps = quote.sales_tax_bps
        unit_pack = unit_pack_for(hub, Map.get(req, :asset_id, 0))

        sid =
          Keyword.get(opts, :settlement_id) ||
            "market:#{hub_id}:#{cid}:#{request_id}:#{System.unique_integer([:positive, :monotonic])}"

        result =
          case action do
            a when a in [:place_buy, 1] ->
              with {:ok, res} <-
                     Market.place_buy_order(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       unit_price: Map.get(req, :unit_price),
                       quantity: Map.get(req, :quantity),
                       broker_fee_bps: broker_fee_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps
                     }) do
                {:ok,
                 %{order_id: res.order_id, filled_qty: 0, balance: res.balance, world_seq: 0}}
              end

            a when a in [:place_sell, 2] ->
              with {:ok, res} <-
                     Market.place_sell_order(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       unit_price: Map.get(req, :unit_price),
                       quantity: Map.get(req, :quantity),
                       broker_fee_bps: broker_fee_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps,
                       settlement_id: sid
                     }) do
                {:ok,
                 %{
                   order_id: res.order_id,
                   filled_qty: 0,
                   balance: res.balance,
                   world_seq: 0,
                   assets_changed: true
                 }}
              end

            a when a in [:instant_buy, 3] ->
              with {:ok, res} <-
                     Market.instant_buy(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       quantity: Map.get(req, :quantity),
                       max_price: Map.get(req, :unit_price, 0),
                       sales_tax_bps: sales_tax_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps,
                       idempotency_key: sid
                     }) do
                {:ok,
                 %{
                   order_id: res.delivery_id,
                   filled_qty: res.filled_qty,
                   balance: res.balance,
                   world_seq: 0
                 }}
              end

            a when a in [:instant_sell, 4] ->
              with {:ok, res} <-
                     Market.instant_sell(%{
                       hub_id: hub_id,
                       cid: cid,
                       asset_kind: Map.get(req, :asset_kind, 1),
                       asset_id: Map.get(req, :asset_id),
                       unit_pack: unit_pack,
                       quantity: Map.get(req, :quantity),
                       min_price: Map.get(req, :unit_price, 0),
                       sales_tax_bps: sales_tax_bps,
                       hub_org_id: quote.hub_org_id,
                       org_fee_share_bps: quote.hub_org_share_bps,
                       idempotency_key: sid
                     }) do
                {:ok,
                 %{
                   order_id: 0,
                   filled_qty: res.filled_qty,
                   balance: res.balance,
                   world_seq: 0,
                   assets_changed: true
                 }}
              end

            a when a in [:cancel_order, 5] ->
              with {:ok, res} <- Market.cancel_order(hub_id, cid, Map.get(req, :order_id)) do
                {:ok,
                 %{order_id: res.order_id, filled_qty: 0, balance: res.balance, world_seq: 0}}
              end

            _ ->
              {:error, :invalid_market_action}
          end

        log_market_action(hub_id, cid, action, request_id, result)
        result
      end
    end
  end

  defp handle_claim_delivery(hub, req, cid) do
    delivery_id = Map.get(req, :order_id)

    with true <- (is_integer(delivery_id) and delivery_id > 0) || {:error, :invalid_delivery},
         {:ok, delivery} <- Market.claim_delivery(hub.hub_id, cid, delivery_id) do
      {:ok,
       %{
         order_id: delivery.id,
         filled_qty: delivery.amount,
         balance: delivery.balance,
         world_seq: 0,
         assets_changed: true
       }}
    end
  end

  defp unit_pack_for(hub, asset_id) do
    hub |> Map.get(:unit_packs, %{}) |> Map.get(asset_id, @default_unit_pack)
  end

  defp log_market_action(hub_id, cid, action, request_id, result) do
    case result do
      {:ok, res} ->
        Logger.info(
          "market_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=ok order_id=#{res.order_id} filled=#{res.filled_qty} balance=#{res.balance}"
        )

      {:error, reason} ->
        Logger.info(
          "market_action hub=#{hub_id} cid=#{cid} action=#{inspect(action)} request_id=#{request_id} " <>
            "status=error reason=#{inspect(reason)}"
        )
    end
  end
end
