Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldServer.CreativeTradeTest do
  @moduledoc "只测试：真实隔离 PG、文件日志和未注册 World，验证授权结算与拒绝补偿。"
  use ExUnit.Case, async: false

  alias DataService.Economy
  alias VoxelRegion.World
  alias WorldServer.CreativeTrade

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  test "上架抄本免费复制，目录摘要变更自动撤单" do
    alias DataService.CharacterSpells
    {:ok, %{spell_id: id}} = CharacterSpells.create(601, "火", <<1>>, <<0::256>>)
    assert {:ok, _} = CreativeTrade.set_spell_listing(601, id, true, 0)

    assert {:ok, %{name: "炎"}} =
             CreativeTrade.buy_spell_recipe(602, 601, id, 0, purchase_id: "free", spell_name: "炎")

    {:ok, _} = CharacterSpells.update(601, id, "火", <<1>>, <<1::256>>)
    assert {:ok, %{listed_for_sale: false}} = CreativeTrade.spell_listing(601, id)
  end

  test "预留和同笔授权收据、已提交重放、重复购买拒绝和改价退款", %{test: test} do
    root =
      Path.join(
        System.tmp_dir!(),
        "license_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    w =
      start_supervised!(
        {World,
         source: VoxelRegion.TestSupport.Source,
         root: root,
         observer: self(),
         name: nil,
         log: VoxelRegion.OverlayLog.File,
         production_materials: [11],
         prefab_catalog_path: Path.join(root, "prefabs")}
      )

    actor = %{
      cid: 301,
      player: self(),
      gate: self(),
      identity: {301, 1},
      refresh: fn _, _ -> {:ok, %{cid: 301}} end
    }

    bytes = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    assert {:ok, id} = World.publish_prefab(w, actor, bytes, "石块")
    assert {:ok, _} = World.set_prefab_license(w, actor, id, :licensed_royalty, 400)
    assert {:ok, _} = Economy.grant(Atom.to_string(test), {:character, 302}, 1000)
    opts = [world_ref: w, scene_id: 8, purchase_id: "first", expected_price: 400]

    assert {:error, :world_unavailable} =
             CreativeTrade.buy_prefab_license(302, id, Keyword.delete(opts, :world_ref))

    assert {:error, :price_required} =
             CreativeTrade.buy_prefab_license(302, id, Keyword.delete(opts, :expected_price))

    assert {:ok, %{price: 400, world_seq: seq, purchase_id: sid} = paid} =
             CreativeTrade.buy_prefab_license(302, id, opts)

    assert {:already_committed, ^seq} = World.cancel_trade_receipt(w, sid)
    assert %{status: "committed", world_seq: ^seq} = Economy.get_settlement(sid)
    assert {:ok, _} = World.set_prefab_license(w, actor, id, :licensed_royalty, 500)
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
    assert Economy.balance({:escrow, sid}) == 0

    # 模拟预留后作者改价，按同一笔预留恢复时必须在交付处拒绝并退款。
    assert {:ok, _} = Economy.grant("stale-quote", {:character, 303}, 1000)
    stale = "prefab:8:303:first"

    assert {:ok, _} =
             Economy.reserve_settlement(stale, %{
               kind: "prefab_license",
               scene_id: 8,
               payer_cid: 303,
               payee_cid: 301,
               gross_currency: 400,
               tax_currency: 10,
               payload: %{"definition_id" => Base.encode64(id)},
               expires_at: DateTime.add(DateTime.utc_now(), 30)
             })

    assert {:error, :price_changed} = CreativeTrade.buy_prefab_license(303, id, opts)
    assert %{status: "aborted"} = Economy.get_settlement(stale)
    assert Economy.balance({:character, 303}) == 1000
    refute World.prefab_license_status(w, id, 303).licensed
    assert :cancelled = World.cancel_trade_receipt(w, stale)

    # 模拟 World 已写收据、编排器在 PG 终结前退出。恢复器应补放款且重放返回原序号。
    pending = "prefab:8:303:interrupted"

    assert {:ok, _} =
             Economy.reserve_settlement(pending, %{
               kind: "prefab_license",
               scene_id: 8,
               payer_cid: 303,
               payee_cid: 301,
               gross_currency: 500,
               tax_currency: 12,
               payload: %{"definition_id" => Base.encode64(id)},
               expires_at: DateTime.add(DateTime.utc_now(), 30)
             })

    assert {:ok, delivered} =
             World.grant_prefab_license(w, id, %{
               purchase_id: pending,
               buyer_cid: 303,
               owner_cid: 301,
               expected_price: 500
             })

    assert %{committed: 1, aborted: 0, deferred: 0} =
             WorldServer.Economy.Reconciler.reconcile_once(
               now: DateTime.add(DateTime.utc_now(), 31),
               world_resolver: fn 8 -> {:ok, w} end
             )

    assert {:ok, %{world_seq: ^delivered}} =
             CreativeTrade.buy_prefab_license(
               303,
               id,
               Keyword.merge(opts, purchase_id: "interrupted", expected_price: 500)
             )

    assert Economy.balance({:character, 303}) == 500
    assert Economy.balance({:character, 301}) == 878
  end
end
