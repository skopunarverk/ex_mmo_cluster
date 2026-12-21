defmodule WorldServer.EconomyE4ReputationTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E4a / 水平扩展 D1）：
  真实 PostgreSQL + `DataService.{Reputation,Orgs,Economy,Market}` + `CharacterServer.{Market,Contracts,Assets}`：
  1. 个人声望幂等记账、并发累加零丢失；
  2. 个人声望 ≤ -2000 显式拒绝枢纽市集查询与操作（`:hub_hostile_access_denied`）；
  3. 友好/崇敬声望 + 同属枢纽国家享受阶梯费率折扣（最低 50%）；
  4. 枢纽征收的 Broker Fee / Sales Tax 按 `org_fee_share_bps` 实分流至 `{:org, hub_org_id}` 金库与 `:sink`；
  5. 公会成员卖出成交净收入按公会 `tax_bps` 抽成至 `{:org, guild_id}` 金库，可幂等提取且全服零和审计通过。
  """
  use ExUnit.Case, async: false

  alias CharacterServer.Assets
  alias CharacterServer.Contracts, as: HubContracts
  alias CharacterServer.Market, as: HubMarket
  alias DataService.{Economy, Orgs, Repo, Reputation}
  alias DataService.Schema.Character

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

  defp insert_char!(id, name) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      name: name,
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  defp grant_material!(cid, mat, units, tag) do
    {:ok, _} = Assets.supply_materials(cid, "test_grant:#{tag}:#{cid}:#{mat}", %{mat => units})
  end

  test "声望幂等与并发累加；敌对拒入；崇敬+同国享 50% 折扣；枢纽金库与公会金库严格零和分润" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    assert qinglan.id == 1
    {:ok, anvil} = Orgs.ensure_guild("铁砧公会", qinglan.id)
    {:ok, _} = Orgs.set_tax_bps(anvil.id, 1000)

    insert_char!(101, "lin_guild")
    insert_char!(202, "outlaw")
    insert_char!(303, "buyer")
    {:ok, _} = Orgs.join(101, anvil.id)

    assert {:ok, %{score: 100, replayed: false}} =
             Reputation.adjust("rep-idemp-1", 101, qinglan.id, 100, "quest")

    assert {:ok, %{score: 100, replayed: true}} =
             Reputation.adjust("rep-idemp-1", 101, qinglan.id, 100, "quest")

    tasks =
      for i <- 1..10 do
        Task.async(fn ->
          Reputation.adjust("rep-conc-#{i}", 101, qinglan.id, 600, "contribution")
        end)
      end

    Enum.each(tasks, &Task.await(&1, 15_000))
    assert Reputation.score(101, qinglan.id) == 6_100

    in_range = [scene_id: 1, position: {16.5, 517.0, 32.0}]

    assert {:ok, %{score: -2_000, tier: :hostile}} =
             Reputation.adjust("rep-crime-202", 202, qinglan.id, -2_000, "crime")

    assert {:error, :hub_hostile_access_denied} =
             HubContracts.query("qinglan_market", 202, in_range)

    assert {:ok, hostile_empty} = HubMarket.query("qinglan_market", 202, in_range)
    assert hostile_empty.hostile_locked == true
    assert hostile_empty.standing_tier == :hostile
    assert hostile_empty.buy_orders == []
    assert hostile_empty.sell_orders == []
    assert hostile_empty.my_orders == []
    assert hostile_empty.deliveries == []
    assert hostile_empty.broker_fee_bps == 0
    assert hostile_empty.sales_tax_bps == 0

    assert {:error, :hub_hostile_access_denied} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 1,
                 action: :place_buy,
                 asset_id: 16,
                 unit_price: 10,
                 quantity: 1
               },
               in_range
             )

    {:ok, view_101} = HubMarket.query("qinglan_market", 101, in_range)
    assert view_101.broker_fee_bps == 75
    assert view_101.sales_tax_bps == 125
    assert view_101.guild_tax_bps == 1000
    assert view_101.reputation_score == 6_100
    assert view_101.standing_tier == :honored

    assert {:ok, _} = Economy.grant("seed-101", {:character, 101}, 1_000)
    grant_material!(101, 16, 10 * 4096, "rep_sell")

    assert {:ok, %{order_id: _oid, balance: 925}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :place_sell,
                 asset_id: 16,
                 unit_price: 1_000,
                 quantity: 10
               },
               in_range
             )

    assert Economy.balance({:org, qinglan.id}) == 15
    assert Economy.balance({:system, :sink}) == 60

    assert {:ok, _} = Economy.grant("seed-303", {:character, 303}, 20_000)

    assert {:ok, %{filled_qty: 10, balance: 10_000}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 3,
                 action: :instant_buy,
                 asset_id: 16,
                 quantity: 10
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 925 + 8_775
    assert Economy.balance({:org, anvil.id}) == 975
    assert Economy.balance({:org, qinglan.id}) == 15 + 50
    assert Economy.balance({:system, :sink}) == 60 + 200
    assert Reputation.score(303, qinglan.id) == 25

    {:ok, cview_101} = HubContracts.query("qinglan_market", 101, in_range)
    assert cview_101.hub_org_balance == 65
    assert cview_101.guild_org_balance == 975

    {:ok, cview_303} = HubContracts.query("qinglan_market", 303, in_range)
    assert cview_303.hub_org_balance == 0
    assert cview_303.guild_org_balance == 0

    assert {:ok, _} = Orgs.withdraw_org_funds("withdraw-1", anvil.id, 101, 500)
    assert Economy.balance({:org, anvil.id}) == 475
    assert Economy.balance({:character, 101}) == 925 + 8_775 + 500

    assert {:ok, %{score: -2_000, tier: :hostile}} =
             Reputation.adjust("rep-crime-303", 303, qinglan.id, -2_025, "crime")

    assert {:error, :hub_hostile_access_denied} =
             HubContracts.query("qinglan_market", 303, in_range)

    assert {:ok, hostile_303} = HubMarket.query("qinglan_market", 303, in_range)
    assert hostile_303.hostile_locked == true
    assert hostile_303.buy_orders == []
    assert hostile_303.sell_orders == []
    assert hostile_303.my_orders == []
    assert hostile_303.broker_fee_bps == 0
    assert hostile_303.sales_tax_bps == 0
    assert [%{delivery_id: d303_id, asset_id: 16, amount: 40_960}] = hostile_303.deliveries

    assert {:ok, %{order_id: ^d303_id, filled_qty: 40_960}} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 99,
                 action: :claim_delivery,
                 order_id: d303_id
               },
               in_range
             )

    assert Assets.material_balance(303, 16) == 40_960

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
