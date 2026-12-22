Code.require_file("body_case.exs", __DIR__)

defmodule SceneServer.Movement.FrostMovementTest do
  @moduledoc """
  分类：Test-only。Player 纯回调边界测试，可直接构造身体与时间线输入，不向在线 authority 注入状态。
  使用真实 Repair、InputSlots、CollisionUpdates 与 Native；Native 包装只记录实际步进参数，Sink 只记录下行。
  不覆盖真实 World 产伤或网络客户端。手算：基础速度 8，深冻伤 0.65 → 5.2，修复 25% → 6.6。
  """
  use SceneServer.Movement.BodyCase, async: true
  @moduletag :t0

  alias MmoContracts.Movement

  defp player(store),
    do: %{healthy_player(store) | body: %{Body.new() | frost_dose_k_s: 600.0, protein_g: 0.0}}

  defp body_tick(state) do
    {:noreply, next} = Player.handle_info(:body_tick, state)
    next
  end

  defp input(state, seqs) do
    frames =
      for seq <- seqs,
          do: %Movement.InputFrame{
            input_seq: seq,
            axis_x: 32767,
            axis_z: 0,
            yaw: 0,
            action_flags: 0
          }

    # 受控入口：该批真实输入在首槽截止前一个 tick 到达；后续先入队再发布对应时间线。
    arrived = div((Enum.min(seqs) - 1) * 1_000_000, 60)

    {:noreply, next} =
      Player.handle_cast(
        {:input, state.identity, %Movement.InputBatch{identity: state.identity, frames: frames},
         arrived},
        state
      )

    next
  end

  test "新身体倍率在已发布 tick + 1 生效，积压步仍使用历史倍率；显式传参不篡改 Profile 且超速顺摩擦衰减", ctx do
    state = body_tick(player(ctx.body_store))
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 11, factor: 0.65}}
    state = input(state, [9, 10])

    for _ <- 1..2 do
      assert_receive {:stepped, profile, [{20, _, {1.0, +0.0, 0}, 1.0, 1.0, [], _}]}
      assert profile == state.config.profile_tuple
    end

    state = input(state, [11, 12])
    {:noreply, state} = Player.handle_info({:timeline, 12, 0, 1, [], []}, state)

    for _ <- 1..2 do
      assert_receive {:stepped, profile, [{20, _, {1.0, +0.0, 0}, 0.65, 1.0, [], _}]}
      assert profile == state.config.profile_tuple
    end

    # 新核（有界驱动）不瞬间抹除已有 8.0 m/s 惯性，经过 2 拍动摩擦（每拍 0.098 m/s）仍明显高于 5.2 m/s。
    assert elem(state.state.velocity, 0) > 7.5
    assert state.simulation_tick == 12
    assert state.movement_scales == [{11, 0.65, 1.0}]

    # 继续跑 30 拍（总共 32 拍 > (8.0-5.2)/0.098 ≈ 29 拍），平滑收敛到新的期望步速 5.2 m/s。
    state = input(state, 13..42)
    {:noreply, state} = Player.handle_info({:timeline, 42, 0, 1, [], []}, state)
    assert_in_delta elem(state.state.velocity, 0), 5.2, 1.0e-9
    {:reply, observed, _} = Player.handle_call(:observe, nil, state)
    assert observed.movement_factor == 0.65
    assert observed.movement_apply_tick == 11
    assert_in_delta observed.movement_speed, 5.2, 1.0e-12

    state = body_tick(%{state | body: %{state.body | frost_heal: 0.5}})
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 43, factor: 1.0}}
    state = input(state, 43..62)
    {:noreply, state} = Player.handle_info({:timeline, 62, 0, 1, [], []}, state)
    assert_in_delta elem(state.state.velocity, 0), 8.0, 1.0e-9
    assert state.movement_scales == [{43, 1.0, 1.0}]
  end

  test "倍率不变不重复发，同 tick 后到变化覆盖，修复恢复全速", ctx do
    state = body_tick(player(ctx.body_store))
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 11, factor: 0.65}}
    state = body_tick(state)
    refute_receive {:reliable, _, :voxel, %Movement.SpeedScale{}}, 0
    state = body_tick(%{state | body: %{state.body | frost_heal: 0.25}})
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 11, factor: factor}}
    assert_in_delta factor, 0.825, 1.0e-12
    assert state.movement_scales == [{11, factor, 1.0}, {0, 1.0, 1.0}]
    state = body_tick(%{state | tick: 12, body: %{state.body | frost_heal: 0.5}})
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 13, factor: 1.0}}
    assert state.movement_scales == [{13, 1.0, 1.0}, {11, factor, 1.0}, {0, 1.0, 1.0}]
  end

  test "复活身体在未来 tick 发布恢复全速", ctx do
    state = body_tick(player(ctx.body_store))
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{factor: 0.65}}
    state = body_tick(%{state | tick: 11, body: %{state.body | status: :dead}})
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 12, factor: 1.0}}
    assert state.body.weak_s == 119.0
    assert state.body.daze_s == 39.0
  end

  test "移交封存与导入保留未消费的倍率；prepared 身体计时不提前推进或发送", ctx do
    source = body_tick(player(ctx.body_store))
    mods = %{source.equipment_mods | contact_heat_factor: 0.6}
    {:reply, :ok, source} = Player.handle_call({:set_equipment_mods, mods}, nil, source)
    assert_receive {:reliable, _, :voxel, %Movement.SpeedScale{apply_tick: 11, factor: 0.65}}

    # 纯回调小例：封存前收到尚未被下一次身体 tick 消费的 90 J，移交必须完整带走。
    heat = %{
      q_j: 90.0,
      tissue_j: 40.0,
      max_contact_k: 330.0,
      sole_k: 320.0,
      immersed: 0.5,
      seq: 1
    }

    {:noreply, source} = Player.handle_info({:body_heat, heat}, source)
    assert source.body_heat == Map.delete(heat, :seq)
    ref = make_ref()

    assert {:noreply, sealed} =
             Player.handle_call(
               {:seal, source.identity},
               {self(), ref},
               %{source | transfer: :requested}
             )

    assert_receive {^ref, {:ok, cut}}

    assert cut.movement_scales == [{11, 0.65, 1.0}, {0, 1.0, 1.0}]
    assert cut.body_heat == source.body_heat
    assert {:noreply, ^sealed} = Player.handle_info(:body_tick, sealed)

    {:ok, target} =
      Player.init(Keyword.merge(opts(ctx.body_store), import: cut, tail: [], tick: 10))

    assert target.movement_scales == cut.movement_scales
    assert target.equipment_mods == mods
    assert target.body_heat == source.body_heat
    assert {:noreply, ^target} = Player.handle_info(:body_tick, target)
    refute_receive {:reliable, _, :voxel, %Movement.SpeedScale{}}, 0
    activation = make_ref()
    from = {self(), activation}
    identity = target.identity
    assert {:noreply, prepared} = Player.handle_call({:activate, identity}, from, target)
    assert prepared.transfer == :prepared
    refute_received {^activation, _}
    assert_receive {:finish_activation, ^identity, ^from} = finish
    assert {:noreply, active} = Player.handle_info(finish, prepared)
    assert_receive {^activation, :ok}
    assert active.transfer == nil
    assert active.movement_scales == cut.movement_scales
    active = input(active, [9, 10])
    {:noreply, active} = Player.handle_info({:timeline, 11, 0, 1, [], []}, active)
    active = input(active, [11])
    assert active.movement_scales == [{11, 0.65, 1.0}]
    for _ <- 1..2, do: assert_receive({:stepped, _, [{20, _, _, 1.0, 1.0, [], _}]})
    assert_receive {:stepped, _, [{20, _, _, 0.65, 1.0, [], _}]}
    refute_received {:stepped, _, _}
  end

  test "真实 Native 固定步同时消费冻伤和前摇限制，原始跑跳输入不能越过约束", ctx do
    state =
      player(ctx.body_store) |> body_tick() |> input([9, 10]) |> Map.put(:authority_ref, self())

    for _ <- 1..2, do: assert_receive({:stepped, _, _})
    request = %{action: 1, client_intent_seq: 1, request_id: 1, direction: {1.0, 0.0, 0.0}}

    {:noreply, state} =
      Player.handle_call({:spell, state.identity, request, %{}}, {self(), make_ref()}, state)

    # `actor_context/1` 在起手瞬间沿当前在途速度外推 2 步预测眼点（不改权威位置）；先排空这 2 条探针步进，
    # 再断言前摇期间 11..40 全部 30 个权威固定步同时受冻伤与前摇输入限制约束。
    for _ <- 1..2, do: assert_receive({:stepped, _, _})
    refute_receive {:stepped, _, _}, 0

    frames =
      for n <- 11..70,
          do: %Movement.InputFrame{
            input_seq: n,
            axis_x: 32767,
            axis_z: 0,
            yaw: 0,
            action_flags: 1
          }

    {:noreply, state} =
      Player.handle_cast(
        {:input, state.identity, %Movement.InputBatch{identity: state.identity, frames: frames},
         166_666},
        state
      )

    {:noreply, state} = Player.handle_info({:timeline, 70, 0, 1, [], []}, state)

    for _ <- 11..70 do
      assert_receive {:stepped, profile, [{20, _, {1.0, +0.0, 1}, 0.65, 0.35, [], _}]}
      assert profile == state.config.profile_tuple
    end

    assert_in_delta elem(state.state.velocity, 0), 1.82, 1.0e-9
    assert state.state.grounded == 1
    assert_in_delta elem(state.state.position, 1), 1.91, 0.02
  end
end
