defmodule WorldServer.CreativeTradeTest do
  @moduledoc "只测试：真实隔离 PG 验证蓝图商业授权与法术抄本单库 ACID 交割、重放幂等与报价变更保护。"
  use ExUnit.Case, async: false

  alias CharacterServer.{Assets, CreativeTrade}
  alias DataService.{CharacterSpells, Economy, Repo}

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE character_asset_receipts, prefab_license_holders, prefab_licenses,
                     economy_entries, economy_transactions, economy_settlements, economy_accounts
      RESTART IDENTITY CASCADE
      """,
      []
    )

    :ok
  end

  test "上架抄本免费复制，目录摘要变更自动撤单" do
    {:ok, %{spell_id: id}} = CharacterSpells.create(601, "火", <<1>>, <<0::256>>)
    assert {:ok, _} = CreativeTrade.set_spell_listing(601, id, true, 0)

    assert {:ok, %{name: "炎"}} =
             CreativeTrade.buy_spell_recipe(602, 601, id, 0,
               purchase_id: "free",
               spell_name: "炎",
               expected_digest: <<0::256>>
             )

    {:ok, _} = CharacterSpells.update(601, id, "火", <<1>>, <<1::256>>)
    assert {:ok, %{listed_for_sale: false}} = CreativeTrade.spell_listing(601, id)
  end

  test "蓝图商业授权单库 ACID：首次成交、改价后同号重放、重复购买拒绝与报价变动拒绝", %{test: test} do
    id = :crypto.hash(:sha256, "prefab-creative-trade-test")
    assert :ok = Assets.set_prefab_license(id, 301, :licensed_royalty, 400)
    assert {:ok, _} = Economy.grant(Atom.to_string(test), {:character, 302}, 1000)
    opts = [scene_id: 8, purchase_id: "first", expected_price: 400]

    assert {:error, :price_required} =
             CreativeTrade.buy_prefab_license(302, id, Keyword.delete(opts, :expected_price))

    assert {:ok, %{price: 400, owner_cid: 301} = paid} =
             CreativeTrade.buy_prefab_license(302, id, opts)

    assert Assets.prefab_authorized?(id, 302)
    assert :ok = Assets.set_prefab_license(id, 301, :licensed_royalty, 500)
    assert {:ok, ^paid} = CreativeTrade.buy_prefab_license(302, id, opts)

    assert {:error, :already_licensed} =
             CreativeTrade.buy_prefab_license(
               302,
               id,
               Keyword.merge(opts, purchase_id: "second", expected_price: 500)
             )

    assert {:error, :purchase_conflict} =
             CreativeTrade.buy_prefab_license(302, id, Keyword.put(opts, :expected_price, 500))

    assert Economy.balance({:character, 302}) == 600
    assert Economy.balance({:character, 301}) == 390

    # 作者改价后 303 用旧报价购买必须整笔回滚，零扣款、不授证
    assert {:ok, _} = Economy.grant("stale-quote", {:character, 303}, 1000)
    assert {:error, :price_changed} = CreativeTrade.buy_prefab_license(303, id, opts)
    assert Economy.balance({:character, 303}) == 1000
    refute Assets.prefab_authorized?(id, 303)

    # 303 用新报价 500 购买成功
    assert {:ok, %{price: 500}} =
             CreativeTrade.buy_prefab_license(
               303,
               id,
               Keyword.merge(opts, purchase_id: "updated", expected_price: 500)
             )

    assert Assets.prefab_authorized?(id, 303)
    assert Economy.balance({:character, 303}) == 500
    assert Economy.balance({:character, 301}) == 878
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()
  end
end
