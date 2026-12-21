defmodule WorldServer.EconomyE4ContractsTest do
  @moduledoc """
  只测试（真实模块集成，经济切片 E4b / 水平扩展 D1）：
  真实 PostgreSQL + `CharacterServer.Contracts` + `CharacterServer.Market` + `CharacterServer.Market.Maintainer`：
  1. 多物料打包出售（2 种材料换 1000 维尔）：单库 ACID 扣料+挂单费 → 承接付币 → 双方经统一待领交付箱领取材料；
  2. 定向私密求购合约（托管货币求购多物料）：拦截非指定人、拦截自承接、指定人承接后扣料领钱、发起人领货；
  3. 撤销合约退回剩余 Escrow（不退挂单费）与打包材料至待领箱；
  4. `Maintainer` 过期自动清扫合约退回 Escrow 与材料；
  5. 已成交合约被后到者承接直接回滚 `:contract_not_open` 且零扣料；
  6. 全流程 `audit_zero_sum/0` 严格零和、零孤儿托管。
  """
  use ExUnit.Case, async: false

  alias CharacterServer.Assets
  alias CharacterServer.Contracts, as: HubContracts
  alias CharacterServer.Market, as: HubMarket
  alias CharacterServer.Market.Maintainer
  alias DataService.{Contracts, Economy, Orgs, Repo, Reputation}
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

  test "公开多物料打包出售 + 定向私密求购 + 撤单 + 过期自动清扫 + 统一待领箱入包" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    insert_char!(101, "alice")
    insert_char!(202, "bob")
    insert_char!(303, "charlie")

    in_range = [scene_id: 1, position: {16.0, 517.0, 32.0}]

    assert {:ok, _} = Economy.grant("c-seed-101", {:character, 101}, 5_000)
    assert {:ok, _} = Economy.grant("c-seed-202", {:character, 202}, 5_000)
    grant_material!(101, 16, 8_192, "a_mat16")
    grant_material!(101, 24, 4_096, "a_mat24")

    assert {:ok, %{contract_id: cid1, balance: 4_985}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 1,
                 action: :create,
                 assignee_cid: 0,
                 offer_currency: 0,
                 ask_currency: 1_000,
                 offer_assets: [
                   %{kind: 1, id: 16, amount: 8_192},
                   %{kind: 1, id: 24, amount: 4_096}
                 ],
                 ask_assets: [],
                 ttl_hours: 24
               },
               in_range
             )

    assert Assets.material_balance(101, 16) == 0
    assert Assets.material_balance(101, 24) == 0
    assert Economy.balance({:org, qinglan.id}) == 3
    assert Economy.balance({:system, :sink}) == 12

    assert {:error, :cannot_accept_own_contract} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 2,
                 action: :accept,
                 contract_id: cid1
               },
               in_range
             )

    {:ok, cview} = HubContracts.query("qinglan_market", 202, in_range)
    assert cview.hub_org_balance == 0
    assert [%{contract_id: ^cid1, issuer_name: "alice", ask_currency: 1_000}] = cview.contracts

    assert {:ok, %{contract_id: ^cid1, balance: 4_000}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 3,
                 action: :accept,
                 contract_id: cid1
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == 4_985 + 975
    assert Reputation.score(101, qinglan.id) > 0
    assert Reputation.score(202, qinglan.id) > 0

    {:ok, mview_bob} = HubMarket.query("qinglan_market", 202, in_range)
    assert length(mview_bob.deliveries) == 2
    assert Enum.all?(mview_bob.deliveries, &(&1.source_kind == "contract_offer"))

    for d <- mview_bob.deliveries do
      assert {:ok, _} =
               HubMarket.execute(
                 %{
                   hub_id: "qinglan_market",
                   cid: 202,
                   request_id: 10 + d.delivery_id,
                   action: :claim_delivery,
                   order_id: d.delivery_id
                 },
                 in_range
               )
    end

    assert Assets.material_balance(202, 16) == 8_192
    assert Assets.material_balance(202, 24) == 4_096

    assert {:ok, %{contract_id: cid2}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 4,
                 action: :create,
                 assignee_cid: 202,
                 offer_currency: 1_000,
                 ask_currency: 0,
                 offer_assets: [],
                 ask_assets: [
                   %{kind: 1, id: 16, amount: 4_096},
                   %{kind: 1, id: 24, amount: 4_096}
                 ],
                 ttl_hours: 12
               },
               in_range
             )

    {:ok, cview_c} = HubContracts.query("qinglan_market", 303, in_range)
    assert cview_c.contracts == []

    assert {:error, :not_contract_assignee} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 303,
                 request_id: 5,
                 action: :accept,
                 contract_id: cid2
               },
               in_range
             )

    assert %{ok: true, orphan_escrows: 0} = Economy.audit_zero_sum()

    bob_bal_before = Economy.balance({:character, 202})

    assert {:ok, %{contract_id: ^cid2}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 6,
                 action: :accept,
                 contract_id: cid2
               },
               in_range
             )

    assert Assets.material_balance(202, 16) == 4_096
    assert Assets.material_balance(202, 24) == 0
    assert Economy.balance({:character, 202}) > bob_bal_before

    {:ok, mview_alice} = HubMarket.query("qinglan_market", 101, in_range)
    assert length(mview_alice.deliveries) == 2
    assert Enum.all?(mview_alice.deliveries, &(&1.source_kind == "contract_ask"))

    alice_before_cancel_create = Economy.balance({:character, 101})

    assert {:ok, %{contract_id: cid3}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 7,
                 action: :create,
                 assignee_cid: 0,
                 offer_currency: 1_000,
                 ask_currency: 0,
                 offer_assets: [],
                 ask_assets: [%{kind: 1, id: 16, amount: 4_096}],
                 ttl_hours: 12
               },
               in_range
             )

    assert {:error, :not_contract_issuer} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 202,
                 request_id: 8,
                 action: :cancel,
                 contract_id: cid3
               },
               in_range
             )

    assert {:ok, %{contract_id: ^cid3}} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 9,
                 action: :cancel,
                 contract_id: cid3
               },
               in_range
             )

    assert Economy.balance({:character, 101}) == alice_before_cancel_create - 15

    # 过期自动清扫（先为 101 供给 4096 单位材料 16 用于过期测试合约）
    grant_material!(101, 16, 4_096, "expire_src")

    {:ok, expired_res} =
      Contracts.create_contract(%{
        hub_id: "qinglan_market",
        issuer_cid: 101,
        assignee_cid: 0,
        offer_currency: 200,
        ask_currency: 0,
        offer_assets: [%{kind: 1, id: 16, amount: 4_096}],
        ask_assets: [],
        ttl_hours: 1,
        broker_fee_bps: 0,
        settlement_id: "expire-test-1",
        now: DateTime.add(DateTime.utc_now(), -7200, :second)
      })

    {:ok, maintainer} = Maintainer.start_link(auto: false)
    on_exit(fn -> if Process.alive?(maintainer), do: GenServer.stop(maintainer) end)

    assert {:ok, %{expired_contracts: 1}} = Maintainer.sweep_once(maintainer)
    assert Contracts.get_contract(expired_res.contract_id).status == "expired"
    assert Economy.balance({:escrow, "contract:#{expired_res.contract_id}"}) == 0

    # 已成交合约再次承接单库回滚，零扣料
    grant_material!(303, 16, 4_096, "race_303")

    assert {:error, :contract_not_open} =
             Contracts.accept_contract(%{
               hub_id: "qinglan_market",
               acceptor_cid: 303,
               contract_id: cid1,
               sales_tax_bps: 250,
               settlement_id: "race-accept-303"
             })

    assert Assets.material_balance(303, 16) == 4_096

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end
end
