Code.require_file("item_case.exs", __DIR__)
Code.require_file("../../../../scene_server/test/support/scene_fixture.exs", __DIR__)

defmodule GateServer.Session.ConsumableDispatchTest do
  use GateServer.Session.ItemCase, async: false
  alias GateServer.Session.{Dispatch, Sink, QuicConnection}
  alias VoxelRegion.World
  alias MmoContracts.Session
  import MmoTest.SceneFixture

  test "54 扣件与 44/55 回执，冷却拒绝和 Ready 恢复", %{state: state, world: world} do
    ctx = start_scene(%{})
    id = identity(1)
    {player, start} = join(ctx, id, 1001, "甲", "player")
    ready(ctx, id, player, start)
    st = Map.merge(state, %{identity: id, player: player, sink: Sink.quic(self(), id)})
    {:ok, actor} = st.actor_context_reader.(st)
    {:ok, _} = World.material_supply(world, 1001, "herbs", %{36 => 8192, 21 => 8192})
    {:ok, _} = World.craft_item(world, actor, %{item_id: 14, slots: [], count: 2})
    {:ok, conn} = QuicConnection.init(conn: :test_connection, listener: self(), hello: :unused)

    conn = %{
      conn
      | identity: id,
        cid: 1001,
        player: player,
        hello_seen: true,
        route: %{scene_ref: ctx.scene, world_ref: world},
        streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}
    }

    a = %Session.ItemUseAction{identity: id, request_id: 42, item_id: 14, slots_text: ""}
    {:ok, bytes} = Session.Codec.encode(a)

    {:noreply, next} =
      QuicConnection.handle_info(
        {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
        conn
      )

    worker = next.edit_worker
    Process.unlink(worker)
    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ItemInventoryState{request_id: 42, items: [%{count: 1}]}},
                   2000

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{
                      request_id: 42,
                      ok: 1,
                      effects: [%{effect_id: "herbal_heal"}]
                    }}

    assert {:ok, _} = Dispatch.handle({:item_use_action, %{a | request_id: 43}}, st)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 43, ok: 0, reason: "cooldown"}}

    {:ok, transfer_bytes} = Session.Codec.encode(%{a | request_id: 44})

    assert {:noreply, _} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(transfer_bytes)::32, transfer_bytes::binary>>, :control, %{}},
               %{next | pending_transfer: %{}}
             )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{
                      request_id: 44,
                      ok: 0,
                      reason: "transfer_in_progress",
                      effects: [_]
                    }}

    target = %{identity: id, player: player}

    assert {:noreply, _} =
             QuicConnection.handle_info(
               {:quic, <<byte_size(transfer_bytes)::32, transfer_bytes::binary>>, :control, %{}},
               %{next | identity: identity(0), pending_transfer: target}
             )

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{
                      request_id: 44,
                      ok: 0,
                      reason: "transfer_in_progress"
                    }}

    assert [%{count: 1}] = World.item_balances(world, 1001)
    assert {:ok, _} = Dispatch.handle({:equipment_ready, %{request_id: 0}}, st)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 0, ok: 1, total_heal_rate_mult: 2.0}}
  end

  defmodule DelayedInventory do
    def inspect_consumable({w, _}, id, slots), do: World.inspect_consumable(w, id, slots)

    def consume_item({w, owner}, cid, id, slots, spec) do
      send(owner, {:reserved, self()})

      receive do
        :debit -> World.consume_item(w, cid, id, slots, spec)
        :timeout -> exit({:timeout, :debit})
      after
        3000 -> exit(:test_timeout)
      end
    end

    def item_balances({w, owner}, cid) do
      send(owner, {:inventory_started, self()})

      receive do
        :inventory -> World.item_balances(w, cid)
      after
        3000 -> exit(:test_timeout)
      end
    end
  end

  @tag short_broth: true
  test "预留排斥第二次热汤，44 被阻塞时 55 到期后不会再被旧回复覆盖", %{state: state, world: w} do
    alias SceneServer.Movement.Player
    scene = start_scene(%{})
    id = identity(2)
    {player, start} = join(scene, id, 1001, "甲", "player")
    ready(scene, id, player, start)

    st =
      Map.merge(state, %{
        identity: id,
        player: player,
        sink: Sink.quic(self(), id),
        world_ref: {w, self()},
        world_mod: DelayedInventory
      })

    {:ok, actor} = st.actor_context_reader.(st)
    {:ok, _} = World.material_supply(w, 1001, "broth", %{36 => 8192, 21 => 8192})
    {:ok, _} = World.craft_item(w, actor, %{item_id: 15, slots: [], count: 2})
    request = %Session.ItemUseAction{identity: id, request_id: 50, item_id: 15, slots_text: ""}
    before = Player.body_snapshot(player).body.fat_reserve_j
    # 真实库存不足由 World 拒绝，不能占住后续请求的使用资格。
    assert {:ok, _} =
             Dispatch.handle({:item_use_action, %{request | item_id: 17, request_id: 49}}, %{
               st
               | world_mod: World,
                 world_ref: w
             })

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 49, reason: "insufficient_item"}}

    assert :ok = Player.can_use_consumable(player, id, "clarity_tonic")
    first = Task.async(fn -> Dispatch.handle({:item_use_action, request}, st) end)
    assert_receive {:reserved, pid}

    second =
      Task.async(fn -> Dispatch.handle({:item_use_action, %{request | request_id: 51}}, st) end)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{
                      request_id: 51,
                      ok: 0,
                      reason: "consumable_pending"
                    }}

    assert {:ok, _} = Task.await(second)
    send(pid, :debit)
    assert_receive {:inventory_started, ^pid}

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 50, ok: 1, effects: [_]}}

    assert Player.body_snapshot(player).body.fat_reserve_j == before + 1_200_000
    assert [%{count: 1}] = World.item_balances(w, 1001)
    send(player, :body_tick)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 0, effects: []}},
                   2000

    send(pid, :inventory)
    assert {:ok, _} = Task.await(first)
    refute_received {:mmo_reliable, ^id, 1, %Session.ActiveEffectsState{request_id: 50}}

    failed =
      Task.async(fn -> Dispatch.handle({:item_use_action, %{request | request_id: 52}}, st) end)

    assert_receive {:reserved, other}
    send(other, :timeout)
    assert {:ok, _} = Task.await(failed)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.ActiveEffectsState{request_id: 52, ok: 0, reason: "consume_timeout"}}

    assert :ok = Player.can_use_consumable(player, id, "warm_broth")
  end
end
