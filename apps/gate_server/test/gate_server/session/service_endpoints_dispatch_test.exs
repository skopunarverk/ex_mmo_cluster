defmodule GateServer.Session.ServiceEndpointsDispatchTest do
  @moduledoc "Hello 69 GateServer.Session.Dispatch 统一服务入口目录与冒险者公会委托板派发测试。"
  use ExUnit.Case, async: true

  alias GateServer.Session.Dispatch
  alias MmoContracts.Session

  defmodule FakeServiceDir do
    def list_for_scene(1, opts) do
      case opts[:scene_ref] do
        :unavailable -> {:error, :service_unavailable}
        :empty -> {:ok, []}
        _ -> entries()
      end
    end

    defp entries do
      {:ok,
       [
         %Session.ServiceEndpointEntry{
           endpoint_id: "anchor:qinglan_counter",
           carrier_kind: 1,
           service_kind: 1,
           target_id: "qinglan_market",
           label: "青岚行情台",
           reach_m: 6.0,
           carrier_entity_id: 0,
           core_x: 80,
           core_y: 4136,
           core_z: 160
         },
         %Session.ServiceEndpointEntry{
           endpoint_id: "npc:42:adventurer_guild:冒险者公会",
           carrier_kind: 2,
           service_kind: 2,
           target_id: "冒险者公会",
           label: "冒险者委托板",
           reach_m: 6.0,
           carrier_entity_id: 42,
           core_x: 0,
           core_y: 0,
           core_z: 0
         }
       ]}
    end
  end

  defmodule FakeOrders do
    def query_board(_, "越界", _), do: {:ok, %{reputation: 2_147_483_648}}

    def query_board(_cid, _target_id, _opts) do
      {:ok,
       %{
         order_id: 5,
         order_name: "冒险者公会",
         character_name: "旅人甲",
         political_chain: "青岚国 · 青岚商会",
         registered: true,
         rank: 1,
         reputation: 120,
         suspended: false,
         in_enclave: true,
         enclave_name: "青岚主城 · 冒险者公会分会",
         commissions: [
           %{
             commission_key: "adv_starter_patrol",
             title: "青岚近郊巡查",
             region_name: "青岚主城近郊",
             issuer_name: "冒险者委托官·林疏",
             description: "巡查近郊",
             min_rank: 1,
             gross_bounty: 120,
             service_fee_bps: 500,
             reputation_reward: 120,
             party_shared_rep: true,
             accepted: true,
             ready_to_turn_in: true,
             objectives_text: "巡查\n回报"
           }
         ]
       }}
    end

    def execute_action(_cid, _target_id, 4, "adv_starter_patrol", _opts) do
      {:ok, %{rank: 1, reputation: 240, payout: 114, balance: 114}}
    end

    def execute_action(_, "越界", _, _, _), do: {:ok, %{reputation: -2_147_483_649}}

    def execute_action(_cid, _target_id, 4, "replay", _opts) do
      {:ok, %{rank: 1, reputation: 240, payout: 114, balance: 114, replayed: true}}
    end

    def execute_action(_cid, _target_id, 2, _key, _opts) do
      {:error, :insufficient_reputation}
    end
  end

  defmodule FakeWallet do
    def wallet_state(_cid), do: %{balance: 114, revision: 1}
  end

  defp base_state do
    id = %Session.Identity{session_epoch: 10, scene_id: 1, scene_epoch: 1}

    %{
      status: :in_scene,
      cid: 1001,
      identity: id,
      sink: %GateServer.Session.Sink{
        transport: :fake,
        ref: {self(), make_ref()},
        event_prefix: "test"
      },
      service_directory_mod: FakeServiceDir,
      orders_mod: FakeOrders,
      economy: FakeWallet,
      scene: nil,
      scene_ref: nil,
      world_ref: nil
    }
  end

  test "Hello 69 控制流只把 56、58、60 三种服务请求交给编辑队列" do
    alias GateServer.Session.QuicConnection
    %{identity: id, cid: cid} = base_state()

    conn = %QuicConnection{
      identity: id,
      cid: cid,
      route: %{world_ref: :world, scene_ref: :scene},
      edit_worker: self(),
      streams: %{control: %{purpose: 1, buffer: <<>>}},
      reliable: %{1 => :queue.new()},
      busy: MapSet.new()
    }

    receive_frame = fn message ->
      {:ok, bytes} = Session.Codec.encode(message)
      frame = <<byte_size(bytes)::32, bytes::binary>>
      QuicConnection.handle_info({:quic, frame, :control, %{}}, conn)
    end

    for {kind, request} <- [
          service_directory_query: %Session.ServiceDirectoryQuery{identity: id, request_id: 1},
          order_board_query: %Session.OrderBoardQuery{
            identity: id,
            request_id: 2,
            target_id: "冒险者公会"
          },
          order_board_action: %Session.OrderBoardAction{
            identity: id,
            request_id: 3,
            target_id: "冒险者公会",
            action: 1,
            commission_key: ""
          }
        ] do
      assert {:noreply, %{edit_pending: 1, closing: false}} = receive_frame.(request)
      assert_receive {{^kind, ^request}, %{identity: ^id, cid: ^cid}, _}
    end

    reply = %Session.ServiceDirectory{identity: id, request_id: 1, endpoints: []}
    assert {:noreply, %{end_reason: :protocol_violation, edit_pending: 0}} = receive_frame.(reply)
  end

  test "目录失败只启动一个退避定时器，依赖恢复时允许真正的空集并撤销重试" do
    alias GateServer.Session.QuicConnection
    state = %{base_state() | scene_ref: :unavailable}
    id = state.identity
    req = %Session.ServiceDirectoryQuery{identity: id, request_id: 8}
    assert {:ok, _} = Dispatch.handle({:service_directory_query, req}, state)
    refute_received {:mmo_reliable, _, 1, %Session.ServiceDirectory{}}
    assert_receive {:service_directory_failed, ^id, 8} = signal

    conn = %QuicConnection{
      identity: id,
      voxim_overlay: true,
      route: %{world_ref: :world, scene_ref: :scene},
      edit_worker: self(),
      reliable: %{1 => :queue.new()}
    }

    assert {:noreply, retrying} = QuicConnection.handle_info(signal, conn)
    assert {:noreply, ^retrying} = QuicConnection.handle_info(signal, retrying)
    assert_receive {:timeout, _, {:service_directory_retry, ^id, 8}} = timer, 1000
    {:noreply, pending} = QuicConnection.handle_info(timer, retrying)
    assert_receive {{:service_directory_query, ^req}, _, _}
    {:ok, _} = Dispatch.handle({:service_directory_query, req}, %{state | scene_ref: :empty})
    assert_receive {:mmo_reliable, ^id, 1, %Session.ServiceDirectory{endpoints: []}} = ok
    {:noreply, recovered} = QuicConnection.handle_info(ok, pending)
    {:noreply, _} = QuicConnection.handle_info(timer, recovered)
    refute_received {{:service_directory_query, _}, _, _}
  end

  test "委托档案与动作的替身返回越界声望时拒绝编码" do
    state = base_state()
    id = state.identity
    query = %Session.OrderBoardQuery{identity: id, request_id: 3, target_id: "越界"}

    action = %Session.OrderBoardAction{
      identity: id,
      request_id: 4,
      target_id: "越界",
      action: 1,
      commission_key: ""
    }

    for event <- [{:order_board_query, query}, {:order_board_action, action}] do
      assert {:ok, _} = Dispatch.handle(event, state)

      assert_receive {:mmo_reliable, _, 1,
                      %Session.OrderBoardResult{
                        ok: 0,
                        reason: "reputation_out_of_range",
                        reputation: 0
                      }}
    end
  end

  test "在线位置读取退出时拒绝委托请求" do
    state = %{base_state() | scene: SceneServer.Movement.Scene, scene_ref: :missing_service_scene}
    req = %Session.OrderBoardQuery{identity: state.identity, request_id: 9, target_id: "冒险者公会"}
    assert {:ok, _} = Dispatch.handle({:order_board_query, req}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.OrderBoardResult{
                      request_id: 9,
                      ok: 0,
                      reason: "position_unavailable"
                    }}
  end

  test "ServiceDirectoryQuery 返回物理锚点与 NPC 双载体列表" do
    state = %{base_state() | scene_ref: :no_position}
    req = %Session.ServiceDirectoryQuery{identity: state.identity, request_id: 7}
    assert {:ok, _} = Dispatch.handle({:service_directory_query, req}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.ServiceDirectory{request_id: 7, endpoints: endpoints}}

    assert length(endpoints) == 2
    assert Enum.any?(endpoints, &(&1.carrier_kind == 1 and &1.service_kind == 1))
    assert Enum.any?(endpoints, &(&1.carrier_kind == 2 and &1.service_kind == 2))
  end

  test "OrderBoardQuery 与 OrderBoardAction（交付成功推回执/钱包/新视图；晋升不足显式拒绝）" do
    state = base_state()

    q = %Session.OrderBoardQuery{identity: state.identity, request_id: 11, target_id: "冒险者公会"}
    assert {:ok, _} = Dispatch.handle({:order_board_query, q}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.OrderBoardView{
                      request_id: 11,
                      order_name: "冒险者公会",
                      registered: 1,
                      commissions: [%{commission_key: "adv_starter_patrol"}]
                    }}

    turn_in = %Session.OrderBoardAction{
      identity: state.identity,
      request_id: 12,
      target_id: "冒险者公会",
      action: 4,
      commission_key: "adv_starter_patrol"
    }

    assert {:ok, _} = Dispatch.handle({:order_board_action, turn_in}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.OrderBoardResult{request_id: 12, ok: 1, reason: "ok", payout: 114}}

    assert_receive {:mmo_reliable, _, 1, %Session.WalletState{balance: 114}}

    assert_receive {:mmo_reliable, _, 1, %Session.OrderBoardView{request_id: 12}}

    assert {:ok, _} =
             Dispatch.handle({:order_board_action, %{turn_in | commission_key: "replay"}}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.OrderBoardResult{ok: 1, reason: "ok", payout: 0}}

    refute_received {:mmo_reliable, _, 1, %Session.WalletState{}}

    promote_fail = %Session.OrderBoardAction{
      identity: state.identity,
      request_id: 13,
      target_id: "冒险者公会",
      action: 2,
      commission_key: ""
    }

    assert {:ok, _} = Dispatch.handle({:order_board_action, promote_fail}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.OrderBoardResult{
                      request_id: 13,
                      ok: 0,
                      reason: "insufficient_reputation"
                    }}
  end

  test "连接回调按 NPC 可见世代刷新目录，玩家进出不触发；不启动网络" do
    alias GateServer.Session.QuicConnection
    id = base_state().identity

    state = %QuicConnection{
      identity: id,
      voxim_overlay: true,
      route: %{world_ref: :world, scene_ref: :scene},
      edit_worker: self(),
      reliable: %{1 => :queue.new()}
    }

    enter = %Session.EntityEnter{
      identity: id,
      entity_id: 7,
      entity_epoch: 10,
      interest_generation: 1,
      server_tick: 20,
      state: %Session.State{
        position: {4.0, 0.0, 0.0},
        velocity: {0.0, 0.0, 0.0},
        grounded: 1,
        yaw: 0
      },
      kind: 1,
      name: "执事",
      guild_name: "",
      nation_name: "",
      relation: 4,
      relation_source: "",
      life_generation: 9,
      body_status: 0
    }

    leave = %Session.EntityLeave{
      identity: id,
      entity_id: 7,
      entity_epoch: 10,
      interest_generation: 1,
      server_tick: 21
    }

    deliver = fn s, msg ->
      {:noreply, s} = QuicConnection.handle_info({:mmo_reliable, id, 1, msg}, s)
      s
    end

    {:noreply, state} = QuicConnection.handle_info({:service_anchor_source, self()}, state)
    {:noreply, state} = QuicConnection.handle_info({:service_anchors_changed, self()}, state)

    assert_receive {{:service_directory_query,
                     %Session.ServiceDirectoryQuery{identity: ^id, request_id: 0}}, _, _}

    state = deliver.(state, %{enter | kind: 0}) |> deliver.(leave)
    refute_received {{:service_directory_query, _}, _, _}
    state = deliver.(state, enter)

    assert_receive {{:service_directory_query,
                     %Session.ServiceDirectoryQuery{identity: ^id, request_id: 0}}, _, _}

    state = deliver.(state, leave)

    assert_receive {{:service_directory_query,
                     %Session.ServiceDirectoryQuery{identity: ^id, request_id: 0}}, _, _}

    deliver.(state, leave)
    refute_received {{:service_directory_query, _}, _, _}
  end
end
