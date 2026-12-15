defmodule NpcServer.MarketTradeSkillTest do
  use ExUnit.Case, async: true
  alias NpcServer.Skills.MarketTrade

  test "规划使用实报包单位与整单手续费，执行必须携带权威场景位置" do
    opts = [
      broker_fee_bps: 250,
      sell_rules: [
        %{material_id: 15, reserve_units: 100, unit_pack: 50, unit_price: 20, max_packs: 4}
      ],
      buy_rules: [
        %{material_id: 11, target_units: 60, unit_pack: 20, unit_price: 20, max_packs: 3}
      ]
    ]

    # 卖两包支付 1，余 41 恰好可按整单支付两包和 1 手续费。
    assert [sell, buy] = MarketTrade.plan_orders(%{15 => 200}, 42, opts)
    assert %{action: :place_sell, asset_id: 15, quantity: 2} = sell
    assert %{action: :place_buy, asset_id: 11, quantity: 2} = buy
    assert {:error, :missing_market_quote} = MarketTrade.plan_orders(%{}, 42)

    assert {:error, :missing_market_quote} =
             MarketTrade.plan_orders(%{}, 42,
               broker_fee_bps: 0,
               sell_rules: [],
               buy_rules: [%{material_id: 11}]
             )

    assert {:error, :missing_market_context} =
             MarketTrade.execute_order(301, "qinglan_market", sell)

    assert {:ok, {req, context}} =
             MarketTrade.execute_order(301, "qinglan_market", sell,
               scene_id: 7,
               position: {1.0, 2.0, 3.0},
               market_exec: fn request, ctx -> {:ok, {request, ctx}} end
             )

    assert req.cid == 301 and req.asset_id == 15
    assert context[:scene_id] == 7 and context[:position] == {1.0, 2.0, 3.0}
  end
end
