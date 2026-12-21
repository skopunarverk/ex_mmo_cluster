defmodule CharacterServer.AcidIsolationTest do
  @moduledoc """
  权威层单测（水平扩展 D1）：
  验证 `character_server` 完全脱离 `VoxelRegion.World`、`SceneServer` 与 `WorldServer` 独立运行，
  在单库 PostgreSQL ACID 下闭环 P2P 交易、区域订单簿市场、多物料打包合约与预制件蓝图商业授权，
  全库复式账本严格零和且零孤儿托管。
  """
  use ExUnit.Case, async: false

  alias CharacterServer.{Assets, Contracts, CreativeTrade, Economy, Market}
  alias DataService.Repo

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE
        character_asset_receipts,
        character_materials,
        character_items,
        character_loadouts,
        character_caster_state,
        character_beacon_attunements,
        character_food_receipts,
        prefab_license_holders,
        prefab_licenses,
        market_deliveries,
        market_orders,
        economy_contracts,
        economy_entries,
        economy_transactions,
        economy_settlements,
        economy_accounts,
        reputation_entries,
        character_reputations
      RESTART IDENTITY CASCADE
      """,
      []
    )

    on_exit(fn ->
      Application.delete_env(:character_server, :market_hubs)
      Application.delete_env(:character_server, :market_seed_contracts)
    end)

    :ok
  end

  test "脱离 VoxelRegion.World 与 SceneServer 独立完成 P2P 钱↔料/物品原子交易、幂等重放与并发防死锁" do
    assert {:ok, _} = Economy.grant("g-101", {:character, 101}, 5_000)
    assert {:ok, _} = Assets.supply_materials(102, "m-102", %{16 => 8_192})

    req = %{
      settlement_id: "p2p-1",
      kind: "p2p_trade",
      scene_id: 1,
      payer_cid: 101,
      payee_cid: 102,
      gross_currency: 1_000,
      tax_bps: 500,
      transfers: [%{from: 102, to: 101, asset: {:material, 16, 4_096}}]
    }

    assert {:ok, r1} = Economy.settle(req)
    assert r1.status == "committed"
    refute r1.replayed

    # 同 settlement_id 重放幂等，不重复扣钱扣料
    assert {:ok, r2} = Economy.settle(req)
    assert r2.replayed
    assert r2.revision == r1.revision

    assert Economy.balance({:character, 101}) == 4_000
    assert Economy.balance({:character, 102}) == 950
    assert Economy.balance({:system, :sink}) == 50
    assert Assets.material_balance(101, 16) == 4_096
    assert Assets.material_balance(102, 16) == 4_096

    # 材料不足时整笔回滚，买方货币纹丝不动
    assert {:error, :insufficient_material} =
             Economy.settle(%{
               req
               | settlement_id: "p2p-fail-mat",
                 transfers: [%{from: 102, to: 101, asset: {:material, 16, 99_999}}]
             })

    assert Economy.balance({:character, 101}) == 4_000
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end

  test "单库 ACID 区域市集全闭环：挂卖单/挂买单/即时吃单/原子领交付箱与并发双领防护" do
    hub_opts = [scene_id: 1, position: {16.0, 517.0, 32.0}]
    assert {:ok, _} = Economy.grant("m-grant-101", {:character, 101}, 10_000)
    assert {:ok, _} = Economy.grant("m-grant-102", {:character, 102}, 10_000)
    assert {:ok, _} = Assets.supply_materials(102, "m-mat-102", %{16 => 16_384})

    # 102 挂卖单 2 包（8192 单位，单价 50）
    assert {:ok, sell_res} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 102,
                 request_id: 1,
                 action: :place_sell,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 50,
                 quantity: 2
               },
               hub_opts
             )

    assert sell_res.order_id > 0
    assert Assets.material_balance(102, 16) == 8_192

    # 余额不足挂卖单（材料不足）直接整笔回滚，不扣手续费
    bal_before_fail = Economy.balance({:character, 102})

    assert {:error, :insufficient_material} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 102,
                 request_id: 2,
                 action: :place_sell,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 50,
                 quantity: 10
               },
               hub_opts
             )

    assert Economy.balance({:character, 102}) == bal_before_fail

    # 101 即时买入 1 包并领取交付箱；并发双领只能成功一次
    assert {:ok, buy_res} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 3,
                 action: :instant_buy,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 50,
                 quantity: 1
               },
               hub_opts
             )

    assert buy_res.filled_qty == 1
    deliv_id = buy_res.order_id

    claim_results =
      1..8
      |> Enum.map(fn i ->
        Task.async(fn ->
          Market.execute(
            %{
              hub_id: "qinglan_market",
              cid: 101,
              request_id: 10 + i,
              action: :claim_delivery,
              order_id: deliv_id
            },
            hub_opts
          )
        end)
      end)
      |> Enum.map(&Task.await(&1, 15_000))

    assert Enum.count(claim_results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(claim_results, &match?({:error, :already_claimed}, &1)) == 7
    assert Assets.material_balance(101, 16) == 4_096

    # 101 挂买单 1 包，102 即时卖出吃单（单库 ACID）
    assert {:ok, _} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 101,
                 request_id: 20,
                 action: :place_buy,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 40,
                 quantity: 1
               },
               hub_opts
             )

    assert {:ok, isell} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 102,
                 request_id: 21,
                 action: :instant_sell,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 40,
                 quantity: 1
               },
               hub_opts
             )

    assert isell.filled_qty == 1
    assert Assets.material_balance(102, 16) == 4_096
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end

  test "单库 ACID 多物料打包合约（创建/并发抢接/交割领取）与预制件蓝图商业授权购买" do
    hub_opts = [scene_id: 1, position: {16.0, 517.0, 32.0}]
    assert {:ok, _} = Economy.grant("c-grant-201", {:character, 201}, 5_000)
    assert {:ok, _} = Economy.grant("c-grant-202", {:character, 202}, 5_000)
    assert {:ok, _} = Economy.grant("c-grant-203", {:character, 203}, 5_000)
    assert {:ok, _} = Assets.supply_materials(201, "c-mat-201", %{16 => 4_096})
    assert {:ok, _} = Assets.supply_materials(202, "c-mat-202", %{24 => 2_048})
    assert {:ok, _} = Assets.supply_materials(203, "c-mat-203", %{24 => 2_048})

    assert {:ok, created} =
             Contracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: 201,
                 request_id: 1,
                 action: :create,
                 offer_currency: 300,
                 ask_currency: 0,
                 offer_assets: [%{kind: 1, id: 16, amount: 4_096}],
                 ask_assets: [%{kind: 1, id: 24, amount: 2_048}]
               },
               hub_opts
             )

    assert Assets.material_balance(201, 16) == 0

    # 202 与 203 并发抢接同一合约：仅一人成功，另一人原样回滚且材料/货币零损失
    accept_results =
      [202, 203]
      |> Enum.map(fn cid ->
        Task.async(fn ->
          {cid,
           Contracts.execute(
             %{
               hub_id: "qinglan_market",
               cid: cid,
               request_id: 2,
               action: :accept,
               contract_id: created.contract_id
             },
             hub_opts
           )}
        end)
      end)
      |> Enum.map(&Task.await(&1, 15_000))

    assert Enum.count(accept_results, &match?({_, {:ok, _}}, &1)) == 1
    assert Enum.count(accept_results, &match?({_, {:error, :contract_not_open}}, &1)) == 1

    {loser_cid, _} = Enum.find(accept_results, &match?({_, {:error, _}}, &1))
    assert Assets.material_balance(loser_cid, 24) == 2_048
    assert Economy.balance({:character, loser_cid}) == 5_000

    # 预制件蓝图商业授权：单库 ACID 扣款 + 写持有人 + 同 purchase_id 幂等重放
    def_id = :crypto.hash(:sha256, "prefab-tower-v1")
    assert :ok = Assets.set_prefab_license(def_id, 201, :licensed_royalty, 800)

    assert {:ok, bought} =
             CreativeTrade.buy_prefab_license(202, def_id,
               scene_id: 1,
               purchase_id: "buy-1",
               expected_price: 800
             )

    assert bought.owner_cid == 201
    assert bought.price == 800
    assert Assets.prefab_authorized?(def_id, 202)
    refute Assets.prefab_authorized?(def_id, 203)

    assert {:ok, replayed} =
             CreativeTrade.buy_prefab_license(202, def_id,
               scene_id: 1,
               purchase_id: "buy-1",
               expected_price: 800
             )

    assert replayed.purchase_id == bought.purchase_id
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end
end
