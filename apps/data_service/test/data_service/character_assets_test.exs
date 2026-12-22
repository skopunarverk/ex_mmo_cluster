defmodule DataService.CharacterAssetsTest do
  @moduledoc """
  权威层单测（真实隔离 PostgreSQL）：验证 `DataService.CharacterAssets` 的单库 ACID 不变量：
  1. 并发 P2P 钱↔料/物品原子结算（无 Escrow/World Saga）：货币零和、材料/物品守恒、同 key 重放幂等；
  2. 物品转出归零时自动吊销装备槽；余额/材料不足时整笔回滚零副作用；
  3. 地形↔背包幂等桥接（`debit_for_terrain` / `credit_from_terrain` / `refund_terrain_receipt`）；
  4. 蓝图授权单库 ACID 成交、施法能量账、信标调谐与食物回执。
  """
  use ExUnit.Case, async: false

  alias DataService.{CharacterAssets, Economy, Repo}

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
        economy_entries,
        economy_transactions,
        economy_settlements,
        economy_accounts
      RESTART IDENTITY CASCADE
      """,
      []
    )

    :ok
  end

  test "并发使用同一版最后一份材料只能成功一次，拒写不留扣款或凭证" do
    assert {:ok, _} = CharacterAssets.supply_materials(101, "last", %{11 => 1})
    versions = CharacterAssets.character_snapshot(101).material_versions
    deltas = %{material_deltas: %{11 => -1}, phase_updates: %{}}

    assert {:error, :refused} =
             CharacterAssets.commit_terrain(101, "a", deltas, versions, fn ->
               {:error, :refused}
             end)

    assert CharacterAssets.material_balance(101, 11) == 1

    results =
      for key <- ["a", "b"] do
        Task.async(fn ->
          CharacterAssets.commit_terrain(101, key, deltas, versions, fn -> :ok end)
        end)
      end
      |> Task.await_many()

    assert Enum.count(results, &match?({:ok, %{replayed: false}}, &1)) == 1
    assert {:error, :stale_character_material} in results
    assert CharacterAssets.material_balance(101, 11) == 0
  end

  test "相态库存保留非整数完整度，负量整笔回滚，清空不残留" do
    for {units, idx} <- Enum.with_index([2_621_440.0, 17.125, 0.0]) do
      assert {:ok, _} =
               CharacterAssets.apply_terrain_deltas(101, "phase-#{idx}", %{
                 phase_updates: %{21 => {4.5, units}}
               })

      assert {0, 4.5, ^units} = CharacterAssets.material_phase(101, 21)
      assert CharacterAssets.character_snapshot(101).phase_inventory[{101, 21}] == {4.5, units}
    end

    assert {:error, :invalid_phase_inventory} =
             CharacterAssets.apply_terrain_deltas(101, "bad", %{
               material_deltas: %{21 => 2},
               phase_updates: %{21 => {1.0, -0.1}}
             })

    assert CharacterAssets.material_phase(101, 21) === {0, 4.5, 0.0}

    assert {:ok, _} =
             CharacterAssets.apply_terrain_deltas(101, "empty", %{
               phase_updates: %{21 => {0.0, 0.0}}
             })

    assert CharacterAssets.character_snapshot(101).phase_inventory == %{}

    assert {:ok, _} =
             CharacterAssets.apply_terrain_deltas(101, "broken", %{
               material_deltas: %{20 => 1},
               phase_updates: %{20 => {0.0, 0.0}}
             })

    assert CharacterAssets.character_snapshot(101).phase_inventory == %{{101, 20} => {0.0, 0.0}}
  end

  test "单库 ACID 钱↔料双边结算守恒、含税、幂等重放，余额不足时整笔回滚" do
    assert {:ok, _} = Economy.grant("seed:cur:1001", {:character, 1001}, 5_000)
    assert {:ok, _} = CharacterAssets.supply_materials(1002, "seed:mat:1002", %{11 => 100})

    req = %{
      settlement_id: "acid-trade-1",
      kind: "p2p_trade",
      scene_id: 1,
      payer_cid: 1001,
      payee_cid: 1002,
      gross_currency: 1_000,
      tax_currency: 25,
      transfers: [%{from: 1002, to: 1001, asset: {:material, 11, 40}}],
      meta: %{"source" => "test"}
    }

    assert {:ok, r1} = CharacterAssets.settle_atomic(req)
    assert r1.status == "committed"
    assert r1.replayed == false
    assert Economy.balance({:character, 1001}) == 4_000
    assert Economy.balance({:character, 1002}) == 975
    assert Economy.balance({:system, :sink}) == 25
    assert CharacterAssets.material_balance(1002, 11) == 60
    assert CharacterAssets.material_balance(1001, 11) == 40
    assert %{ok: true, total_balance: 0, orphan_escrows: 0} = Economy.audit_zero_sum()

    # 幂等重放不重复扣款或扣料
    assert {:ok, r2} = CharacterAssets.settle_atomic(req)
    assert r2.replayed == true
    assert r2.revision == r1.revision
    assert Economy.balance({:character, 1001}) == 4_000
    assert CharacterAssets.material_balance(1002, 11) == 60

    # 材料不足时货币与材料整笔回滚
    assert {:error, :insufficient_material} =
             CharacterAssets.settle_atomic(%{
               req
               | settlement_id: "acid-trade-short",
                 transfers: [%{from: 1002, to: 1001, asset: {:material, 11, 999}}]
             })

    assert Economy.balance({:character, 1001}) == 4_000
    assert CharacterAssets.material_balance(1002, 11) == 60
  end

  test "并发双向钱↔料互换零死锁且总量精确守恒" do
    assert {:ok, _} = Economy.grant("c:1", {:character, 101}, 10_000)
    assert {:ok, _} = Economy.grant("c:2", {:character, 102}, 10_000)
    assert {:ok, _} = CharacterAssets.supply_materials(101, "m:1", %{11 => 1_000})
    assert {:ok, _} = CharacterAssets.supply_materials(102, "m:2", %{11 => 1_000})

    tasks =
      for i <- 1..10 do
        [
          Task.async(fn ->
            CharacterAssets.settle_atomic(%{
              settlement_id: "conc-ab-#{i}",
              kind: "p2p_trade",
              scene_id: 1,
              payer_cid: 101,
              payee_cid: 102,
              gross_currency: 100,
              tax_currency: 0,
              transfers: [%{from: 102, to: 101, asset: {:material, 11, 10}}],
              meta: %{}
            })
          end),
          Task.async(fn ->
            CharacterAssets.settle_atomic(%{
              settlement_id: "conc-ba-#{i}",
              kind: "p2p_trade",
              scene_id: 1,
              payer_cid: 102,
              payee_cid: 101,
              gross_currency: 60,
              tax_currency: 0,
              transfers: [%{from: 101, to: 102, asset: {:material, 11, 5}}],
              meta: %{}
            })
          end)
        ]
      end
      |> List.flatten()

    results = Task.await_many(tasks, 15_000)
    assert Enum.all?(results, &match?({:ok, %{status: "committed"}}, &1))
    assert Economy.balance({:character, 101}) == 9_600
    assert Economy.balance({:character, 102}) == 10_400
    assert CharacterAssets.material_balance(101, 11) == 1_050
    assert CharacterAssets.material_balance(102, 11) == 950
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "物品转出归零自动吊销装备槽，蓝图授权单库 ACID 成交" do
    slots = [{"head", 11}]

    assert {:ok, _} =
             CharacterAssets.credit_from_terrain(201, "craft:201:1", %{items: [{{1, slots}, 1}]})

    assert {:ok, _} = CharacterAssets.set_loadout_slot(201, :main_hand, 1, slots)
    assert %{main_hand: {1, ^slots}} = CharacterAssets.loadout(201)

    assert {:ok, res} =
             CharacterAssets.settle_atomic(%{
               settlement_id: "item-xfer-1",
               kind: "p2p_trade",
               scene_id: 1,
               payer_cid: 202,
               payee_cid: 201,
               gross_currency: 0,
               tax_currency: 0,
               transfers: [%{from: 201, to: 202, asset: {:item, 1, slots, 1}}],
               meta: %{}
             })

    assert res.revoked_cids == [201]
    assert CharacterAssets.loadout(201) == %{}
    assert CharacterAssets.item_balances(202) == [%{item_id: 1, slots: slots, count: 1}]

    # 蓝图授权单库 ACID
    def_id = :crypto.hash(:sha256, "prefab-demo-1")
    assert :ok = CharacterAssets.set_prefab_license(def_id, 201, :licensed_royalty, 500)
    assert {:ok, _} = Economy.grant("lic:202", {:character, 202}, 1_000)

    assert {:ok, lic} =
             CharacterAssets.settle_prefab_license_atomic(%{
               settlement_id: "lic-buy-1",
               scene_id: 1,
               definition_id: def_id,
               payer_cid: 202,
               gross_currency: 500,
               tax_bps: 250
             })

    assert lic.owner_cid == 201
    assert lic.fee == 12
    assert CharacterAssets.prefab_authorized?(def_id, 202)
    assert Economy.balance({:character, 202}) == 500
    assert Economy.balance({:character, 201}) == 488
    assert Economy.balance({:system, :sink}) == 12
  end

  test "地形↔背包幂等预扣、退款、入账与施法账/信标调谐/食物回执" do
    assert {:ok, _} = CharacterAssets.supply_materials(301, "init:301", %{11 => 500})
    assert {:ok, _} = CharacterAssets.ensure_caster_state(301, 5_000_000)

    # 预扣幂等 + 地形失败幂等退还
    assert {:ok, d1} =
             CharacterAssets.debit_for_terrain(301, "build:1", %{
               materials: %{11 => 120},
               energy_mj: 250_000
             })

    assert d1.replayed == false

    assert {:ok, d2} =
             CharacterAssets.debit_for_terrain(301, "build:1", %{
               materials: %{11 => 120},
               energy_mj: 250_000
             })

    assert d2.replayed == true
    assert CharacterAssets.material_balance(301, 11) == 380
    assert CharacterAssets.caster_state(301).energy_mj == 4_750_000

    assert {:ok, r1} = CharacterAssets.refund_terrain_receipt("build:1")
    assert r1.status == "refunded"
    assert {:ok, r2} = CharacterAssets.refund_terrain_receipt("build:1")
    assert r2.replayed == true
    assert CharacterAssets.material_balance(301, 11) == 500
    assert CharacterAssets.caster_state(301).energy_mj == 5_000_000

    # 信标调谐与食物回执
    assert :ok = CharacterAssets.attune_beacon(301, "ortutol_plaza")
    assert CharacterAssets.beacon_attuned?(301, "ortutol_plaza")
    assert CharacterAssets.beacon_attunements(301) == ["ortutol_plaza"]

    assert {:ok, seq} =
             CharacterAssets.record_food_receipt(301, "eat:301:1", %{material: 41, units: 100})

    assert [%{seq: ^seq, receipt: %{material: 41, units: 100}}] =
             CharacterAssets.food_receipts(301)

    assert :ok = CharacterAssets.ack_food_receipts(301, seq)
    assert CharacterAssets.food_receipts(301) == []
  end

  test "施法并发只接受同一版本一次，日志与扣款同成同败，重放不再扣款" do
    alias DataService.Voxel.OverlayLogStore
    {:ok, _} = CharacterAssets.ensure_caster_state(501, 100)
    changes = %{501 => %{expected_rev: 1, delta_mj: -20}}
    cv = System.unique_integer([:positive])
    row = %{seq: 1, ordinal: 0, kind: 0, level: 0, region: {0, 0, 0}, payload: <<1>>}

    results =
      for i <- 1..2 do
        Task.async(fn ->
          key = "caster:#{i}"
          {OverlayLogStore.append(cv, [%{row | seq: i}], caster_op: {key, changes}), key}
        end)
      end
      |> Task.await_many()

    assert [{:ok, key}] = Enum.filter(results, &(elem(&1, 0) == :ok))

    assert {{:error, :caster_revision_conflict}, _} =
             List.keyfind(results, {:error, :caster_revision_conflict}, 0)

    assert [logged] = OverlayLogStore.read_all(cv)
    assert {:ok, %{replayed: true}} = CharacterAssets.apply_caster_changes(key, changes)

    assert_raise Postgrex.Error, fn ->
      OverlayLogStore.append(cv, [logged],
        caster_op: {"dup", %{501 => %{expected_rev: 2, delta_mj: -5}}}
      )
    end

    assert %{501 => %{energy_mj: 80, revision: 2}} = CharacterAssets.caster_states([501])
  end

  test "开户冲突与多人透支整笔回滚，拒绝后回执可用" do
    open = %{501 => %{expected_rev: :unopened, delta_mj: 300}}
    assert {:ok, _} = CharacterAssets.apply_caster_changes("open", open)

    assert {:error, :caster_revision_conflict} =
             CharacterAssets.apply_caster_changes("other", open)

    {:ok, _} = CharacterAssets.ensure_caster_state(502, 50)

    changes = %{
      501 => %{expected_rev: 1, delta_mj: -50},
      502 => %{expected_rev: 1, delta_mj: -51}
    }

    assert {:error, :insufficient_caster_energy} =
             CharacterAssets.apply_caster_changes("pair", changes)

    assert %{energy_mj: 300, revision: 1} = CharacterAssets.caster_state(501)

    assert {:ok, %{replayed: false}} =
             CharacterAssets.apply_caster_changes("pair", put_in(changes[502].delta_mj, -50))
  end

  test "超容量进图不销毁余额，同回合重放不补发" do
    {:ok, _} = CharacterAssets.ensure_caster_state(502, 101)
    op = {:refill_to_capacity, 502, 100}

    assert {:ok, %{before_mj: 101, after_mj: 101, granted_mj: 0, replayed: false}} =
             CharacterAssets.apply_caster_changes("episode", op)

    assert {:ok, _} =
             CharacterAssets.apply_caster_changes("spent", %{
               502 => %{expected_rev: 2, delta_mj: -80}
             })

    assert {:ok, %{after_mj: 21, granted_mj: 0, replayed: true}} =
             CharacterAssets.apply_caster_changes("episode", op)
  end
end
