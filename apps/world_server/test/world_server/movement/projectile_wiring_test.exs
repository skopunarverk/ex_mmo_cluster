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
    def handle_call(:projectile_targets, _from, {players, _} = state) do
      {:reply, {:members, Enum.map(players, &{&1, 1}), nil, []}, state}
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
    start = MmoContracts.ServerTime.server_us({FixedClock, 1_000_000})

    %{
      valid_from_us: start,
      reach_mps: 60.0,
      trajectory: [{start, start + 500_000, pos, pos}],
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
    # 城市路由摘除后，同坐标青岚目标也不能被城市冲击波选中。
    assert Projectile.burst_candidates({"city", self()}) == []
    assert Enum.map(candidates, & &1.id) == [31]
  end

  defp crossing(contexts, attrs \\ %{}) do
    players = for c <- contexts, do: start_supervised!({FakePlayer, c}, id: c.id)
    scene = start_supervised!({FakeScene, {players, self()}})

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{scene_ref: scene, world_ref: self()}
    })

    shot = %{
      projectile_source: %{kind: :world, cid: 0, identity: nil, position: {2, 5, 5}},
      origin: {2, 5, 5},
      velocity: {40, 0, 0},
      t0_us: MmoContracts.ServerTime.server_us({FixedClock, 1_000_000}),
      age_s: 0.0,
      massless: true,
      radius_m: 0.0
    }

    {duration, attrs} = Map.pop(attrs, :duration_us, 50_000)

    [{_, _, sample}] =
      Projectile.poll([{1, Map.merge(shot, attrs)}], {FixedClock, 1_000_000 + duration})

    sample
  end

  defp transverse(z0, z1) do
    t = MmoContracts.ServerTime.server_us({FixedClock, 1_000_000})

    player_ctx(21, 1, {3, 5, z1})
    |> Map.merge(%{
      profile: %{radius: 0.0, half_height: 0.4},
      trajectory: [{t, t + 50_000, {3, 5, z0}, {3, 5, z1}}]
    })
  end

  @tag :slice4
  test "30 m/s 横移目标两端均错过，在 25 ms 相遇" do
    assert {:sample, _, _, {frac, target}, sampled, _} = crossing([transverse(4.25, 5.75)])
    assert_in_delta frac, 0.5, 1.0e-8
    assert target.impact_time_us == sampled - 25_000
  end

  @tag :slice4
  test "目标 50 ms 才到达弹丸已经飞过的位置" do
    assert {:sample, _, _, nil, _, _} = crossing([transverse(3.5, 5.0)])
  end

  @tag :slice4
  test "移动船体先于人物拦截" do
    hull =
      Map.merge(transverse(4.25, 5.75), %{
        kind: :vehicle,
        id: {:vehicle, 1, 1, 0},
        radius_m: 0.25
      })

    assert {:sample, _, _, {frac, %{kind: :vehicle}}, _, _} =
             crossing([hull, player_ctx(20, 1, {3.6, 5, 5})])

    assert_in_delta frac, 0.4, 1.0e-8
  end

  @tag :slice4
  test "目标实步只覆盖前半段时不消费尚未确认的尾段" do
    target = transverse(4.25, 4.625)
    [{t, _, a, b}] = target.trajectory
    target = %{target | trajectory: [{t, t + 25_000, a, b}]}
    assert {:sample, age, _, nil, _, _} = crossing([target])
    assert_in_delta age, 0.025, 1.0e-9
  end

  @tag :slice4
  test "瞬移越过弹道后，清空的历史不会留下百米连线" do
    c = transverse(-45, 55)
    target = %{c | trajectory: [], valid_from_us: c.valid_from_us + 25_000}
    assert {:sample, _, _, nil, _, _} = crossing([target])
  end

  @tag :fix4
  test "首次生效在弹道结束，禁止回填旧弦" do
    c = transverse(5, 5)

    assert {:sample, 0.05, _, nil, _, []} =
             crossing([%{c | valid_from_us: c.valid_from_us + 50_000, trajectory: []}])
  end

  @tag :fix4
  test "跨步缺口只能推进到前一实步末端" do
    c = transverse(5, 5)
    t = c.valid_from_us
    p = c.position
    c = %{c | trajectory: [{t + 40_000, t + 50_000, p, p}, {t, t + 10_000, p, p}]}
    assert {:sample, 0.01, _, nil, _, _} = crossing([c])
  end

  @tag :fix4
  test "有界可达域排除远处滞后的目标" do
    c = player_ctx(22, 1, {90, 5, 90})
    t = c.valid_from_us

    assert {:sample, 0.05, _, nil, _, []} =
             crossing([
               %{
                 c
                 | valid_from_us: t - 10_000,
                   trajectory: [{t - 10_000, t, c.position, c.position}]
               }
             ])
  end

  @tag :fix4
  test "穿甲降速后才相交的候选仍在" do
    c = player_ctx(22, 1, {2.85, 5, 5})
    t = c.valid_from_us

    c = %{
      c
      | profile: %{half_height: 0.1, radius: 0.1},
        trajectory: [
          {t + 33_333, t + 50_000, {2.85, 5, 4.5}, c.position},
          {t, t + 33_333, {2.85, 5, 3.5}, {2.85, 5, 4.5}}
        ]
    }

    assert {:sample, 0.05, _, nil, _, [%{id: 22}]} = crossing([c], %{piercing: true})
  end

  @tag :fix4
  test "接触速度取自相交实步" do
    assert {:sample, _, _, {_, hit}, _, _} = crossing([transverse(4.25, 5.75)])
    assert_in_delta elem(hit.velocity, 2), 30, 1.0e-8
  end

  @tag :fix4
  test "无人物伤害来源的普通弹仍受船体阻挡" do
    hull =
      Map.merge(transverse(4.25, 5.75), %{
        kind: :vehicle,
        id: {:vehicle, 1, 1, 0},
        radius_m: 0.25
      })

    assert {:sample, _, nil, {_, %{kind: :vehicle}}, _, [_]} =
             crossing([hull, player_ctx(20, 1, {2.6, 5, 5})], %{projectile_source: nil})
  end

  @tag :fix4
  test "追踪取共同截止位置，不替换同号异代目标" do
    c = transverse(4, 6)
    t = c.valid_from_us
    c = %{c | position: {10, 5, 6}, trajectory: [{t, t + 50_000, {10, 5, 4}, {10, 5, 6}}]}

    # 第二个目标位于尾段终点，已确认的前半段与它不相交，下一步无法排除。
    limit = player_ctx(20, 1, {4, 5, 5})
    limit = %{limit | trajectory: [{t, t + 25_000, limit.position, limit.position}]}
    track = Map.take(c, [:id, :identity, :life_generation])
    assert {:sample, 0.025, _, nil, _, eligible} = crossing([limit, c], %{track_target: track})
    assert [%{id: 21, position: {_, _, z}}] = eligible
    assert_in_delta z, 5.0, 1.0e-9
    refute VoxelRegion.Magic.Semblance.tracked?(track, %{c | identity: %{scene_id: 2}})
    refute VoxelRegion.Magic.Semblance.tracked?(track, %{c | life_generation: 2})
  end

  @tag :fix4
  test "两秒积压依然保留远端目标在最大速度下到达前的安全前缀" do
    c = player_ctx(22, 1, {90, 5, 90})
    t = c.valid_from_us
    c = %{c | valid_from_us: t - 10_000, trajectory: [{t - 10_000, t, c.position, c.position}]}
    assert {:sample, age, _, nil, _, []} = crossing([c], %{duration_us: 2_000_000})
    assert age > 1.0 and age < 2.0
  end
end
