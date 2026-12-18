defmodule SceneServer.Movement.WorldProfileSceneTest do
  @moduledoc """
  契约：验证 S1 `SceneServer.Movement.Scene`、`Player` 与 `Body.EphemeralStore` 对
  `MmoContracts.WorldProfile` 的接入：
  - `mobs: false` 时不启动野怪子进程，野怪控制 API 显式返回 `{:error, :module_disabled}`，
    而 `projectile_targets/1` 正常返回玩家集合；
  - `economy: false` / `vehicles: false` / `weather: false` 精确关闭对应入口与天气订阅；
  - `account_isolation: :isolated` 强制走 `EphemeralStore`，绝不触碰外部 `BodyStore`（零 PG 写入）；
  - `movement_profile` 覆写直接随 `SessionStart.profile` 下发客户端；
  - `body_mode: :invulnerable` 拒绝伤害作用；启动时拒绝非法 `WorldProfile`。
  层次：真实 `Scene` + `Player` + 碰撞核集成测试（内存替身时钟与世界快照，无数据库）。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.{Session, Voxel, WorldProfile}
  alias SceneServer.Body.EphemeralStore
  alias SceneServer.Movement.{Player, Scene}

  defmodule TestClock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_, _, _), do: :ok
  end

  defmodule TestSource do
    use GenServer
    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)
    def init(snapshot), do: {:ok, snapshot}

    def canonical_snapshot_and_subscribe(pid, _, subscriber, ref, _),
      do: GenServer.call(pid, {:snapshot, subscriber, ref})

    def handle_call({:snapshot, subscriber, ref}, _, snapshot) do
      send(subscriber, {:canonical_snapshot, ref, snapshot})
      {:reply, :ok, snapshot}
    end
  end

  defmodule ForbiddenBodyStore do
    def claim(_cid, _epoch, _opts), do: raise("隔离沙盒绝不应读取主世界 BodyStore")
    def save(_cid, _epoch, _bytes, _opts), do: raise("隔离沙盒绝不应写入主世界 BodyStore")
  end

  defp base_profile_map do
    %{
      "radius" => 0.4,
      "half_height" => 0.9,
      "speed" => 5.5,
      "acceleration" => 20.0,
      "braking" => 20.0,
      "air_braking" => 2.0,
      "friction" => 8.0,
      "braking_friction_factor" => 1.0,
      "air_control" => 0.35,
      "gravity" => 9.81,
      "jump_speed" => 6.0,
      "step_height" => 0.5,
      "snap_distance" => 0.25,
      "skin" => 0.02,
      "slope_radians" => 0.85,
      "mass_kg" => 70.0,
      "ground_slide_friction" => 0.6,
      "air_drag_coeff" => 0.02,
      "max_speed_mps" => 30.0,
      "fixed_hz" => 60
    }
  end

  defp lunar_movement_profile do
    %Session.Profile{
      radius: 0.4,
      half_height: 0.9,
      speed: 6.0,
      acceleration: 20.0,
      braking: 20.0,
      air_braking: 2.0,
      friction: 8.0,
      braking_friction_factor: 1.0,
      air_control: 0.6,
      gravity: 1.62,
      jump_speed: 8.5,
      step_height: 0.5,
      snap_distance: 0.25,
      skin: 0.02,
      slope_radians: 0.85,
      mass_kg: 70.0,
      ground_slide_friction: 0.6,
      air_drag_coeff: 0.02,
      max_speed_mps: 30.0,
      fixed_hz: 60
    }
  end

  defp scene_config do
    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, -1, -1],
      "l0_max_exclusive" => [1, 1, 1],
      "travel_min_m" => [-30.0, -30.0, -30.0],
      "travel_max_exclusive_m" => [30.0, 30.0, 30.0],
      "spawn_probes_m" => [[2.0, 10.0, 2.0], [3.0, 10.0, 2.0]],
      "spawn_min_y_m" => -20.0,
      "profile" => base_profile_map()
    }
  end

  defp floor_snapshot do
    %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks: [
        %Voxel.ChunkOccupancy{
          coord: {0, 0, 0},
          n: 16,
          scale_m: 1.0,
          origin_m: {0.0, 0.0, 0.0},
          cells:
            for(
              _z <- 0..15,
              y <- 0..15,
              _x <- 0..15,
              into: <<>>,
              do: <<if(y == 0, do: 1, else: 0)>>
            )
        }
      ],
      regions: for(x <- -1..0, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
    }
  end

  defp await(predicate, attempts \\ 1000) do
    if predicate.() do
      :ok
    else
      assert attempts > 0
      Process.sleep(1)
      await(predicate, attempts - 1)
    end
  end

  defp tick(scene, clock) do
    target = Scene.observe(scene).tick + 1
    :atomics.put(clock, 1, div(target * 1_000_000 + 59, 60))
    send(scene, :tick)
    await(fn -> Scene.observe(scene).tick == target end)
  end

  test "Scene 启动拒绝非法 WorldProfile" do
    Process.flag(:trap_exit, true)
    source = start_supervised!({TestSource, floor_snapshot()})
    clock = :atomics.new(1, signed: true)

    bad = %WorldProfile{
      world_id: "",
      kind: :sandbox,
      profile_revision: 0,
      template: {:flat, %{size_m: 256}},
      modules: %{},
      isolation: %{},
      quota: %{},
      rules: %{},
      movement_profile: nil,
      sim_params: %{}
    }

    assert {:error, {:invalid_world_profile, :invalid_world_id}} =
             Scene.start_link(
               scene_id: 1,
               scene_epoch: 1,
               world_ref: source,
               world_api: TestSource,
               config: scene_config(),
               clock: {TestClock, clock},
               world_profile: bad
             )
  end

  test "隔离沙盒 Scene 关闭野怪/经济/载具/天气，强制内存 BodyStore，下发自定义重力并保护无敌身体" do
    source = start_supervised!({TestSource, floor_snapshot()})
    clock = :atomics.new(1, signed: true)

    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_lunar", %{
        modules: %{
          thermal: false,
          liquid: false,
          circuit: false,
          magic: false,
          vehicles: false,
          mobs: false,
          weather: false,
          economy: false,
          sovereignty: false,
          body_mode: :invulnerable
        },
        movement_profile: lunar_movement_profile()
      })

    scene =
      start_supervised!({Scene,
       [
         scene_id: 1,
         scene_epoch: 7,
         world_ref: source,
         world_api: TestSource,
         config: scene_config(),
         clock: {TestClock, clock},
         # 即便调用方误传外部 BodyStore 与 weather_ref，沙盒配置也必须强制隔离与关闭
         body_store: {ForbiddenBodyStore, []},
         weather_ref: self(),
         world_profile: profile
       ]})

    await(fn -> Scene.observe(scene).initialized end)

    assert Scene.world_profile(scene) == profile
    scene_state = :sys.get_state(scene)
    assert scene_state.mob_runtime == nil
    assert scene_state.weather_ref == nil
    assert scene_state.body_store == {EphemeralStore, []}

    # 已关闭模块显式返回 :module_disabled
    assert {:error, :module_disabled} = Scene.observe_mobs(scene)
    assert {:error, :module_disabled} = Scene.spawn_mob(scene, :boar, {2.0, 1.0, 2.0})
    assert {:error, :module_disabled} = Scene.trade_action(scene, nil, %{})

    who = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

    assert {:error, :module_disabled} =
             Scene.vehicle_action(scene, who, %Session.VehicleAction{
               identity: who,
               request_id: 1,
               vehicle_id: 0,
               action_kind: 1,
               target_id: 0,
               surge: 0.0,
               yaw: 0.0,
               heave: 0.0,
               value: 0.0,
               flags: 0
             })

    assert {:error, :module_disabled} = Scene.export_vehicle(scene, 1)
    assert {:error, :module_disabled} = Scene.import_vehicle(scene, %{})
    assert {:error, :combat_not_permitted} = Scene.combat_targets(scene)

    # 玩家入场：不触发 ForbiddenBodyStore，并直接拿到自定义月球重力 Session.Profile
    {:ok, player} =
      Scene.join(
        scene,
        who,
        %{id: 101, kind: "player", profile: %{MmoContracts.Relation.blank() | name: "沙盒甲"}},
        self()
      )

    await(fn -> Scene.observe(scene).queue_length > 0 end)
    tick(scene, clock)

    assert_receive {:mmo_reliable, ^who, 1, %Session.SessionStart{profile: wire_profile} = start},
                   2000

    assert wire_profile.gravity == 1.62
    assert wire_profile.jump_speed == 8.5

    # Ready 后 projectile_targets 在无野怪运行时下正常返回玩家集合
    Player.time_probe(player, who, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(player, who, start.baseline_transaction_seq, start.collision_revision)
    tick(scene, clock)

    assert {:ok, targets} = Scene.projectile_targets(scene)
    assert length(targets) == 1

    # body_mode: :invulnerable 拒绝真实伤害作用且忽略接触热
    assert {:error, :invulnerable} =
             GenServer.call(
               player,
               {:receive_effect,
                %{
                  key: :test_hit_1,
                  target: %{id: 101, identity: who, life_generation: 1},
                  actor: %{cid: 202},
                  impact: %{energy_j: 5_000.0, contact_kind: :blunt}
                }}
             )

    send(
      player,
      {:body_heat,
       %{seq: 1, q_j: 99_999.0, tissue_j: 99_999.0, max_contact_k: 900.0, sole_k: 900.0, immersed: 1.0}}
    )

    assert :sys.get_state(player).body_exchange_j == 0.0

    # 离场同样零数据库访问
    assert :ok = Scene.leave(scene, who)
  end

  test "body_mode: :simple_hp 跳过环境热衰并完整执行死亡通知与复活状态发布" do
    source = start_supervised!({TestSource, floor_snapshot()})
    clock = :atomics.new(1, signed: true)

    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_simple_hp", %{
        modules: %{
          thermal: false,
          liquid: false,
          circuit: false,
          magic: false,
          mobs: false,
          weather: false,
          economy: false,
          sovereignty: false,
          body_mode: :simple_hp
        }
      })

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 2,
           scene_epoch: 1,
           world_ref: source,
           world_api: TestSource,
           config: scene_config(),
           clock: {TestClock, clock},
           world_profile: profile
         ]}
      )

    await(fn -> Scene.observe(scene).initialized end)
    who = %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 1}

    {:ok, player} =
      Scene.join(
        scene,
        who,
        %{id: 202, kind: "player", profile: %{MmoContracts.Relation.blank() | name: "简化血条甲"}},
        self()
      )

    await(fn -> Scene.observe(scene).queue_length > 0 end)
    tick(scene, clock)
    assert_receive {:mmo_reliable, ^who, 1, %Session.SessionStart{} = start}, 2000

    Player.time_probe(player, who, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(player, who, start.baseline_transaction_seq, start.collision_revision)
    tick(scene, clock)

    # 模拟致死状态：首拍触发 died（发布死亡态 + 重定位），次拍触发 revive（恢复存活并更新 body_sent 与代次）
    gen_before = :sys.get_state(player).life_generation
    :sys.replace_state(player, fn s -> %{s | body: %{s.body | status: :dead}} end)

    send(player, :body_tick)
    after_death = :sys.get_state(player)
    assert after_death.death_notified == true
    assert after_death.body_sent != nil

    send(player, :body_tick)
    after_revive = :sys.get_state(player)
    assert after_revive.death_notified == false
    assert after_revive.body.status == :alive
    assert after_revive.life_generation > gen_before
    assert :ok = Scene.leave(scene, who)
  end
end
