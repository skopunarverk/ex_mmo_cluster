defmodule WorldServer.Movement.ProjectileWiringTest do
  @moduledoc """
  只测试：动量 × 魔法接线切片 1B 中 `WorldServer.Movement.Projectile` 的三处接线：
  - C8a: 弹道跨越多个 Scene 时采样覆盖所有配置 Scene（不只查出发 Scene）。
  - #5: 施法者死亡或离线后，已离膛的物理弹丸仍按发射时位置与目标 Harm 命中人物。
  - D1-A①: `:world` 工坊轨道炮源（`cid: 0, identity: nil`）按目标 `Harm` 命中人物，且 `notify/2` 跳过 `identity == nil` 不崩溃。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias WorldServer.Movement.Projectile

  defmodule FakePlayer do
    use GenServer

    def start_link(ctx), do: GenServer.start_link(__MODULE__, ctx)

    @impl true
    def init(ctx), do: {:ok, ctx}

    @impl true
    def handle_call({:hit_context, _body_for}, _from, ctx) do
      {:reply, {:ok, Map.put(ctx, :player, self())}, ctx}
    end
  end

  defmodule FakeScene do
    use GenServer

    def start_link({players, notify_to}),
      do: GenServer.start_link(__MODULE__, {players, notify_to})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:tool_candidates, _from, {players, _} = state) do
      {:reply, {:ok, players}, state}
    end

    @impl true
    def handle_call(:burst_candidates, _from, {players, _} = state) do
      {:reply, {:members, Enum.map(players, &{&1, 1}), nil}, state}
    end

    @impl true
    def handle_info({:combat_event, _, _, _}, state), do: {:noreply, state}

    def handle_info(
          {:projectile_receipt, id, _identity, _life, _hit, seq},
          {_, notify_to} = state
        ) do
      send(notify_to, {:receipt_forwarded, id, seq})
      {:noreply, state}
    end
  end

  defmodule FixedClock do
    def now(us), do: us
  end

  defp player_ctx(id, scene_id, pos, opts \\ []) do
    %{
      id: id,
      identity: %{scene_id: scene_id, session_epoch: 1},
      life_generation: Keyword.get(opts, :life_generation, 1),
      position: pos,
      sim_tick: 1,
      velocity: {0.0, 0.0, 0.0},
      profile: %{radius: 0.35, half_height: 0.9, mass_kg: 74.4},
      scope: Keyword.get(opts, :scope, {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}),
      status: Keyword.get(opts, :status, :alive),
      tissue_k: 310.0,
      tissue_c_j_per_k: 2000.0,
      body: nil
    }
  end

  setup do
    previous = Application.get_env(:world_server, :movement_routes)
    on_exit(fn -> Application.put_env(:world_server, :movement_routes, previous) end)
    :ok
  end

  test "C8a & #5: 跨 Scene 命中邻区目标，且施法者死亡后已离膛弹丸仍按冻结来源命中" do
    # 施法者在 Scene 1 已死亡；目标在 Scene 2 的弹道上 (10, 5, 5)
    {:ok, dead_caster} =
      start_supervised(
        {FakePlayer, player_ctx(10, 1, {2.0, 5.0, 5.0}, status: :dead)},
        id: :dead_caster
      )

    {:ok, target_s2} =
      start_supervised(
        {FakePlayer, player_ctx(20, 2, {10.0, 5.0, 5.0}, status: :alive)},
        id: :target_s2
      )

    {:ok, scene1} = start_supervised({FakeScene, {[dead_caster], self()}}, id: :scene1)
    {:ok, scene2} = start_supervised({FakeScene, {[target_s2], self()}}, id: :scene2)

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{scene_ref: scene1, world_ref: self(), scene_epoch: 1},
      2 => %{scene_ref: scene2, world_ref: self(), scene_epoch: 1}
    })

    t0 = MmoContracts.ServerTime.server_us({FixedClock, 1_000_000})

    shot = %{
      projectile_source: %{
        cid: 10,
        identity: %{scene_id: 1, session_epoch: 1},
        life_generation: 1,
        position: {2.0, 5.0, 5.0}
      },
      origin: {2.0, 5.0, 5.0},
      velocity: {20.0, 0.0, 0.0},
      t0_us: t0,
      age_s: 0.0,
      massless: true,
      radius_m: 0.25
    }

    assert [{{1, 0}, +0.0, {:sample, _age, _actor, {frac, hit_target}, _now, candidates}}] =
             Projectile.poll([{{1, 0}, shot}], {FixedClock, 1_500_000})

    assert hit_target.id == 20
    assert {:error, :no_target} = Projectile.track_target(nil, %{cid: 20}, 10, 1)

    for {tier, enclave} <- [{:city, false}, {:null_sec, true}] do
      resolver = fn _, _ ->
        %{
          zone: %{security_tier: tier},
          in_order_enclave?: enclave,
          attacker: %{},
          victim: %{kind: :player}
        }
      end

      blocked = put_in(shot, [:projectile_source, :legality_resolver], resolver)

      assert {:error, :combat_not_permitted} =
               Projectile.track_target(nil, blocked.projectile_source, 20, 1)

      assert [{_, _, {:sample, _, _, nil, _, []}}] =
               Projectile.poll([{{1, 0}, blocked}], {FixedClock, 1_500_000})
    end

    assert frac > 0.0 and frac < 1.0
    assert Enum.map(candidates, & &1.id) == [20]
  end

  test "D1-A①: :world 工坊轨道炮按目标 Harm 命中/过滤人物，且 notify 跳过 nil 施法者身份" do
    # 目标 21 在战斗域内（可伤）；目标 22 禁伤（scope: nil，位于更近位置应被跳过）
    {:ok, safe_target} =
      start_supervised(
        {FakePlayer, player_ctx(22, 1, {5.0, 5.0, 5.0}, scope: nil)},
        id: :safe_target
      )

    {:ok, combat_target} =
      start_supervised(
        {FakePlayer, player_ctx(21, 1, {10.0, 5.0, 5.0})},
        id: :combat_target
      )

    {:ok, scene1} =
      start_supervised({FakeScene, {[safe_target, combat_target], self()}}, id: :scene1_w)

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{scene_ref: scene1, world_ref: self(), scene_epoch: 1}
    })

    t0 = MmoContracts.ServerTime.server_us({FixedClock, 1_000_000})

    shot = %{
      projectile_source: %{
        kind: :world,
        cid: 0,
        identity: nil,
        life_generation: 0,
        position: {2.0, 5.0, 5.0}
      },
      origin: {2.0, 5.0, 5.0},
      velocity: {200.0, 0.0, 0.0},
      t0_us: t0,
      age_s: 0.0,
      massless: true,
      radius_m: 0.0625
    }

    assert [{{2, 0}, +0.0, {:sample, _age, actor, {_frac, hit_target}, _now, candidates}}] =
             Projectile.poll([{{2, 0}, shot}], {FixedClock, 1_050_000})

    assert Enum.map(candidates, & &1.id) == [21]

    assert actor.cid == 0
    assert hit_target.id == 21

    # notify 对 actor.identity == nil 不崩溃，并正常通知目标
    hit = %{
      key: {:projectile, 2, 0},
      position: hit_target.position,
      q_j: 1.0,
      actor: actor,
      target: %{id: 21, identity: %{scene_id: 1, session_epoch: 1}, life_generation: 1}
    }

    assert :ok = Projectile.notify(hit, 777)
    assert_receive {:receipt_forwarded, 21, 777}, 200
  end

  test "C5 (#15): 单 Scene 未启动 (:noproc) 时 burst_candidates 不崩溃，照常汇总其他存活 Scene 候选" do
    {:ok, live_target} =
      start_supervised(
        {FakePlayer, player_ctx(31, 2, {10.0, 5.0, 5.0}, status: :alive)},
        id: :live_burst_target
      )

    {:ok, scene2} = start_supervised({FakeScene, {[live_target], self()}}, id: :scene2_burst)

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{
        scene_ref: {:voxim_scene_not_started_burst, node()},
        world_ref: self(),
        scene_epoch: 1
      },
      2 => %{scene_ref: scene2, world_ref: self(), scene_epoch: 1}
    })

    candidates = Projectile.burst_candidates()
    assert Enum.map(candidates, & &1.id) == [31]
  end
end
