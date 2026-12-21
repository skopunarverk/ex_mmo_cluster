defmodule NpcServer.Skills.MarketTrade do
  @moduledoc "依据当前市集报价、库存目标和钱包规划挂单，沿用玩家的市集执行入口。"

  alias MmoContracts.Economy

  @doc "每条买卖规则提供单价、包单位和目标或保留量，手续费按整单计入预算。"
  def plan_orders(balances, wallet, opts \\ []) do
    with %{sell_rules: sells, buy_rules: buys, broker_fee_bps: bps}
         when is_list(sells) and is_list(buys) and is_integer(bps) and bps in 0..10_000 <-
           Map.new(opts) do
      rules = Enum.map(sells, &{:place_sell, &1}) ++ Enum.map(buys, &{:place_buy, &1})

      Enum.reduce_while(rules, {[], wallet}, fn {action, rule}, {plans, budget} ->
        case plan(action, rule, balances, budget, bps) do
          :skip -> {:cont, {plans, budget}}
          {:ok, order, cost} -> {:cont, {[order | plans], budget - cost}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:error, _} = error -> error
        {plans, _} -> Enum.reverse(plans)
      end
    else
      _ -> {:error, :missing_market_quote}
    end
  end

  defp plan(action, rule, balances, budget, bps) do
    threshold = if action == :place_buy, do: :target_units, else: :reserve_units

    with %{
           ^threshold => target,
           material_id: mat,
           unit_price: price,
           unit_pack: pack,
           max_packs: limit
         }
         when is_integer(mat) and mat > 0 and is_integer(price) and price > 0 and
                is_integer(pack) and pack > 0 and is_integer(limit) and limit > 0 and
                is_integer(target) and target >= 0 <- rule do
      have = Map.get(balances, mat, 0)
      units = if action == :place_buy, do: target - have, else: have - target
      packs = min(div(units, pack), limit)

      # 卖方只付手续费，买方另付货款。按整单向下取整，反求不超过余额的最大包数。
      rate = if action == :place_buy, do: 10_000 + bps, else: bps

      qty =
        if rate == 0, do: packs, else: min(packs, div((budget + 1) * 10_000 - 1, price * rate))

      if qty > 0 do
        gross = qty * price
        {:ok, %{fee: fee}} = Economy.fee_and_net(gross, bps)
        order = %{action: action, asset_kind: 1, asset_id: mat, unit_price: price, quantity: qty}
        {:ok, order, if(action == :place_buy, do: gross + fee, else: fee)}
      else
        :skip
      end
    else
      _ -> {:error, :missing_market_quote}
    end
  end

  @doc "按市集策略要求在选项中传递场景与权威三维位置。"
  def execute_order(cid, hub_id, plan, opts \\ []) do
    case Map.new(opts) do
      %{scene_id: scene, position: {x, y, z}}
      when is_integer(scene) and scene > 0 and
             is_number(x) and is_number(y) and is_number(z) ->
        {execute, context} = Keyword.pop(opts, :market_exec, &CharacterServer.Market.execute/2)
        execute.(Map.merge(plan, %{cid: cid, hub_id: hub_id}), context)

      _ ->
        {:error, :missing_market_context}
    end
  end
end
