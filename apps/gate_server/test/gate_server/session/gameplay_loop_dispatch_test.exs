defmodule GateServer.Session.GameplayLoopDispatchTest do
  @moduledoc """
  只测试（GateServer 权威派发集成，真实 `VoxelRegion.World`）：
  验证 Hello 67 控制流四条派发路径（`item_query`、`item_craft_action`、`prospect_action`、
  `creative_license_action`）经 `GateServer.Session.Dispatch` 正确调用 World 权威接口，
  并按协议顺序推送回执、最新物品库存与钱包更新。
  """
  use ExUnit.Case, async: false

  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.Session
  alias VoxelRegion.{OverlayLog, World}

  @micro 4_096
  @playable_catalog Path.expand(
                      "../../../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
                      __DIR__
                    )
  @thermal_env Path.expand(
                 "../../../../voxel_region/test/fixtures/combustion/environment-radiation.json",
                 __DIR__
               )

  defmodule FakeSource do
    alias MmoContracts.Voxel.{Codec, Payload}
    def open(opts), do: {:ok, %{root: Keyword.fetch!(opts, :root)}}
    def content_version(_), do: 123
    def world_dir(s), do: s.root
    def generated(_), do: 0
    def ensure(_, _, _), do: :ok

    def read(_, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, 123)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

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

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "gate_gameplay_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    catalog = Path.join(root, "catalog.json")
    data = @playable_catalog |> File.read!() |> Jason.decode!()

    # 交易只隔离热锻台前置，仍由正式制作扣料入库；热锻由 World 集成用例验证。
    items =
      for row <- MmoContracts.Items.default_raw_items() do
        if context[:trade] && row["item_id"] == 4, do: Map.put(row, "station", nil), else: row
      end

    File.write!(catalog, Jason.encode!(Map.put(data, "items", items)))

    env = Path.join(root, "environment.json")
    File.cp!(@thermal_env, env)
    on_exit(fn -> File.rm_rf!(root) end)

    w =
      start_supervised!(
        {World,
         [
           source: FakeSource,
           root: root,
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           property_catalog_path: catalog,
           thermal_environment_path: env,
           prefab_catalog_path: Path.join(root, "prefabs"),
           production_materials: [11, 15, 16, 19, 24]
         ]}
      )

    cid = if context[:trade], do: 71001, else: 1001
    {:ok, _} =
      World.material_supply(w, cid, "seed-gate", %{
        11 => 100 * @micro,
        19 => 100 * @micro,
        24 => 100 * @micro
      })

    id = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    actor_ctx = fn st ->
      {:ok,
       %{
         cid: st.cid,
         player: self(),
         gate: self(),
         eye: {3.5, 2.5, 2.5},
         feet: {3.5, 1.0, 2.5},
         tick_us: 16_667,
         identity: st.identity,
         received_us: 100_000,
         clock_node: node(),
         refresh: fn _, _ ->
           {:ok, %{cid: st.cid, eye: {3.5, 2.5, 2.5}, feet: {3.5, 1.0, 2.5}}}
         end
       }}
    end

    state = %{
      status: :in_scene,
      cid: cid,
      identity: id,
      sink: Sink.quic(self(), id),
      world_ref: w,
      actor_context_reader: actor_ctx
    }

    %{world: w, state: state, id: id}
  end

  test "抄本报价与成交刷新钱包和法术书", %{state: state, id: id} do
    buyer = %{state | cid: 712}
    {:ok, _} = DataService.Economy.grant("spell:gate", {:character, 712}, 500)
    {:ok, spell} = DataService.CharacterSpells.create(state.cid, "风", <<1>>, <<0::256>>)
    target = Integer.to_string(spell.spell_id)
    assert %{ok: 1, licensed: 0} = license(state, 5, target, 400, 81)
    assert %{ok: 1, price: 400, mode: 1} = license(buyer, 6, target, 0, 82, state.cid)

    assert %{ok: 1, licensed: 1, new_spell_id: copy} =
             license(buyer, 4, target, 400, 83, state.cid)

    assert_receive {:mmo_reliable, ^id, 1, %Session.WalletState{balance: 100}}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.SpellBookState{request_id: 83, spells: [%{spell_id: ^copy}]}}

    # 断线重连后新 session_epoch 从相同 request_id 购买另一份法术，不得与旧会话收据撞键。
    {:ok, spell2} = DataService.CharacterSpells.create(state.cid, "火", <<2>>, <<0::256>>)
    target2 = Integer.to_string(spell2.spell_id)
    assert %{ok: 1} = license(state, 5, target2, 50, 84)
    id2 = %{id | session_epoch: id.session_epoch + 1}
    buyer2 = %{buyer | identity: id2, sink: Sink.quic(self(), id2)}

    assert %{ok: 1, licensed: 1, new_spell_id: copy2} =
             license(buyer2, 4, target2, 50, 83, state.cid)

    assert copy2 != copy
    assert_receive {:mmo_reliable, ^id2, 1, %Session.WalletState{balance: 50}}
    assert_receive {:mmo_reliable, ^id2, 1, %Session.SpellBookState{request_id: 83, spells: spells2}}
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
    assert_receive {:mmo_reliable, ^id, 1, %Session.ItemEquipState{request_id: 1, item_id: 0}}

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

    assert %{ok: 1, item_id: 1, name: "Stone镐"} = equip(state, 1, 1, "head=11")
    assert %{ok: 0, item_id: 1, reason: "invalid_item_slots"} = equip(state, 1, 4, "bad")
    assert %{ok: 1, item_id: 1} = equip(state, 3, 0, "")
    assert %{ok: 1, item_id: 0} = equip(state, 2, 0, "")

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

    # 4. 未持探矿锤执行探矿 -> 显式拒绝 prospecting_tool_required
    {:ok, _} =
      Dispatch.handle(
        {:prospect_action,
         %Session.ProspectAction{
           identity: id,
           request_id: 4,
           origin_x: 2,
           origin_y: 2,
           origin_z: 2
         }},
        state
      )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ProspectResult{
                      request_id: 4,
                      ok: 0,
                      reason: "prospecting_tool_required",
                      found: 0
                    }}
  end

  defp equip(state, action, item, text) do
    id = state.identity

    request = %Session.ItemEquipAction{
      identity: id,
      request_id: 99,
      action: action,
      item_id: item,
      slots_text: text
    }

    assert {:ok, _} = Dispatch.handle({:item_equip_action, request}, state)
    assert_receive {:mmo_reliable, ^id, 1, %Session.ItemEquipState{request_id: 99} = reply}
    assert {:ok, bytes} = Session.Codec.encode(reply)
    assert {:ok, ^reply} = Session.Codec.decode(bytes)
    reply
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
      assert %{ok: 1, holdable_id: "sword"} = equip(seller, 1, 4, "blade=24")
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
        assert_receive {:mmo_reliable, ^identity, 1,
                        %Session.ItemEquipState{request_id: 75, item_id: 0, ok: 1}}
      end

      assert DataService.Economy.wallet_state(a.cid).balance == 200
      assert DataService.Economy.wallet_state(b.cid).balance == 100
    end

    assert {:ok, %{count: 2}} =
             World.craft_item(a.world_ref, actor, %{item_id: 4, slots: [{"blade", 24}]})
    assert %{ok: 1, item_id: 0} = equip(a, 3, 0, "")
    assert %{ok: 1, item_id: 4} = equip(a, 1, 4, "blade=24")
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

    assert %{ok: 0, reason: "not_found"} = license(state,6,"17",0,14,999)
  end
end
