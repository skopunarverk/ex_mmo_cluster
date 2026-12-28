Code.require_file("item_case.exs", __DIR__)

defmodule GateServer.Session.GameplayLoopDispatchTest do
  @moduledoc """
  只测试（GateServer 权威派发集成，真实 `VoxelRegion.World`）：
  验证 Hello 70 控制流四条派发路径（`item_query`、`item_craft_action`、`prospect_action`、
  `creative_license_action`）经 `GateServer.Session.Dispatch` 正确调用 World 权威接口，
  并按协议顺序推送回执、最新物品库存与钱包更新。
  """
  use GateServer.Session.ItemCase, async: false

  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.Session
  alias VoxelRegion.World

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  defp license(state, action, target, price, request_id, seller \\ 0) do
    req = %Session.CreativeLicenseAction{
      identity: state.identity,
      request_id: request_id,
      action: action,
      target_id: target,
      target_cid: seller,
      mode: if(action == 6, do: 0, else: 1),
      price: price,
      spell_name: ""
    }

    assert {:ok, bytes} = Session.Codec.encode(req)
    assert {:ok, decoded} = Session.Codec.decode(bytes)
    assert {:ok, _} = Dispatch.handle({:creative_license_action, decoded}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.CreativeLicenseResult{request_id: ^request_id} = reply}

    assert {:ok, packet} = Session.Codec.encode(reply)
    assert {:ok, ^reply} = Session.Codec.decode(packet)
    reply
  end

  defp program(id) do
    samples =
      Path.expand("../../../../voxel_region/test/fixtures/magic/ir-v2-samples.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    Enum.find(samples["samples"], &(&1["id"] == id))["program_hex"]
    |> Base.decode16!(case: :lower)
  end

  @tag magic_catalog_path: VoxelRegion.Magic.Catalog.published_path()
  test "抄本报价与成交刷新钱包和法术书", %{state: state, id: id} do
    buyer = %{state | cid: 712}
    {:ok, _} = DataService.Economy.grant("spell:gate", {:character, 712}, 500)
    <<_::256>> = digest = World.magic_digest(state.world_ref)
    {:ok, spell} = DataService.CharacterSpells.create(state.cid, "风", program("draw_1mj"), digest)
    target = Integer.to_string(spell.spell_id)
    assert %{ok: 1, licensed: 0} = license(state, 5, target, 400, 81)
    assert %{ok: 1, price: 400, mode: 1} = license(buyer, 6, target, 0, 82, state.cid)

    assert %{ok: 0, reason: "magic_unavailable"} =
             license(%{buyer | world_ref: nil}, 4, target, 400, 85, state.cid)

    {:ok, stale} =
      DataService.CharacterSpells.create(state.cid, "旧风", program("draw_1mj"), <<0::256>>)

    obsolete = Integer.to_string(stale.spell_id)
    assert %{ok: 1} = license(state, 5, obsolete, 400, 86)
    assert %{ok: 0, reason: "obsolete_catalog"} = license(buyer, 4, obsolete, 400, 87, state.cid)

    assert %{ok: 1, licensed: 1, new_spell_id: copy} =
             license(buyer, 4, target, 400, 83, state.cid)

    assert_receive {:mmo_reliable, ^id, 1, %Session.WalletState{balance: 100}}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{request_id: 83, spells: [%{spell_id: ^copy}]}}

    # 断线重连后新 session_epoch 从相同 request_id 购买另一份法术，不得与旧会话收据撞键。
    {:ok, spell2} =
      DataService.CharacterSpells.create(state.cid, "火", program("fireball"), digest)

    target2 = Integer.to_string(spell2.spell_id)
    assert %{ok: 1} = license(state, 5, target2, 50, 84)
    id2 = %{id | session_epoch: id.session_epoch + 1}
    buyer2 = %{buyer | identity: id2, sink: Sink.quic(self(), id2)}

    assert %{ok: 1, licensed: 1, new_spell_id: copy2} =
             license(buyer2, 4, target2, 50, 83, state.cid)

    assert copy2 != copy
    assert_receive {:mmo_reliable, ^id2, 1, %Session.WalletState{balance: 50}}

    assert_receive {:mmo_reliable, ^id2, 1,
                    %Session.SpellBookState{request_id: 83, spells: spells2}}

    assert length(spells2) == 2
  end

  test "在线制作等待 Player 回执，打断不扣料，完成刷新库存", %{state: state, id: id} do
    # 本进程替代 Player 时间线，实际提交走真实 World。
    online = Map.put(state, :player, self())

    for rid <- [90, 91] do
      r = %Session.ItemCraftAction{
        identity: id,
        request_id: rid,
        item_id: 1,
        slots_text: "head=11",
        has_station: 0,
        station_x: 0,
        station_y: 0,
        station_z: 0
      }

      assert {:ok, _} = Dispatch.handle({:item_craft_action, r}, online)
      assert_receive {:"$gen_cast", {:craft, ^id, req, from}}

      if rid == 90 do
        GenServer.reply(from, {:error, :cast_cancelled})

        assert_receive {:mmo_reliable, ^id, 1,
                        %Session.ItemActionResult{ok: 0, reason: "cast_cancelled"}}

        assert World.item_balances(state.world_ref, state.cid) == []
      else
        {:ok, actor} = state.actor_context_reader.(state)
        GenServer.reply(from, World.craft_item(state.world_ref, actor, req))
        assert_receive {:mmo_reliable, ^id, 1, %Session.ItemActionResult{ok: 1}}, 1000
        assert_receive {:mmo_reliable, ^id, 1, %Session.ItemInventoryState{items: [%{count: 1}]}}
      end
    end
  end

  test "静止连接经真实 World 收到柜台安装、挖除与复原后的完整目录", %{world: w, state: state, id: id} do
    # 传输与编辑 worker 用本进程邮箱替代，真实连接回调组装派发上下文。
    alias GateServer.Session.QuicConnection

    conn = %QuicConnection{
      identity: id,
      cid: state.cid,
      voxim_overlay: true,
      route: %{world_ref: w, scene_ref: nil},
      edit_worker: self(),
      reliable: %{1 => :queue.new()}
    }

    assert {:ok, _} =
             Dispatch.handle(
               {:service_directory_query,
                %Session.ServiceDirectoryQuery{identity: id, request_id: 1}},
               state
             )

    assert_receive {:service_anchor_source, ^w} = source
    {:noreply, conn} = QuicConnection.handle_info(source, conn)
    assert_receive {:mmo_reliable, ^id, 1, %Session.ServiceDirectory{endpoints: []}}
    cell = {1, 2, 1}
    assert {:ok, _} = World.apply_edits(w, [{cell, 11}])

    anchor = %{
      scene_id: 1,
      id: "counter",
      service_kind: :market,
      target_id: "qinglan_market",
      label: "柜台",
      core: {8, 16, 8}
    }

    assert {:ok, _} = World.service_anchor_install(w, "counter", anchor)

    for {material, expected} <- [{nil, ["anchor:counter"]}, {0, []}, {11, ["anchor:counter"]}] do
      if material != nil, do: assert({:ok, _} = World.apply_edits(w, [{cell, material}]))
      assert_receive {:service_anchors_changed, ^w} = changed
      assert {:noreply, _} = QuicConnection.handle_info(changed, conn)

      assert_receive {{:service_directory_query, %Session.ServiceDirectoryQuery{request_id: 0}} =
                        event, ctx, _}

      assert {:ok, _} = Dispatch.handle(event, ctx)

      assert_receive {:mmo_reliable, ^id, 1,
                      %Session.ServiceDirectory{request_id: 0, endpoints: entries}}

      assert Enum.map(entries, & &1.endpoint_id) == expected
    end
  end

  test "ItemQuery、ItemCraftAction（成功+冷锻台拒绝）、ProspectAction 与 CreativeLicenseAction 闭环", %{
    world: w,
    state: state,
    id: id
  } do
    # 1. 初始查询物品库存为空
    {:ok, _} =
      Dispatch.handle({:item_query, %Session.ItemQuery{identity: id, request_id: 1}}, state)

    assert_receive {:mmo_reliable, ^id, 1, %Session.ItemInventoryState{request_id: 1, items: []}}

    # 2. 无站台制作石镐 -> 回执 ok=1 并自动推最新物品库存
    {:ok, _} =
      Dispatch.handle(
        {:item_craft_action,
         %Session.ItemCraftAction{
           identity: id,
           request_id: 2,
           item_id: 1,
           slots_text: "head=11",
           has_station: 0,
           station_x: 0,
           station_y: 0,
           station_z: 0
         }},
        state
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ItemActionResult{
                      request_id: 2,
                      ok: 1,
                      reason: "ok",
                      item_id: 1,
                      name: "Stone镐",
                      count: 1
                    }}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ItemInventoryState{
                      request_id: 2,
                      items: [
                        %Session.ItemStackEntry{item_id: 1, slots_text: "head=11", count: 1}
                      ]
                    }}

    # 3. 放置冷铜块锻台 (4, 2, 2)，锻造铜刃长剑被显式拒绝且带温度诊断文案
    {:ok, _} = World.apply_edit(w, :operator, {4, 2, 2}, 24)

    {:ok, _} =
      Dispatch.handle(
        {:item_craft_action,
         %Session.ItemCraftAction{
           identity: id,
           request_id: 3,
           item_id: 4,
           slots_text: "blade=24",
           has_station: 1,
           station_x: 4,
           station_y: 2,
           station_z: 2
         }},
        state
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ItemActionResult{request_id: 3, ok: 0, reason: cold_reason}}

    assert cold_reason =~ "station_too_cold:"

    # 4. 权威脚点覆盖客户端远端坐标，当前连接收到命中和冷却回执。
    {:ok, _} = World.apply_edit(w, :operator, {8, 2, 2}, 16)

    action = %Session.ProspectAction{
      identity: id,
      request_id: 4,
      origin_x: 300,
      origin_y: 300,
      origin_z: 300
    }

    {:ok, packet} = Session.Codec.encode(action)
    {:ok, decoded} = Session.Codec.decode(packet)
    {:ok, _} = Dispatch.handle({:prospect_action, decoded}, state)

    assert_receive {:mmo_reliable, ^id, 1, %Session.ProspectResult{request_id: 4, ok: 1} = result}

    seq = World.seq(w)

    assert %{
             world_seq: ^seq,
             duration_ms: 10_000,
             radius_m: 14,
             cells: [%{x: 8, y: 2, z: 2, material_id: 16}]
           } = result

    {:ok, bytes} = Session.Codec.encode(result)
    assert {:ok, ^result} = Session.Codec.decode(bytes)
    {:ok, _} = Dispatch.handle({:prospect_action, %{action | request_id: 5}}, state)

    assert_receive {:mmo_reliable, ^id, 1,
                    %{
                      request_id: 5,
                      ok: 0,
                      reason: "prospect_cooldown",
                      world_seq: 0,
                      duration_ms: 0,
                      radius_m: 0,
                      cells: []
                    }}
  end

  test "真实摘要经 49/50 设价、查询、拒绝旧报价、幂等购买和刷新钱包", %{world: w, state: state, id: id} do
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    {:ok, actor} = state.actor_context_reader.(state)
    {:ok, raw} = World.publish_prefab(w, actor, bytes, "商业石屋")
    hex = Base.encode16(raw, case: :lower)
    buyer = %{state | cid: 1002}
    {:ok, _} = DataService.Economy.grant("gate-gameplay-buyer", {:character, buyer.cid}, 10_000)
    assert %{ok: 1, target_id: ^hex, price: 500} = license(state, 1, hex, 500, 5)
    assert %{ok: 1, licensed: 0, price: 500} = license(buyer, 3, hex, 0, 6)
    assert %{ok: 1} = license(state, 1, hex, 600, 7)
    assert %{ok: 0, reason: "price_changed"} = license(buyer, 2, hex, 500, 8)
    assert DataService.Economy.balance({:character, buyer.cid}) == 10_000
    assert %{ok: 1, price: 600, licensed: 1} = license(buyer, 2, hex, 600, 9)
    assert_receive {:mmo_reliable, ^id, 1, %Session.WalletState{balance: 9_400}}
    assert %{ok: 1, licensed: 1} = license(buyer, 3, hex, 0, 10)
    assert %{ok: 1} = license(state, 1, hex, 800, 11)
    assert %{ok: 1, price: 600} = license(buyer, 2, hex, 600, 9)
    assert DataService.Economy.balance({:character, buyer.cid}) == 9_400
  end

  test "非法摘要、未知蓝图和无上架法术明确拒绝", %{state: state} do
    for action <- 1..3,
        target <- ["ab", String.duplicate("AB", 32), String.duplicate("zz", 32)] do
      assert %{ok: 0, reason: "invalid_prefab_id"} = license(state, action, target, 100, 12)
    end

    assert %{ok: 0, reason: "unknown_prefab"} =
             license(state, 3, String.duplicate("00", 32), 0, 13)

    assert %{ok: 0, reason: "not_found"} = license(state, 6, "17", 0, 14, 999)
  end

  defmodule TradeScene do
    # 只替代成员表和进程外壳，协商、冻结和结算回填均通过正式 Trade。
    alias SceneServer.Trade

    def trade_action(ref, identity, request) do
      Agent.get_and_update(ref, fn {state, roster, gate} ->
        {next, outcome, updates} =
          Trade.handle(state, identity, request, roster, System.monotonic_time(:millisecond))

        if request.action == 3 do
          {^identity, update} = List.keyfind(updates, identity, 0)
          send(gate, {:offer, identity, update})
        end

        result =
          case outcome do
            {:settle, plan} ->
              {:settle, %{plan | peers: Enum.map(plan.peers, &Map.put(&1, :gate, gate))}}

            other ->
              other
          end

        {result, {next, roster, gate}}
      end)
    end

    def finish_trade_settlement(ref, tid, rev, result) do
      Agent.update(ref, fn {state, roster, gate} ->
        {next, _} = Trade.finish_settlement(state, tid, rev, result)
        {next, roster, gate}
      end)
    end
  end

  @tag :trade
  test "真实 Trade、Economy、PG 与 World 完成铜剑换维尔及赠回，双方收到权威库存和装备", %{state: a} do
    id = %{a.identity | session_epoch: 2}
    b = %{a | identity: id, cid: 71002, sink: Sink.quic(self(), id)}

    roster =
      Map.new([a, b], fn peer ->
        {peer.identity,
         %{
           id: peer.cid,
           name: "玩家",
           kind: 0,
           available: true,
           position: {peer.cid - 71001.0, 0.0, 0.0}
         }}
      end)

    owner = self()

    scene =
      start_supervised!(
        {Agent, fn -> {SceneServer.Trade.new(scene_id: 71001), roster, owner} end}
      )

    [a, b] = Enum.map([a, b], &Map.merge(&1, %{scene: TradeScene, scene_ref: scene}))
    {:ok, _} = DataService.Economy.grant("p0:sword:buyer", {:character, b.cid}, 300)
    assert DataService.Economy.wallet_state(a.cid).balance == 0
    {:ok, actor} = a.actor_context_reader.(a)

    assert {:ok, _} =
             World.craft_item(a.world_ref, actor, %{item_id: 4, slots: [{"blade", 24}]})

    for {seller, buyer, price} <- [{a, b, 200}, {b, a, 0}] do
      assert {:ok, _} =
               World.equip_item(seller.world_ref, seller.cid, :main_hand, 4, [{"blade", 24}])

      %{trade_id: tid} = trade(seller, 1, %{target_id: buyer.cid})
      trade(buyer, 2, %{trade_id: tid})
      sword = %Session.TradeAsset{kind: 2, id: 4, slots_text: "blade=24", amount: 1}
      trade(seller, 3, %{trade_id: tid, assets: [sword]})
      trade(buyer, 3, %{trade_id: tid, currency: price})
      seller_id = seller.identity
      buyer_id = buyer.identity

      assert_receive {:offer, ^seller_id,
                      %Session.TradeUpdate{trade_id: ^tid, self_assets: [^sword]}}

      assert_receive {:offer, ^buyer_id,
                      %Session.TradeUpdate{
                        trade_id: ^tid,
                        peer_assets: [^sword],
                        revision: revision
                      }}

      attrs = %{trade_id: tid, revision: revision}
      trade(seller, 4, attrs)
      trade(buyer, 4, attrs)
      trade(seller, 5, attrs)
      assert %{status: 2, world_seq: seq} = trade(buyer, 5, attrs)
      assert seq > 0
      refute_received {:mmo_voxel_bytes, _, <<0x81, _::binary>>}

      for {peer, expected} <- [{seller, []}, {buyer, [{4, "blade=24", 1}]}] do
        identity = peer.identity

        assert_receive {:mmo_reliable, ^identity, 1,
                        %Session.ItemInventoryState{request_id: 75, items: rows}}

        assert Enum.map(rows, &{&1.item_id, &1.slots_text, &1.count}) == expected
        assert World.equipment_state(peer.world_ref, peer.cid).slots == []
      end

      assert DataService.Economy.wallet_state(a.cid).balance == 200
      assert DataService.Economy.wallet_state(b.cid).balance == 100
    end

    assert {:ok, %{count: 2}} =
             World.craft_item(a.world_ref, actor, %{item_id: 4, slots: [{"blade", 24}]})

    assert World.equipment_state(a.world_ref, a.cid).slots == []
    assert {:ok, _} = World.equip_item(a.world_ref, a.cid, :main_hand, 4, [{"blade", 24}])
  end

  test "〈探〉法术结算回复仅对施法者单播 48 帧 ProspectResult，报价与非感知法术不触发", %{state: state, id: id} do
    alias GateServer.Session.QuicConnection

    ref = make_ref()

    conn = %QuicConnection{
      identity: id,
      cid: state.cid,
      voxim_overlay: true,
      edit_ref: ref,
      closing: false,
      reliable: %{1 => :queue.new(), 2 => :queue.new()}
    }

    caster_view = %{
      seq: 77,
      energy_j: 420.0,
      capacity_j: 1_000_000.0,
      resolution_eff: 16.0,
      quote_j: 69.5,
      quote_s: 0.25,
      spent_j: 69.5,
      quote_windup_s: 0.25,
      x0: 0.0,
      x_star: 0.0,
      e_min_j: 0.0,
      p_maint_w: 0.0,
      life_s: 0.0,
      detect_w: 0.0,
      fail_step: 0.0,
      rejects: [],
      entries_charge: 0.0,
      entries_spoof: 0.0,
      first_tick_min_j: 0.0
    }

    sense_reply = %{
      seq: 77,
      outcome: nil,
      fail_step: 0,
      caster: caster_view,
      prospect: %{
        world_seq: 77,
        duration_ms: 12_000,
        radius_m: 24,
        cells: [%{x: 4, y: -3, z: 3, material_id: 18}]
      }
    }

    # 1. 施放动作（action: 1）携带 prospect -> 流 1 队列收到解码为 ProspectResult 的 48 帧
    {:noreply, after_cast} =
      QuicConnection.handle_info(
        {:mmo_spell_reply, ref,
         %{action: 1, request_id: 501, client_intent_seq: 1, logical_scene_id: 1}, sense_reply},
        conn
      )

    assert [{bytes, 0, _}] = :queue.to_list(after_cast.reliable[1])

    assert {:ok,
            %Session.ProspectResult{
              identity: ^id,
              request_id: 501,
              ok: 1,
              reason: "ok",
              world_seq: 77,
              duration_ms: 12_000,
              radius_m: 24,
              cells: [%Session.ProspectCell{x: 4, y: -3, z: 3, material_id: 18}]
            }} = Session.Codec.decode(bytes)

    # 2. 报价动作（action: 0）不发 48 帧
    {:noreply, after_quote} =
      QuicConnection.handle_info(
        {:mmo_spell_reply, ref,
         %{action: 0, request_id: 502, client_intent_seq: 2, logical_scene_id: 1}, sense_reply},
        conn
      )

    assert :queue.is_empty(after_quote.reliable[1])

    # 3. 普通法术（无 prospect）不发 48 帧
    {:noreply, after_plain} =
      QuicConnection.handle_info(
        {:mmo_spell_reply, ref,
         %{action: 1, request_id: 503, client_intent_seq: 3, logical_scene_id: 1},
         Map.delete(sense_reply, :prospect)},
        conn
      )

    assert :queue.is_empty(after_plain.reliable[1])
  end

  defp trade(peer, action, attrs) do
    id = peer.identity

    request =
      struct!(
        Session.TradeAction,
        Map.merge(
          %{
            identity: id,
            request_id: 70 + action,
            trade_id: 0,
            action: action,
            target_id: 0,
            revision: 0,
            currency: 0,
            assets: []
          },
          attrs
        )
      )

    assert {:ok, bytes} = Session.Codec.encode(request)
    assert {:ok, decoded} = Session.Codec.decode(bytes)
    assert {:ok, _} = Dispatch.handle({:trade_action, decoded}, peer)
    assert_receive {:mmo_reliable, ^id, 1, %Session.TradeResult{} = reply}
    assert reply.status in [0, 2], inspect(reply)
    reply
  end
end
