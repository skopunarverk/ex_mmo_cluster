defmodule SceneServer.Movement.CombatLegalityIntegrationTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Session
  alias SceneServer.{Body, Movement.Player}
  alias VoxelRegion.Protection

  # 仅替代移动时钟、网络和分区数据来源。命中经真实 Player 提交回调和 Body 结算。
  def reliable(pid, _, _, message), do: send(pid, message)

  @identity %Session.Identity{session_epoch: 7, scene_id: 1, scene_epoch: 2}

  defp owner(resolver) do
    %{
      id: 20,
      epoch: 1,
      identity: @identity,
      life_generation: 99,
      kind: 0,
      ready: true,
      transfer: nil,
      failure: nil,
      profile: MmoContracts.Relation.blank(),
      state: %{position: {2.0, 0.0, 0.0}},
      config: %{combat_scope: {{-4, -4, -4}, {4, 4, 4}}, legality_resolver: resolver},
      body: Body.new(),
      equipment_mods: MmoContracts.Equipment.mods(MmoContracts.Equipment.empty_sheet()),
      active_buffs: %{},
      body_owned: false,
      body_sent: nil,
      gate: self(),
      sink: __MODULE__,
      pending_impulses: [],
      effect_receipts: %{},
      action: nil,
      brace_recover_until_tick: nil,
      movement_scales: [{0, 1.0, 1.0}],
      scene_id: 1,
      scene_epoch: 2,
      tick: 40,
      simulation_tick: 40,
      scene: self(),
      updates: %{transaction_seq: 0, revision: 1},
      clock: {SceneServer.Movement.Clock, nil},
      time_origin: 0,
      time_mono_origin: 0,
      mono_origin: 0
    }
  end

  defp hit(state, controller, seq) do
    effect = %{
      key: {@identity, seq},
      request_id: seq,
      part: :torso,
      actor: %{
        cid: 10,
        controller: controller,
        position: {0, 0, 0},
        identity: @identity,
        life_generation: 98
      },
      target: %{id: 20, identity: @identity, life_generation: 99, position: {1, 0, 0}},
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt}
    }

    Player.handle_call({:receive_effect, effect}, {self(), make_ref()}, state)
  end

  test "正式交战普通区扣血，目标当前已在中立飞地时旧采样不能穿透停火" do
    protection =
      Protection.apply(Protection.new(), %{
        {1, 1} => %{holder: {:order, 7}, min: {2, 0}, max: {2, 0}}
      })

    state =
      owner(fn actor, target ->
        %{
          zone: %{security_tier: :high_sec},
          active_guild_war?: true,
          in_order_enclave?:
            Protection.enclave_truce?(protection, actor.position, target.position)
        }
      end)

    outside = put_in(state.state.position, {1, 0, 0})
    assert {:reply, {:ok, %{body: %{life: 80}}}, damaged} = hit(outside, :player, 1)
    entered = put_in(damaged.state.position, {2, 0, 0})
    assert {:reply, {:error, :combat_not_permitted}, ^entered} = hit(entered, :player, 2)
  end

  test "城区玩家被拒且生命不变，卫兵可执法" do
    state =
      owner(fn actor, _ ->
        %{
          zone: %{security_tier: :city},
          attacker: %{kind: actor.controller},
          guard_enforcing?: actor.controller == :npc
        }
      end)

    assert {:reply, {:error, :combat_not_permitted}, ^state} = hit(state, :player, 1)
    assert {:reply, {:ok, %{body: %{life: 80}}}, _} = hit(state, :npc, 2)
  end
end
