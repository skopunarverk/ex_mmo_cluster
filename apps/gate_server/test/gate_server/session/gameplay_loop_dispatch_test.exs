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

  defp license(state, action, target, price, request_id) do
    req = %Session.CreativeLicenseAction{
      identity: state.identity,
      request_id: request_id,
      action: action,
      target_id: target,
      target_cid: 0,
      mode: 1,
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

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "gate_gameplay_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    catalog = Path.join(root, "catalog.json")
    data = @playable_catalog |> File.read!() |> Jason.decode!()

    File.write!(
      catalog,
      Jason.encode!(Map.put(data, "items", MmoContracts.Items.default_raw_items()))
    )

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

    {:ok, _} =
      World.material_supply(w, 1001, "seed-gate", %{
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
      cid: 1001,
      identity: id,
      sink: Sink.quic(self(), id),
      world_ref: w,
      actor_context_reader: actor_ctx
    }

    %{world: w, state: state, id: id}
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

    assert %{ok: 0, reason: "spell_trade_requires_listing", new_spell_id: 0} =
             license(state, 4, "17", 1, 14)
  end
end
