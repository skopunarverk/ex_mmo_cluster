# 契约：GateServer.Session.Dispatch 隔离沙盒顶层模块与账号隔离门控（S3）。
# 层次：权威层单测（桩依赖 ForbiddenDep，证明隔离世界零触碰主世界 PG 与受禁模块）。
defmodule GateServer.Session.WorldProfileDispatchTest do
  use ExUnit.Case, async: true

  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.{Session, WorldProfile}

  defmodule ForbiddenDep do
    @moduledoc false
    def snapshot(_cid), do: flunk("must not touch main-world spellbook PG")
    def create(_cid, _n, _p, _d), do: flunk("must not mutate main-world spellbook PG")
    def query(_hub, _cid, _opts), do: flunk("must not touch main-world market/contracts PG")
    def execute(_req, _opts), do: flunk("must not mutate main-world market/contracts PG")
    def query_board(_cid, _t, _o), do: flunk("must not touch main-world orders PG")
    def execute_action(_cid, _t, _a, _k, _o), do: flunk("must not mutate main-world orders PG")
    def query_snapshot(_cid, _w, _o), do: flunk("must not touch main-world sovereignty PG")
    def equipment_state(_ref, _cid), do: flunk("must not read main-world equipment")
    def equipment_state(_ref, _cid, _gate), do: flunk("must not read main-world equipment")
    def inspect_consumable(_ref, _id, _slots), do: flunk("must not read main-world consumables")

    def item_balances(_ref, _cid),
      do: flunk("must not read world item balances in isolated sandbox")

    def craft_item(_ref, _actor, _craft), do: flunk("must not craft items in isolated sandbox")
  end

  setup do
    {:ok, sandbox} = WorldProfile.sandbox_default("sbx_gate_test")
    identity = %Session.Identity{session_epoch: 1, scene_id: 10_000, scene_epoch: 1}
    ref = make_ref()

    state = %{
      status: :in_scene,
      voxim_overlay: true,
      world_profile: sandbox,
      identity: identity,
      cid: 42_001,
      sink: Sink.quic(self(), ref),
      economy_wallet_reader: fn _cid -> flunk("must not read main-world PG wallet") end,
      economy_settler: fn _req -> flunk("must not settle main-world PG economy") end,
      market_mod: ForbiddenDep,
      contracts_mod: ForbiddenDep,
      orders_mod: ForbiddenDep,
      sovereignty_wire_mod: ForbiddenDep,
      spell_book_mod: ForbiddenDep
    }

    {:ok, state: state, identity: identity, ref: ref}
  end

  test "隔离沙盒在 Gate Dispatch 边界硬截断经济/市场/合约/行会/蓝图/主权/法术书，零触碰主世界 PG", %{
    state: state,
    identity: identity
  } do
    # 1. wallet_query -> 0/0，绝不调 economy_wallet_reader
    assert {:ok, _} =
             Dispatch.handle(
               {:wallet_query, %Session.WalletQuery{identity: identity, request_id: 1}},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1, %Session.WalletState{balance: 0, revision: 0}}

    # 2. market_query / market_action -> module_disabled
    assert {:ok, _} =
             Dispatch.handle(
               {:market_query,
                %Session.MarketQuery{
                  identity: identity,
                  request_id: 2,
                  hub_id: 1,
                  asset_kind: 1,
                  asset_id: 1
                }},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.MarketResult{request_id: 2, status: 1, reason: "module_disabled"}}

    assert {:ok, _} =
             Dispatch.handle(
               {:market_action,
                %Session.MarketAction{
                  identity: identity,
                  request_id: 3,
                  hub_id: 1,
                  action: 1,
                  order_id: 0,
                  asset_kind: 1,
                  asset_id: 1,
                  unit_price: 10,
                  quantity: 1
                }},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.MarketResult{request_id: 3, status: 1, reason: "module_disabled"}}

    # 3. contract_query / contract_action -> module_disabled
    assert {:ok, _} =
             Dispatch.handle(
               {:contract_query,
                %Session.ContractQuery{identity: identity, request_id: 4, hub_id: 1, scope: 0}},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ContractResult{request_id: 4, status: 1, reason: "module_disabled"}}

    # 4. order_board_query / order_board_action -> module_disabled
    assert {:ok, _} =
             Dispatch.handle(
               {:order_board_query,
                %Session.OrderBoardQuery{identity: identity, request_id: 5, target_id: "hub"}},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.OrderBoardResult{request_id: 5, ok: 0, reason: "module_disabled"}}

    # 5. creative_license_action -> module_disabled
    assert {:ok, _} =
             Dispatch.handle(
               {:creative_license_action,
                %Session.CreativeLicenseAction{
                  identity: identity,
                  request_id: 6,
                  action: 1,
                  target_id: "p1",
                  target_cid: 0,
                  mode: 1,
                  price: 10,
                  spell_name: ""
                }},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.CreativeLicenseResult{
                      request_id: 6,
                      ok: 0,
                      reason: "module_disabled"
                    }}

    # 6. sovereignty_query / sovereignty_action / org_query / org_action -> module_disabled
    assert {:ok, _} =
             Dispatch.handle(
               {:sovereignty_query,
                %Session.SovereigntyQuery{
                  identity: identity,
                  request_id: 7,
                  world_id: "sbx_gate_test",
                  zone_x: 0,
                  zone_z: 0,
                  radius_units: 1
                }},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.SovereigntyResult{request_id: 7, ok: 0, reason: "module_disabled"}}

    assert {:ok, _} =
             Dispatch.handle(
               {:org_query, %Session.OrgQuery{identity: identity, request_id: 8}},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.OrgResult{request_id: 8, ok: 0, reason: "module_disabled"}}

    # 7. spell_book_sync -> 空法术书；spell_book_action -> account_isolated
    assert {:ok, _} = Dispatch.handle({:spell_book_sync, %{request_id: 9}}, state)

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.SpellBookState{request_id: 9, spells: [], has_skill_bar: 0}}

    assert {:ok, _} =
             Dispatch.handle(
               {:spell_book_action,
                %Session.SpellBookAction{
                  identity: identity,
                  request_id: 10,
                  action: 1,
                  spell_id: 0,
                  name: "fireball",
                  catalog_digest: <<0::256>>,
                  program: <<>>,
                  skill_bar: []
                }},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.SpellBookResult{
                      request_id: 10,
                      status: 1,
                      reason: "account_isolated"
                    }}

    # 8. 即使隔离沙盒启用 modules.economy=true，trade_action 也必须被硬截断，绝不结算主世界 PG 钱包
    {:ok, isolated_with_econ} =
      WorldProfile.sandbox_default("sbx_econ_iso", %{modules: %{economy: true}})

    econ_state =
      state
      |> Map.put(:world_profile, isolated_with_econ)
      |> Map.put(:scene, ForbiddenDep)

    assert {:ok, _} =
             Dispatch.handle(
               {:trade_action,
                %Session.TradeAction{
                  identity: identity,
                  request_id: 11,
                  action: 1,
                  trade_id: 0,
                  target_id: 99,
                  revision: 0,
                  currency: 100,
                  assets: []
                }},
               econ_state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.TradeResult{request_id: 11, status: 1, reason: "module_disabled"}}

    # 9. service_directory_query 在隔离且关闭经济的沙盒中直接返回空列表
    assert {:ok, _} =
             Dispatch.handle(
               {:service_directory_query,
                %Session.ServiceDirectoryQuery{identity: identity, request_id: 12}},
               state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ServiceDirectory{request_id: 12, endpoints: []}}

    # 10. equipment_ready / equipment_action / item_use_action 在隔离沙盒绝不读取主世界装备/消耗品
    iso_equip_state = Map.merge(state, %{world_mod: ForbiddenDep, world_ref: :unused_ref})
    assert {:ok, _} = Dispatch.handle({:equipment_ready, %{request_id: 0}}, iso_equip_state)
    refute_receive {:mmo_reliable, ^identity, 1, %Session.EquipmentState{}}

    assert {:ok, _} =
             Dispatch.handle(
               {:equipment_action,
                %Session.EquipmentAction{
                  identity: identity,
                  request_id: 13,
                  action: 1,
                  slot: 1,
                  item_id: 1,
                  slots_text: ""
                }},
               iso_equip_state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.EquipmentState{request_id: 13, ok: 0, reason: "account_isolated"}}

    assert {:ok, _} =
             Dispatch.handle(
               {:item_use_action,
                %Session.ItemUseAction{
                  identity: identity,
                  request_id: 14,
                  item_id: 1,
                  slots_text: ""
                }},
               iso_equip_state
             )

    # 11. item_query / item_craft_action 与装备/消耗品保持同一隔离契约
    assert {:ok, _} =
             Dispatch.handle(
               {:item_query, %Session.ItemQuery{identity: identity, request_id: 15}},
               iso_equip_state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ItemInventoryState{request_id: 15, items: []}}

    assert {:ok, _} =
             Dispatch.handle(
               {:item_craft_action,
                %Session.ItemCraftAction{
                  identity: identity,
                  request_id: 16,
                  item_id: 1,
                  slots_text: "",
                  has_station: 0,
                  station_x: 0,
                  station_y: 0,
                  station_z: 0
                }},
               iso_equip_state
             )

    assert_receive {:mmo_reliable, ^identity, 1,
                    %Session.ItemActionResult{request_id: 16, ok: 0, reason: "account_isolated"}}
  end
end
