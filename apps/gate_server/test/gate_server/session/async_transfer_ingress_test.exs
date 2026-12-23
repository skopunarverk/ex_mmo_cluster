defmodule GateServer.Session.AsyncTransferIngressTest do
  @moduledoc """
  只测试：真实 Gate 回调/codec 的移交输入运输；QUIC、角色/Session/装备存储用可控回执替身。
  在实际 seal/prepare/装备/commit 等待点挂闸，证明 Gate 仍接纳整批输入并保留最初 ingress；不启动网络。
  此边界不重做 InputSlots 裁决，重复与冲突帧必须原样保留交给 Player。
  """
  use ExUnit.Case, async: false
  alias GateServer.Session.QuicConnection
  alias MmoContracts.{Movement, Session}

  defmodule Endpoint do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, opts}

    def handle_call({:seal, identity}, _from, %{fresh: identity} = s) do
      send(s.owner, {:next_seal, identity, self()})
      {:noreply, s}
    end

    def handle_call({:seal, _}, _from, s) do
      send(s.owner, {:held, :seal, self()})
      receive do: (:continue -> :ok)
      {:reply, {:ok, s.artifact}, s}
    end

    def handle_call({:prepare_transfer, _, _, _}, {gate, _}, s) do
      send(s.owner, {:held, :prepare, self(), gate})
      receive do: (:continue -> :ok)
      GenServer.cast(s.target, {:gate, gate})
      {:reply, {:ok, s.fresh, %{world_ref: s.world, scene_ref: s.owner}, s.target}, s}
    end

    def handle_call({:commit_transfer, _, _, _}, {gate, _}, s) do
      send(s.owner, {:held, :commit, self(), gate})

      receive do
        :continue -> {:reply, :ok, s}
        :fail -> {:reply, {:error, :activation_failed}, s}
      end
    end

    def handle_call({:set_equipment_mods, _, _}, _, s), do: {:reply, :ok, s}
    def handle_call({:publish_effects, _, _, _}, _, s), do: {:reply, :ok, s}
    def handle_call(:equipment_observer, _, s), do: {:reply, s.owner, s}

    def handle_call({:tool_context, identity}, _, s),
      do:
        {:reply,
         {:ok, %{cid: 101, identity: identity, player: self(), position: {0.0, 1.0, 0.0}}}, s}

    def handle_call(
          {:page_request, ref, {:send_caster_state, 101, 0, {gate, fresh}}},
          _,
          %{gate: gate, fresh: fresh} = s
        )
        when is_reference(ref) do
      send(s.owner, {:caster_refresh, gate, fresh})
      {:reply, {:ok, %{}}, Map.put(s, :caster_refreshed, true)}
    end

    def handle_call(
          {:page_request, _, {:mechanism_intent, actor, request}},
          _,
          %{caster_refreshed: true} = s
        ) do
      send(s.owner, {:mechanism_called, actor.player, actor.identity, request.request_id})
      {:reply, {:ok, 7}, s}
    end

    def handle_cast({:gate, gate}, s), do: {:noreply, Map.put(s, :gate, gate)}

    def handle_cast({:time_probe, identity, probe}, s) do
      send(s.owner, {:target_probe, identity, probe.request_id})

      send(
        s.gate,
        {:mmo_reliable, identity, 1,
         %Session.TimeReply{
           request_id: probe.request_id,
           client_send_us: probe.client_send_us,
           server_receive_us: 1,
           server_send_us: 2,
           server_tick: 100
         }}
      )

      {:noreply, s}
    end

    def handle_cast({:input, identity, batch, ingress}, s) do
      send(s.owner, {:target_input, identity, batch, ingress})
      {:noreply, s}
    end

    def handle_cast(message, s) do
      send(s.owner, {:session_cast, message})
      {:noreply, s}
    end
  end

  defmodule Equipment do
    def equipment_state(world, _cid, gate) do
      owner = GenServer.call(world, :equipment_observer)
      send(owner, {:held, :equipment, self(), gate})

      receive do
        :continue -> :ok
        :raise -> raise "equipment source unavailable"
        :exit -> exit(:equipment_source_exit)
      end

      MmoContracts.Equipment.empty_sheet()
    end

    def equipment_state(world, _cid) do
      send(GenServer.call(world, :equipment_observer), :equipment_refreshed)
      MmoContracts.Equipment.empty_sheet()
    end

    defdelegate send_caster_state(world, cid, request, recipient), to: VoxelRegion.World
    def item_balances(_world, _cid), do: []
    def service_anchor_directory(_world, _subscriber), do: []
  end

  defmodule Scene do
    def leave(owner, identity), do: send(owner, {:scene_leave, identity})
    def npc_positions(_), do: []
  end

  defp id(scene, epoch),
    do: %Session.Identity{scene_id: scene, scene_epoch: 1, session_epoch: epoch}

  defp loop(state, owner) do
    receive do
      {:inspect, owner, ref} ->
        {:reply, stats, _} = QuicConnection.handle_call(:stats, {owner, ref}, state)
        send(owner, {ref, stats})
        loop(state, owner)

      message ->
        case QuicConnection.handle_info(message, state) do
          {:noreply, next} ->
            if next.transfer_committed > state.transfer_committed do
              # 直接观察本次回调的返回值，下一轮邮箱里的消息不能冒充同步接续。
              send(owner, {:gate_committed, next.identity})
              send(owner, {:after_commit, next.pending_transfer})
            end

            if next.closing and not state.closing,
              do:
                send(
                  owner,
                  {:gate_closing, next.end_reason, next.edit_completed, next.edit_pending}
                )

            loop(next, owner)

          {:stop, reason, next} ->
            QuicConnection.terminate(reason, next)
        end
    end
  end

  defp fixture(opts \\ []) do
    {edit_worker, opts} = Keyword.pop(opts, :existing_edit_worker)
    old = id(1, 1)
    fresh = id(2, 2)
    world = start_supervised!({Endpoint, %{owner: self(), fresh: fresh}}, id: :world)
    target = start_supervised!({Endpoint, %{owner: self(), fresh: fresh}}, id: :target)

    artifact = %{
      id: 101,
      transaction_seq: 7,
      simulation_revision: 1,
      simulation_tick: 100,
      slots: %{processed_input_seq: 10},
      state: %Session.State{
        position: {0.0, 1.0, 0.0},
        velocity: {0.0, 0.0, 0.0},
        yaw: 0,
        grounded: 1
      }
    }

    source = start_supervised!({Endpoint, %{owner: self(), artifact: artifact}}, id: :source)

    claims =
      start_supervised!({Endpoint, %{owner: self(), fresh: fresh, target: target, world: world}},
        id: :claims
      )

    {:ok, state} =
      QuicConnection.init(
        [
          conn: :connection,
          listener: claims,
          hello: :unused,
          scene_module: Scene,
          world_mod: Equipment
        ] ++ opts
      )

    state = %{
      state
      | identity: old,
        cid: 101,
        player: source,
        route: %{scene_ref: self(), world_ref: world},
        edit_worker: edit_worker,
        hello_seen: true,
        voxim_overlay: true,
        purposes: %{1 => :control, 2 => :voxel},
        busy: MapSet.new([1, 2]),
        streams: %{
          control: %{purpose: 1, buffer: <<>>, started: true},
          voxel: %{purpose: 2, buffer: <<>>, started: true}
        }
    }

    owner = self()
    gate = spawn(fn -> loop(state, owner) end)
    GenServer.cast(source, {:gate, gate})
    GenServer.cast(world, {:gate, gate})

    on_exit(fn ->
      send(source, :continue)
      send(claims, :continue)
      Process.exit(gate, :kill)
    end)

    %{
      gate: gate,
      source: source,
      claims: claims,
      target: target,
      old: old,
      fresh: fresh,
      world: world
    }
  end

  defp inspect_gate(gate) do
    ref = make_ref()
    send(gate, {:inspect, self(), ref})
    assert_receive {^ref, stats}, 500
    stats
  end

  defp input(gate, identity, axis) do
    batch = %Movement.InputBatch{
      identity: identity,
      frames: [
        %Movement.InputFrame{input_seq: 11, axis_x: axis, axis_z: 0, yaw: 0, action_flags: 0}
      ]
    }

    {:ok, bytes} = Movement.Codec.encode(batch)
    send(gate, {:quic, IO.iodata_to_binary(bytes), :connection, %{}})
    batch
  end

  defp ready(gate, fresh) do
    {:ok, bytes} =
      Session.Codec.encode(%Session.Ready{
        identity: fresh,
        baseline_transaction_seq: 7,
        collision_revision: 1
      })

    bytes = IO.iodata_to_binary(bytes)
    send(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}})
  end

  test "seal/prepare/装备/commit等待均不中断输入；原时间和重复冲突批保持FIFO" do
    f = fixture()
    send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
    assert_receive {:held, :seal, source}
    one = input(f.gate, f.old, 100)
    assert inspect_gate(f.gate).pending_transfer != nil
    seal_released = System.monotonic_time(:microsecond)
    send(source, :continue)
    assert_receive {:held, :prepare, claims, gate}
    assert gate == f.gate
    duplicate = input(gate, f.old, 100)
    conflict = input(gate, f.old, 200)
    inspect_gate(gate)
    send(claims, :continue)
    fresh = f.fresh
    assert_receive {:target_input, ^fresh, first, {_, first_at, _}}, 2_000
    assert first.frames == one.frames
    assert first_at < seal_released
    assert_receive {:target_input, ^fresh, repeated, _}
    assert repeated.frames == duplicate.frames
    assert_receive {:target_input, ^fresh, conflicted, _}
    assert conflicted.frames == conflict.frames
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}
    before_equipment = inspect_gate(gate).reliable_bytes
    input(gate, fresh, 300)
    assert_receive {:target_input, ^fresh, _, _}
    inspect_gate(gate)
    send(equipment, :continue)
    assert_receive {:held, :commit, ^claims, ^gate}
    assert inspect_gate(gate).reliable_bytes > before_equipment
    input(gate, fresh, 400)
    assert_receive {:target_input, ^fresh, _, _}
    inspect_gate(gate)
    send(claims, :continue)
    assert_receive {:gate_committed, ^fresh}
    assert inspect_gate(gate).pending_transfer == nil
  end

  for order <- [:input_first, :reliable_first] do
    test "移交输入和可靠出站共享连接字节预算：#{order}" do
      f = fixture(max_reliable_queue_bytes: 80)
      send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
      assert_receive {:held, :seal, _}

      if unquote(order) == :input_first do
        input(f.gate, f.old, 100)
        assert inspect_gate(f.gate).pending_transfer.input_bytes > 0
        send(f.gate, {:mmo_voxel_bytes, f.old, :binary.copy(<<0>>, 60)})
      else
        send(f.gate, {:mmo_voxel_bytes, f.old, :binary.copy(<<0>>, 60)})
        assert inspect_gate(f.gate).reliable_bytes == 60
        input(f.gate, f.old, 100)
      end

      closed = inspect_gate(f.gate)
      assert closed.closing and closed.pending_transfer == nil
      assert closed.reliable_bytes < 60
      assert_receive {:session_cast, {:cancel_transfer, gate, old, 101}}
      assert {gate, old} == {f.gate, f.old}
      send(f.source, :continue)
      assert inspect_gate(f.gate).closing
      refute_receive {:held, :prepare, _, _}, 50
    end
  end

  test "原Ready超时覆盖seal等待，释放alias后迟到回复不再启动目标" do
    f = fixture(transfer_ready_timeout_ms: 30)
    send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
    assert_receive {:held, :seal, source}
    assert_receive {:session_cast, {:cancel_transfer, gate, old, 101}}, 1_000
    assert {gate, old} == {f.gate, f.old}
    closed = inspect_gate(gate)
    assert closed.closing and closed.pending_transfer == nil
    send(source, :continue)
    assert inspect_gate(gate).closing
    refute_receive {:held, :prepare, _, _}, 50
  end

  @tag :pending_close
  test "目标关闭先于commit回复时立即关闭连接，迟到成功不复活身份" do
    f = fixture()
    send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
    assert_receive {:held, :seal, source}
    send(source, :continue)
    assert_receive {:held, :prepare, claims, gate}
    send(claims, :continue)
    input(gate, f.old, 100)
    fresh = f.fresh
    assert_receive {:target_input, ^fresh, _, _}
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}
    send(equipment, :continue)
    assert_receive {:held, :commit, ^claims, ^gate}
    send(gate, {:mmo_close, fresh, 4})
    closed = inspect_gate(gate)
    assert closed.closing
    assert closed.pending_transfer == nil
    assert_receive {:scene_leave, ^fresh}
    send(claims, :continue)
    assert inspect_gate(gate).identity == f.old
    refute_receive {:gate_committed, _}, 50
  end

  test "关闭只取消本次装备Task，不误杀既有edit worker" do
    existing = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> Process.exit(existing, :kill) end)
    f = fixture(existing_edit_worker: existing)
    send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
    assert_receive {:held, :seal, source}
    send(source, :continue)
    assert_receive {:held, :prepare, claims, gate}
    send(claims, :continue)
    input(gate, f.old, 100)
    fresh = f.fresh
    assert_receive {:target_input, ^fresh, _, _}
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}
    monitor = Process.monitor(equipment)
    send(gate, {:quic, :peer_send_shutdown, :control, %{}})
    assert_receive {:DOWN, ^monitor, :process, ^equipment, :killed}
    assert_receive {:scene_leave, ^fresh}
    assert Process.alive?(existing)
    assert inspect_gate(gate).closing
    refute_receive {:held, :commit, _, _}, 50
  end

  for failure <- [:raise, :exit] do
    @tag :equipment_exception
    test "真实装备调用#{failure}显式关闭并释放目标，不依赖Gate异常退出" do
      f = fixture()
      send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
      assert_receive {:held, :seal, source}
      send(source, :continue)
      assert_receive {:held, :prepare, claims, gate}
      send(claims, :continue)
      input(gate, f.old, 100)
      fresh = f.fresh
      assert_receive {:target_input, ^fresh, _, _}
      ready(gate, fresh)
      assert_receive {:held, :equipment, equipment, ^gate}
      monitor = Process.monitor(equipment)
      send(equipment, unquote(failure))
      assert_receive {:DOWN, ^monitor, :process, ^equipment, :normal}
      closed = inspect_gate(gate)
      assert closed.closing and closed.pending_transfer == nil
      assert_receive {:scene_leave, ^fresh}
      refute_receive {:held, :commit, _, _}, 50
    end
  end

  defp held_ready(f) do
    send(f.gate, {:mmo_transfer_request, f.old, f.source, 2})
    assert_receive {:held, :seal, source}
    send(source, :continue)
    assert_receive {:held, :prepare, claims, gate}
    send(claims, :continue)
    input(gate, f.old, 100)
    fresh = f.fresh
    assert_receive {:target_input, ^fresh, _, _}
    {gate, claims, fresh}
  end

  defp held_commit(f) do
    {gate, claims, fresh} = held_ready(f)
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}
    send(equipment, :continue)
    assert_receive {:held, :commit, ^claims, ^gate}
    {gate, claims, fresh}
  end

  defp probe(gate, request_id) do
    {:ok, bytes} =
      Session.Codec.encode(%Session.TimeProbe{request_id: request_id, client_send_us: 1})

    bytes = IO.iodata_to_binary(bytes)
    send(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}})
  end

  test "Ready 后两阶段的新身份首面查询排队，提交后各分发一次" do
    f = fixture(existing_edit_worker: self())
    {gate, claims, fresh} = held_ready(f)
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}

    for {phase, id} <- [equipping: 1, committing: 2] do
      assert inspect_gate(gate).pending_transfer.phase == phase

      {:ok, bytes} =
        Session.Codec.encode(%Session.RemoteSurfaceQuery{
          identity: fresh,
          request_id: id,
          purpose: 1,
          direction: {1.0, 0.0, 0.0}
        })

      send(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}})
      assert inspect_gate(gate).transfer_frame_bytes == id * byte_size(bytes)

      if phase == :equipping do
        send(equipment, :continue)
        assert_receive {:held, :commit, ^claims, ^gate}
      end
    end

    send(claims, :continue)
    assert_receive {:gate_committed, ^fresh}
    assert inspect_gate(gate).transfer_frame_bytes == 0

    for id <- 1..2 do
      assert_receive {{:remote_surface_query, %{identity: ^fresh, request_id: ^id}},
                      %{identity: ^fresh, player: player}, _}

      assert player == f.target
    end

    refute_received {{:remote_surface_query, _}, _, _}
  end

  test "提交期间仅接纳新玩家的首个后继，排空可靠帧后同回合封口" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    target = f.target
    probe(gate, 31)
    send(gate, {:mmo_transfer_request, fresh, target, 3})
    send(gate, {:mmo_transfer_request, fresh, target, 4})
    probe(gate, 32)
    assert inspect_gate(gate).transfer_frame_bytes > 0
    send(claims, :continue)

    assert_receive {:after_commit, %{phase: :sealing, target_scene_id: 3}}
    assert inspect_gate(gate).transfer_frame_bytes == 0

    for expected <- [
          {:target_probe, fresh, 31},
          {:target_probe, fresh, 32},
          {:next_seal, fresh, target}
        ] do
      assert_receive actual when elem(actual, 0) in [:target_probe, :next_seal]
      assert actual == expected
    end

    refute_receive {:next_seal, _, _}, 50
  end

  test "Ready 前的目标、提交中的旧身份与陌生进程均不能发起后继" do
    f = fixture()
    {gate, claims, fresh} = held_ready(f)
    send(gate, {:mmo_transfer_request, fresh, f.target, 3})
    ready(gate, fresh)
    assert_receive {:held, :equipment, equipment, ^gate}
    send(equipment, :continue)
    assert_receive {:held, :commit, ^claims, ^gate}
    send(gate, {:mmo_transfer_request, f.old, f.target, 3})
    send(gate, {:mmo_transfer_request, fresh, self(), 3})
    send(gate, {:mmo_transfer_request, f.old, f.source, 3})
    assert inspect_gate(gate).pending_transfer.phase == :committing
    send(claims, :continue)
    assert_receive {:after_commit, nil}
    refute_receive {:next_seal, _, _}, 50
  end

  test "提交失败清理后继与目标" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    send(gate, {:mmo_transfer_request, fresh, f.target, 3})
    assert inspect_gate(gate).pending_transfer.phase == :committing
    send(claims, :fail)
    assert_receive {:scene_leave, ^fresh}
    assert %{closing: true, pending_transfer: nil, transfer_committed: 0} = inspect_gate(gate)
    refute_receive {:next_seal, _, _}, 50
  end

  defp mechanism(gate, scene, request_id) do
    {:ok, bytes} =
      MmoContracts.Voxel.Codec.encode(
        {:voxel_mechanism_intent,
         %{
           request_id: request_id,
           client_intent_seq: request_id,
           logical_scene_id: scene,
           instance_id: {0, 0},
           part_index: 0,
           action: :subscribe
         }}
      )

    bytes = IO.iodata_to_binary(bytes)
    send(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :voxel, %{}})
  end

  defmodule TimedOutWorld do
    # 只替代调用预算，在受控的不回复端点上触发真实 GenServer 超时。
    def send_caster_state(world, cid, request, recipient),
      do: GenServer.call(world, {:send_caster_state, cid, request, recipient}, 0)
  end

  test "施法刷新超时显式返回未知结果，不改投、不重发" do
    gate = self()
    fresh = id(2, 2)

    state = %{
      status: :in_scene,
      voxim_overlay: true,
      identity: fresh,
      cid: 101,
      world_mod: TimedOutWorld,
      world_ref: gate,
      sink: GateServer.Session.Sink.quic(gate, make_ref())
    }

    task =
      Task.async(fn ->
        GateServer.Session.Dispatch.handle(
          {:voxel_caster_state_request, %{request_id: 0}},
          state
        )
      end)

    assert {:error, :world_timeout} = Task.await(task)
    assert_received {:"$gen_call", _, {:send_caster_state, 101, 0, {^gate, ^fresh}}}
    refute_received {:"$gen_call", _, {:send_caster_state, _, _, _}}
  end

  test "装备读取后 World 退出，提交后刷新完成计数并有序关闭 fresh 会话" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    :ok = stop_supervised(:world)
    refute Process.alive?(f.world)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(claims, :continue)
        assert_receive {:gate_committed, ^fresh}
        assert_receive {:gate_closing, :scene_unavailable, 2, 0}
        assert inspect_gate(gate).closing
      end)

    assert log =~ "kind=voxel_caster_state_request request_id=0"
    assert log =~ "world_unavailable"
    assert log =~ "noproc"
  end

  @tag :post_ready_barrier
  test "Ready后的TimeProbe提交屏障不提前回复，普通帧按FIFO由fresh owner处理" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    probe(gate, 31)
    probe(gate, 32)
    mechanism(gate, 2, 41)
    mechanism(gate, 2, 42)
    input(gate, fresh, 200)
    assert_receive {:target_input, ^fresh, _, _}
    inspect_gate(gate)
    refute_receive {:target_probe, _, _}, 50
    refute_receive {:mechanism_called, _, _, _}, 50
    GenServer.stop(f.source, :normal)
    send(claims, :continue)
    assert_receive {:gate_committed, ^fresh}
    assert_receive {:target_probe, ^fresh, 31}
    assert_receive {:target_probe, ^fresh, 32}
    target = f.target
    assert_receive {:caster_refresh, ^gate, ^fresh}
    assert_receive {:mechanism_called, ^target, ^fresh, 41}
    assert_receive {:mechanism_called, ^target, ^fresh, 42}
    refute inspect_gate(gate).closing
  end

  @tag :post_ready_barrier
  test "装备读取后commit等待中的cid失效通知提交后刷新，不静默丢失" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    send(gate, {:equipment_invalidated, 101})
    inspect_gate(gate)
    refute_receive :equipment_refreshed, 50
    send(claims, :continue)
    assert_receive {:gate_committed, ^fresh}
    assert_receive {:caster_refresh, ^gate, ^fresh}
    assert_receive :equipment_refreshed
  end

  test "暂存首帧正式解码拒绝后停止drain，不派发后续机构请求" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    send(gate, {:mmo_transfer_request, fresh, f.target, 3})
    send(gate, {:quic, <<1::32, 255>>, :voxel, %{}})
    mechanism(gate, 2, 51)
    refute inspect_gate(gate).closing
    send(claims, :continue)
    assert_receive {:gate_committed, ^fresh}
    closed = inspect_gate(gate)
    assert closed.closing and closed.transfer_frame_bytes == 0
    assert closed.pending_transfer == nil
    refute_receive {:next_seal, _, _}, 50
    refute_receive {:mechanism_called, _, _, 51}, 50
  end

  test "pending fresh SessionEnd不被postReady帧队列阻塞，清队列并丢弃迟到成功" do
    f = fixture()
    {gate, claims, fresh} = held_commit(f)
    probe(gate, 61)
    assert inspect_gate(gate).transfer_frame_bytes > 0
    {:ok, bytes} = Session.Codec.encode(%Session.SessionEnd{identity: fresh, reason: 1})
    bytes = IO.iodata_to_binary(bytes)

    # 主动退出记录为 info，测试默认 warning。只在本例开启 Gate 的离场日志。
    previous = :logger.get_module_level(QuicConnection)
    :ok = :logger.set_module_level(QuicConnection, :info)

    on_exit(fn ->
      case previous do
        [] -> :logger.unset_module_level(QuicConnection)
        [{_, level}] -> :logger.set_module_level(QuicConnection, level)
      end
    end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}})
        closed = inspect_gate(gate)
        assert closed.closing and closed.transfer_frame_bytes == 0
      end)

    assert log =~ "reason=client_leave"
    assert_receive {:scene_leave, ^fresh}
    send(claims, :continue)
    refute_receive {:gate_committed, _}, 50
    refute_receive {:target_probe, _, 61}, 50
  end

  for kind <- [:voxel, :notification] do
    test "postReady #{kind}暂存共享原连接字节预算，超限后全部释放" do
      f = fixture(max_reliable_queue_bytes: 500)
      {gate, claims, fresh} = held_commit(f)
      before = inspect_gate(gate)

      if unquote(kind) == :voxel do
        payload = :binary.copy(<<0>>, 501 - before.reliable_bytes)
        send(gate, {:quic, <<byte_size(payload)::32, payload::binary>>, :voxel, %{}})
      else
        for _ <- 1..32, do: send(gate, {:equipment_invalidated, 101})
      end

      closed = inspect_gate(gate)
      assert closed.closing and closed.transfer_frame_bytes == 0
      assert closed.pending_transfer == nil
      assert_receive {:scene_leave, ^fresh}
      send(claims, :continue)
      refute_receive {:gate_committed, _}, 50
      refute_receive :equipment_refreshed, 50
    end
  end
end
