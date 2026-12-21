defmodule WorldServer.MarketOrderBookIntegrationTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E3 / 水平扩展 D1）：
  真实 PostgreSQL + `CharacterServer.Market` + `CharacterServer.Market.Maintainer` + `CharacterServer.Assets` 端到端闭环：
  1. NPC 种子挂单幂等补量与即时吃单（`:faucet` 出资 + Sales Tax 入 `:sink`）；
  2. 价格优先 / 时间优先撮合：玩家挂更高收购价买单时，即时卖出优先成交给玩家而非 NPC；
  3. 玩家挂限价卖单（单库 ACID 扣料 + Broker Fee）、离线部分成交收款、撤单退余货与买单撤单退 Escrow（不退 Broker Fee）；
  4. 待领交付箱 `claim_delivery` 单库原子领取与重复领取拒绝；
  5. 到期清扫自动退款/退货，以及枢纽距离 > 6.0 m / 错误 Scene 显式拒绝；
  6. 全流程结束后 `DataService.Economy.audit_zero_sum/0` 严格零和、零负余额。
  """
  use ExUnit.Case, async: false

  alias CharacterServer.Assets
  alias CharacterServer.Market, as: HubMarket
  alias CharacterServer.Market.Maintainer
  alias DataService.{Economy, Market, Repo}

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE character_asset_receipts, character_materials,
                     reputation_entries, character_reputations, economy_contracts,
                     market_deliveries, market_orders, economy_entries,
                     economy_transactions, economy_settlements, economy_accounts,
                     org_standings, orgs, characters
      RESTART IDENTITY CASCADE
      """,
      []
    )

    :ok
  end

  defp grant_material!(cid, mat, units, tag) do
    {:ok, _} = Assets.supply_materials(cid, "test_grant:#{tag}:#{cid}:#{mat}", %{mat => units})
  end

  test "完整闭环：NPC 种子单 + 玩家限价优先撮合 + 离线收款 + 待领箱原子领取 + 零和审计" do
    {:ok, maintainer} = Maintainer.start_link(auto: false)
    on_exit(fn -> if Process.alive?(maintainer), do: GenServer.stop(maintainer) end)
    assert {:ok, %{expired: 0}} = Maintainer.sweep_once(maintainer)
    assert {:ok, %{expired: 0}} = Maintainer.sweep_once(maintainer)

    in_range = [scene_id: 1, position: {17.5, 517.0, 30.0}]

    {:ok, view0} =
      HubMarket.query("qinglan_market", 101, in_range ++ [asset_kind: 1, asset_id: 16])

    assert [%{unit_price: 25, owner_kind: "npc_seed", qty_remaining: 200}] = view0.buy_orders
    assert [%{unit_price: 45, owner_kind: "npc_seed", qty_remaining: 100}] = view0.sell_orders

    grant_material!(101, 16, 10 * 4096, "a_ore")

    assert {:ok, %{filled_qty: 4, balance: 98}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :instant_sell,
                 asset_id: 16,
                 quantity: 4
               },
               in_range
             )

    assert Assets.material_balance(101, 16) == 6 * 4096
    assert Economy.balance({:character, 101}) == 98
    assert Economy.balance({:system, :faucet}) == -100
    assert Economy.balance({:system, :sink}) == 2

    assert {:ok, _} = Economy.grant("test_grant_a", {:character, 101}, 1_000)

    assert {:ok, %{order_id: buy_order_id, balance: 921}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :place_buy,
                 asset_id: 16,
                 unit_price: 35,
                 quantity: 5
               },
               in_range
             )

    assert Economy.balance({:escrow, "market_buy:#{buy_order_id}"}) == 175
    assert Economy.balance({:system, :sink}) == 4

    grant_material!(202, 16, 6 * 4096, "b_ore")

    assert {:ok, %{filled_qty: 6}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 3,
                 action: :instant_sell,
                 asset_id: 16,
                 quantity: 6
               },
               in_range
             )

    assert Assets.material_balance(202, 16) == 0
    assert Economy.balance({:character, 202}) == 196
    assert Economy.balance({:escrow, "market_buy:#{buy_order_id}"}) == 0

    {:ok, view_a} = HubMarket.query("qinglan_market", 101, in_range)

    assert [%{delivery_id: deliv_id, asset_id: 16, amount: 20_480, source_kind: "buy_fill"}] =
             view_a.deliveries

    assert {:ok, %{order_id: ^deliv_id, filled_qty: 20_480}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 4,
                 action: :claim_delivery,
                 order_id: deliv_id
               },
               in_range
             )

    assert Assets.material_balance(101, 16) == 11 * 4096

    assert {:error, :already_claimed} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 5,
                 action: :claim_delivery,
                 order_id: deliv_id
               },
               in_range
             )

    assert {:ok, %{order_id: sell_order_id}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 6,
                 action: :place_sell,
                 asset_id: 16,
                 unit_price: 40,
                 quantity: 6
               },
               in_range
             )

    assert Assets.material_balance(101, 16) == 5 * 4096

    assert {:ok, _} = Economy.grant("test_grant_c", {:character, 303}, 500)
    a_before = Economy.balance({:character, 101})

    assert {:ok, %{filled_qty: 2, order_id: c_deliv_id, balance: 420}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 7,
                 action: :instant_buy,
                 asset_id: 16,
                 quantity: 2
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == a_before + 78

    assert {:ok, %{filled_qty: 8192}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 8,
                 action: :claim_delivery,
                 order_id: c_deliv_id
               },
               in_range
             )

    assert Assets.material_balance(303, 16) == 2 * 4096

    assert {:ok, %{order_id: ^sell_order_id}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 9,
                 action: :cancel_order,
                 order_id: sell_order_id
               },
               in_range
             )

    {:ok, view_a2} = HubMarket.query("qinglan_market", 101, in_range)

    assert [%{delivery_id: return_deliv_id, amount: 16_384, source_kind: "sell_cancel"}] =
             view_a2.deliveries

    assert {:ok, %{filled_qty: 16_384}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 10,
                 action: :claim_delivery,
                 order_id: return_deliv_id
               },
               in_range
             )

    assert Assets.material_balance(101, 16) == 9 * 4096

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end

  test "买单撤单退剩余 Escrow（不退 Broker Fee）、到期清扫与距离/Scene 越界拒绝" do
    assert {:ok, %{position: {16.0, 517.0, 32.0}, scene_id: 1, radius_m: 6.0}} =
             HubMarket.fetch_hub("qinglan_market")

    in_range = [scene_id: 1, position: {16.0, 517.0, 32.0}]
    far_away = [scene_id: 1, position: {25.5, 517.0, 32.0}]
    old_buried_pos = [scene_id: 1, position: {0.0, 512.0, 0.0}]
    wrong_scene = [scene_id: 2, position: {16.0, 517.0, 32.0}]

    assert {:error, :hub_out_of_range} = HubMarket.query("qinglan_market", 101, far_away)
    assert {:error, :hub_out_of_range} = HubMarket.query("qinglan_market", 101, old_buried_pos)
    assert {:error, :wrong_hub_scene} = HubMarket.query("qinglan_market", 101, wrong_scene)

    assert {:ok, _} = Economy.grant("test_cancel_buy", {:character, 101}, 1_000)

    assert {:ok, %{order_id: oid, balance: 493}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :place_buy,
                 asset_id: 11,
                 unit_price: 50,
                 quantity: 10
               },
               in_range
             )

    assert {:ok, %{order_id: ^oid, balance: 993}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :cancel_order,
                 order_id: oid
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 993
    assert Economy.balance({:org, 1}) == 1
    assert Economy.balance({:system, :sink}) == 6

    now = DateTime.utc_now()

    assert {:ok, %{order_id: exp_oid}} =
             Market.place_buy_order(%{
               hub_id: "qinglan_market",
               cid: 101,
               asset_id: 11,
               unit_pack: 4096,
               unit_price: 20,
               quantity: 5,
               broker_fee_bps: 150,
               ttl_seconds: 1,
               now: now
             })

    assert Economy.balance({:escrow, "market_buy:#{exp_oid}"}) == 100
    assert Market.expire_due_orders(DateTime.add(now, 5, :second)) == 1
    assert Economy.balance({:escrow, "market_buy:#{exp_oid}"}) == 0
    assert Economy.balance({:character, 101}) == 992

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
