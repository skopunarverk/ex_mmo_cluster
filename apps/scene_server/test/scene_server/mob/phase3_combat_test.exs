defmodule SceneServer.Mob.Phase3CombatTest do
  use ExUnit.Case, async: true

  alias SceneServer.Mob.{Field, LootRoll, Runtime, Species, Territories}

  defp open_env(overrides \\ %{}) do
    Map.merge(
      %{
        air_k: 293.15,
        wind_mps: 0.0,
        visibility: 1.0,
        occluded_fn: fn _, _ -> false end,
        grid_fn: fn _, _ ->
          for x <- -20..20, y <- 0..3, z <- -20..20, into: %{} do
            {{x, y, z}, if(y == 0, do: :solid, else: :open)}
          end
        end,
        max_nodes: 256,
        revision: 1,
        heat_sources: []
      },
      overrides
    )
  end

  defp runtime_opts(replication, mob_env_overrides \\ %{}) do
    mob_env =
      Map.merge(
        %{
          occluded_fn: fn _, _ -> false end,
          grid_fn: fn _, _ ->
            for x <- -20..20, y <- 0..3, z <- -20..20, into: %{} do
              {{x, y, z}, if(y == 0, do: :solid, else: :open)}
            end
          end,
          ground_fn: fn {x, _, z}, _ -> {:ok, {x, 1.0, z}} end,
          protected_fn: fn _ -> false end,
          zone_fn: fn _, _ -> %{security_tier: :wild} end
        },
        mob_env_overrides
      )

    %{
      scene_id: 1,
      scene_epoch: 1,
      world_api: nil,
      world_ref: nil,
      replication: replication,
      mob_env: mob_env
    }
  end

  defp hit_effect(key, pos, seq \\ 1, impact_j \\ 120.0) do
    %{
      effect_id: {:test_hit, seq},
      life_generation: 1,
      kind: :impact,
      impact_j: impact_j,
      contact_kind: :blunt,
      part: :torso,
      source_key: key,
      source_pos: pos,
      controller: :player
    }
  end

  describe "P3-A: Scene -> Mob 真实 casting? 与 noise_level 投影" do
    test "Runtime.scene_tick 保留玩家真实 noise_level，背对野怪奔跑可被听觉感知，静止零噪声不触发" do
      {:ok, rep} = SceneServer.Movement.Replication.start_link(sink: fn _, _ -> :ok end)
      {:ok, rt} = Runtime.start(runtime_opts(rep))

      on_exit(fn ->
        try do
          if Process.alive?(rt), do: GenServer.stop(rt)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(rep), do: GenServer.stop(rep)
        catch
          :exit, _ -> :ok
        end
      end)

      # 狼面朝 +X (yaw = 0)，玩家在背后 (-6, 1, 0) 看不见，只能靠听觉。
      {:ok, wolf_id} = Runtime.spawn(rt, :wolf, {0.0, 1.0, 0.0}, yaw: 0.0)

      quiet_player = %{
        key: {101, 1, 1},
        controller: "player",
        alive: true,
        player_pid: self(),
        pos: {-6.0, 1.0, 0.0},
        casting?: false,
        noise_level: 0.0
      }

      for i <- 1..10 do
        GenServer.cast(
          rt,
          {:scene_tick, i * 6, i * 100, 1, [quiet_player], :local, div(i * 6 * 1_000_000, 60)}
        )

        assert_receive {:mob_tick_done, ^rt}, 1_000
      end

      assert {:ok, %{state: :idle}} = Runtime.observe_mob(rt, wolf_id)

      # 玩家在背后高速奔跑 (noise_level: 1.0)：听觉应将狼拉入 alert 或 combat
      running_player = %{quiet_player | noise_level: 1.0}

      for i <- 11..30 do
        GenServer.cast(
          rt,
          {:scene_tick, i * 6, i * 100, 1, [running_player], :local, div(i * 6 * 1_000_000, 60)}
        )

        assert_receive {:mob_tick_done, ^rt}, 1_000
      end

      assert {:ok, obs} = Runtime.observe_mob(rt, wolf_id)
      assert obs.state in [:alert, :combat]
    end

    test "秘术师仅在目标可见且真实施法(casting?: true)时选用 interrupt_cast，隔墙不读心" do
      field = Field.new(species_catalog: Species.all())

      {:ok, field, mage_id} =
        Field.spawn(field, :arcanist, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      key = {201, 1, 1}
      pos = {10.0, 1.0, 0.0}
      {:ok, field, _} = Field.apply_effect(field, mage_id, hit_effect(key, pos), 100)

      p_idle = %{key: key, pos: pos, hostile?: true, noise_level: 0.0, casting?: false}
      {field1, _} = Field.step(field, [p_idle], open_env(), 200, 0.1)
      refute field1.mobs[mage_id].attack[:name] == :interrupt_cast

      p_cast = %{p_idle | casting?: true}

      {field_occ, _} =
        Field.step(field, [p_cast], open_env(%{occluded_fn: fn _, _ -> true end}), 200, 0.1)

      refute field_occ.mobs[mage_id].attack[:name] == :interrupt_cast

      {field_int, _} = Field.step(field, [p_cast], open_env(), 200, 0.1)
      assert field_int.mobs[mage_id].attack.phase == :windup
      assert field_int.mobs[mage_id].attack.name == :interrupt_cast
    end

    test "Player.project_mob_sense 正确由动作态与速度投影" do
      assert SceneServer.Movement.Player.project_mob_sense(%{
               action: %{kind: :spell, phase: :windup},
               state: %{velocity: {0.0, 0.0, 0.0}}
             }) == %{casting?: true, noise_level: 0.35}

      sense_sprint =
        SceneServer.Movement.Player.project_mob_sense(%{
          action: nil,
          state: %{velocity: {6.0, 0.0, 0.0}}
        })

      assert sense_sprint.casting? == false
      assert_in_delta sense_sprint.noise_level, 1.0, 1.0e-6

      assert SceneServer.Movement.Player.project_mob_sense(%{
               action: nil,
               state: %{velocity: {0.0, 0.0, 0.0}}
             }) == %{casting?: false, noise_level: 0.0}
    end
  end

  describe "P3-B: 野猪真实位移冲锋、撞墙 1.2s 硬直与 wild_impact 破墙" do
    test "野猪开阔地冲锋释放时真实位移逼近目标，不再原地 10m 隔空打人" do
      field = Field.new(species_catalog: Species.all())

      {:ok, field, boar_id} =
        Field.spawn(field, :boar, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      key = {301, 1, 1}
      pos = {7.0, 1.0, 0.0}
      {:ok, field, _} = Field.apply_effect(field, boar_id, hit_effect(key, pos), 100)
      player = %{key: key, pos: pos, hostile?: true, noise_level: 0.0, casting?: false}

      # 起手进入 charge 前摇 (600ms)
      {field, _} = Field.step(field, [player], open_env(), 200, 0.1)
      assert field.mobs[boar_id].attack.phase == :windup
      assert field.mobs[boar_id].attack.name == :charge

      # 到期释放 (200 + 600 = 800ms)
      {field, events} = Field.step(field, [player], open_env(), 800, 0.1)
      {land_x, _, _} = field.mobs[boar_id].pos

      # 真实向前冲刺至少 5m，停在目标身前接触位，且释放事件使用近身接触射程（不再是 10.5m）
      assert land_x >= 5.5

      assert {:mob_attack_release, ^boar_id, _, release_spec, ^key, {rx, _, _}, _} =
               Enum.find(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))

      assert rx >= 5.5
      assert release_spec.range_m <= 3.0
    end

    test "野猪冲锋中途撞上实心墙：在墙前截停、不向墙后投递命中、触发 wild_impact 与 1.2s 硬直破绽" do
      field = Field.new(species_catalog: Species.all())

      {:ok, field, boar_id} =
        Field.spawn(field, :boar, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      key = {302, 1, 1}
      pos = {7.0, 1.0, 0.0}
      {:ok, field, _} = Field.apply_effect(field, boar_id, hit_effect(key, pos), 100)
      player = %{key: key, pos: pos, hostile?: true, noise_level: 0.0, casting?: false}

      # 起手前摇时开阔
      {field, _} = Field.step(field, [player], open_env(), 200, 0.1)
      assert field.mobs[boar_id].attack.name == :charge

      # 释放瞬间玩家在 x=4 处立了一堵石墙 (cell {4, 1, 0} 为 :solid)
      wall_env =
        open_env(%{
          grid_fn: fn _, _ ->
            for x <- -20..20, y <- 0..3, z <- -20..20, into: %{} do
              solid? = y == 0 or (x == 4 and y in 1..2 and z in -1..1)
              {{x, y, z}, if(solid?, do: :solid, else: :open)}
            end
          end
        })

      {field, events} = Field.step(field, [player], wall_env, 800, 0.1)
      {stop_x, _, _} = field.mobs[boar_id].pos

      # 停在墙前 (x < 4.0)，绝不穿墙
      assert stop_x > 2.0 and stop_x < 4.0
      refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))

      assert Enum.any?(events, fn
               {:mob_wall_impact, ^boar_id, {4, 1, 0}, _spec} -> true
               _ -> false
             end)

      assert Enum.any?(events, fn
               {:mob_wall_stagger, ^boar_id, {4, 1, 0}} -> true
               _ -> false
             end)

      # 1.2s (1200ms) 撞墙破绽后摇：800 + 1200 = 2000ms
      assert field.mobs[boar_id].attack.phase == :recovery
      assert field.mobs[boar_id].attack.due_ms == 2000
    end

    test "Runtime 在野猪冲锋撞墙时通过 wild_impact_fn 投递权威破坏请求" do
      test_pid = self()
      {:ok, rep} = SceneServer.Movement.Replication.start_link(sink: fn _, _ -> :ok end)

      wall_grid = fn _, _ ->
        for x <- -20..20, y <- 0..3, z <- -20..20, into: %{} do
          solid? = y == 0 or (x == 4 and y in 1..2 and z in -1..1)
          {{x, y, z}, if(solid?, do: :solid, else: :open)}
        end
      end

      {:ok, rt} =
        Runtime.start(
          runtime_opts(rep, %{
            wild_impact_fn: fn mob_id, cell, spec ->
              send(test_pid, {:wild_impact_called, mob_id, cell, spec})
              :ok
            end
          })
        )

      on_exit(fn ->
        try do
          if Process.alive?(rt), do: GenServer.stop(rt)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(rep), do: GenServer.stop(rep)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, boar_id} = Runtime.spawn(rt, :boar, {0.0, 1.0, 0.0}, yaw: 0.0)
      key = {303, 1, 1}

      player = %{
        key: key,
        controller: "player",
        alive: true,
        player_pid: self(),
        pos: {7.0, 1.0, 0.0},
        casting?: false,
        noise_level: 0.0
      }

      :ok = Runtime.taunt(rt, boar_id, key, player.pos, 5_000)

      # 1) 起手前摇（开阔路径）
      GenServer.cast(rt, {:scene_tick, 6, 100, 1, [player], :local, div(6 * 1_000_000, 60)})
      assert_receive {:mob_tick_done, ^rt}, 1_000
      assert {:ok, %{attack: %{phase: :windup, name: :charge}}} = Runtime.observe_mob(rt, boar_id)

      # 2) 在释放拍前插入 x=4 的实心墙，触发撞墙 wild_impact_fn
      :sys.replace_state(rt, fn s -> put_in(s.env.grid_fn, wall_grid) end)
      GenServer.cast(rt, {:scene_tick, 42, 700, 2, [player], :local, div(42 * 1_000_000, 60)})
      assert_receive {:mob_tick_done, ^rt}, 1_000

      assert_receive {:wild_impact_called, ^boar_id, {4, 1, 0},
                      %{energy_j: 1100.0, contact_kind: :blunt}},
                     1_000
    end
  end

  describe "P3-C: 狼群 350ms 错峰侧绕与幼龙有限热通路吐息" do
    test "七匹狼围攻单目标：最多占 6 个近战槽，且任意两匹狼的近战起手间隔 >= 350ms" do
      field = Field.new(species_catalog: Species.all())
      key = {401, 1, 1}
      target_pos = {0.0, 1.0, 0.0}

      {field, wolf_ids} =
        Enum.reduce(1..7, {field, []}, fn i, {acc, ids} ->
          angle = 2 * :math.pi() * i / 7
          pos = {1.5 * :math.cos(angle), 1.0, 1.5 * :math.sin(angle)}

          {:ok, acc, id} =
            Field.spawn(acc, :wolf, pos,
              protected_fn: fn _ -> false end,
              yaw: 0.0,
              now_ms: 0,
              pack_id: :pack_alpha
            )

          {:ok, acc, _} = Field.apply_effect(acc, id, hit_effect(key, target_pos, i), 50)
          {acc, [id | ids]}
        end)

      player = %{key: key, pos: target_pos, hostile?: true, noise_level: 0.0, casting?: false}

      # 连续推进 5 拍 (100, 200, 300, 400, 500ms) 记录每拍新进入 windup 的狼
      {final_field, starts} =
        Enum.reduce([100, 200, 300, 400, 500], {field, []}, fn now, {acc, log} ->
          {next, events} = Field.step(acc, [player], open_env(), now, 0.1)

          cues =
            for {:mob_action_cue, id, _, _, _, 1, _} <- events do
              {now, id}
            end

          {next, log ++ cues}
        end)

      # 七狼永不超六槽
      occupied_slots =
        wolf_ids
        |> Enum.map(&final_field.mobs[&1].slot_index)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      assert length(occupied_slots) <= 6

      # 每次新起手之间至少间隔 350ms（单拍最多 1 匹起手，且相邻两次起手差 >= 350ms）
      assert length(starts) >= 2
      times = Enum.map(starts, &elem(&1, 0))
      assert times == Enum.uniq(times)

      for [t1, t2] <- Enum.chunk_every(times, 2, 1, :discard) do
        assert t2 - t1 >= 350
      end
    end

    test "幼龙(draco)正常温度可喷吐 fire_breath；遭遇冷阱(<=268.15K)时热通路断供，禁用吐息转物理招式" do
      pack =
        Territories.load_file!(
          Path.expand("../../../../../deploy/mobs/qinglan/territories.json", __DIR__)
        )

      catalog = Territories.species_catalog(pack)
      field = Field.new(species_catalog: catalog)

      {:ok, field, drake_id} =
        Field.spawn(field, "ember_drake", {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      key = {402, 1, 1}
      pos = {14.0, 1.0, 0.0}
      {:ok, field, _} = Field.apply_effect(field, drake_id, hit_effect(key, pos), 100)
      player = %{key: key, pos: pos, hostile?: true, noise_level: 0.0, casting?: false}

      # 1. 常温 293.15K：14m 处可喷吐 fire_breath
      {field_warm, _} = Field.step(field, [player], open_env(%{air_k: 293.15}), 200, 0.1)
      assert field_warm.mobs[drake_id].attack.phase == :windup
      assert field_warm.mobs[drake_id].attack.name == "fire_breath"

      # 2. 冷阱降温至 260.0K (<= 268.15K)：热通路被截断，禁止 fire_breath
      {field_cold, _} = Field.step(field, [player], open_env(%{air_k: 260.0}), 200, 0.1)
      refute field_cold.mobs[drake_id].attack[:name] == "fire_breath"
    end
  end

  describe "P3-D: 队友促愈治疗威胁与 LootRoll 幂等重连" do
    test "Runtime.apply_heal_event 将有效救援治疗威胁转给施救队友并翻转仇恨" do
      {:ok, rep} = SceneServer.Movement.Replication.start_link(sink: fn _, _ -> :ok end)
      {:ok, rt} = Runtime.start(runtime_opts(rep))

      on_exit(fn ->
        try do
          if Process.alive?(rt), do: GenServer.stop(rt)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(rep), do: GenServer.stop(rep)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, wolf_id} = Runtime.spawn(rt, :wolf, {0.0, 1.0, 0.0}, yaw: 0.0)
      tank_key = {501, 1, 1}
      healer_key = {502, 1, 1}

      tank = %{
        key: tank_key,
        controller: "player",
        alive: true,
        player_pid: self(),
        pos: {2.0, 1.0, 0.0},
        casting?: false,
        noise_level: 0.0
      }

      healer = %{
        key: healer_key,
        controller: "player",
        alive: true,
        player_pid: self(),
        pos: {6.0, 1.0, 0.0},
        casting?: false,
        noise_level: 0.0
      }

      # 坦克先轻嘲拉怪（锁定 100ms），建立初始仇恨
      :ok = Runtime.taunt(rt, wolf_id, tank_key, tank.pos, 100)
      GenServer.cast(rt, {:scene_tick, 6, 100, 1, [tank, healer], :local, div(6 * 1_000_000, 60)})
      assert_receive {:mob_tick_done, ^rt}, 1_000
      assert {:ok, %{current_target: ^tank_key}} = Runtime.observe_mob(rt, wolf_id)

      # 队友对坦克施放高额有效救援促愈：治疗威胁立刻登顶，越过切换滞回窗后狼转向队友
      :ok = Runtime.apply_heal_event(rt, healer_key, tank_key, 200.0, healer.pos)

      GenServer.cast(
        rt,
        {:scene_tick, 240, 4_000, 1, [tank, healer], :local, div(240 * 1_000_000, 60)}
      )

      assert_receive {:mob_tick_done, ^rt}, 1_000

      assert {:ok, %{current_target: ^healer_key, threat_top: [{^healer_key, _} | _]}} =
               Runtime.observe_mob(rt, wolf_id)
    end

    test "LootRoll 队友同票重放幂等、改票被拒，且重连后同一 roll_id 结算获奖人严格稳定" do
      item = %{
        roll_id: "roll-scene1-77",
        mob_id: 77,
        species_id: :boar,
        material_id: 16,
        units: 1,
        rarity: :rare,
        eligible_cids: [10, 20],
        created_at_ms: 1000
      }

      {:ok, state} = LootRoll.open(%{}, item, 30_000)
      {:ok, state, :voted} = LootRoll.vote(state, "roll-scene1-77", 10, :need)
      # 同票重放幂等
      assert {:ok, ^state, :already_voted} = LootRoll.vote(state, "roll-scene1-77", 10, :need)
      # 换票被拒
      assert {:error, :already_voted} = LootRoll.vote(state, "roll-scene1-77", 10, :greed)
      # 末票结算
      {:settled, empty, result1} = LootRoll.vote(state, "roll-scene1-77", 20, :need)
      assert empty == %{}

      # 重放同一会话（模拟重连恢复结算），获奖人完全一致
      {:ok, state2} = LootRoll.open(%{}, item, 30_000)
      {:ok, state2, :voted} = LootRoll.vote(state2, "roll-scene1-77", 20, :need)
      {:settled, %{}, result2} = LootRoll.vote(state2, "roll-scene1-77", 10, :need)
      assert result1.winner_cid == result2.winner_cid
      assert result1.rolls == result2.rolls
    end
  end

  describe "自然待机漫游与近距存在感" do
    test "开启 idle_wander_radius_m 后野怪在待机态绕巢点自然慢走，而非原地焊死" do
      field = Field.new(species_catalog: Species.all(), idle_wander_radius_m: 4.0)

      {:ok, field, boar_id} =
        Field.spawn(field, :boar, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      # 远端观察者维持 active LOD（在视野/听觉之外），推进 2.5s 验证野怪自然漫游起步
      far_observer = %{
        key: {701, 1, 1},
        pos: {30.0, 1.0, 0.0},
        hostile?: false,
        noise_level: 0.0,
        casting?: false
      }

      {final, _} =
        Enum.reduce(1..25, {field, []}, fn i, {acc, _} ->
          Field.step(acc, [far_observer], open_env(), i * 100, 0.1)
        end)

      m = final.mobs[boar_id]
      assert m.state == :idle
      assert m.pos != {0.0, 1.0, 0.0}
      {x, _, z} = m.pos
      assert :math.sqrt(x * x + z * z) <= 4.5
    end

    test "玩家靠近 3.5m 内无遮挡时，即使背对且静止也能触发近距存在感警觉" do
      field = Field.new(species_catalog: Species.all())

      {:ok, field, wolf_id} =
        Field.spawn(field, :wolf, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      close_behind = %{
        key: {702, 1, 1},
        pos: {-3.0, 1.0, 0.0},
        hostile?: true,
        noise_level: 0.0,
        casting?: false
      }

      {final, _} =
        Enum.reduce(1..30, {field, []}, fn i, {acc, _} ->
          Field.step(acc, [close_behind], open_env(), i * 100, 0.1)
        end)

      assert final.mobs[wolf_id].state in [:alert, :combat]
    end

    test "Attack.resolve_lunge 在 1m 坡地台阶上平滑上阶，仅遇 2m 实心高墙才撞墙截停" do
      # x >= 3 抬升 1m 台阶（y=1 实心，y=2..4 空气）
      step_grid =
        for x <- 0..8, y <- 0..5, z <- -1..1, into: %{} do
          solid? = y == 0 or (x >= 3 and y == 1)
          {{x, y, z}, if(solid?, do: :solid, else: :open)}
        end

      assert {:clear, {lx, ly, _}} =
               SceneServer.Mob.Attack.resolve_lunge({0.5, 1.0, 0.5}, 0.0, 5.0, step_grid, 1)

      assert_in_delta lx, 5.5, 0.01
      assert_in_delta ly, 2.0, 0.01

      # 同一地形若在 x=4 竖起 2m 墙（y=2 亦实心），在墙前截停
      wall_grid = Map.put(step_grid, {4, 2, 0}, :solid) |> Map.put({4, 3, 0}, :solid)

      assert {:wall, {sx, sy, _}, {4, 2, 0}} =
               SceneServer.Mob.Attack.resolve_lunge({0.5, 1.0, 0.5}, 0.0, 5.0, wall_grid, 1)

      assert sx >= 3.0 and sx < 4.0
      assert_in_delta sy, 2.0, 0.01
    end

    test "Attack.resolve_lunge 下坡跨越 2m 落差时正确落地，按步高阈值决定能否上阶，遇悬崖虚空停在崖边不误报撞墙" do
      # x < 3 地面 y=3（y<=2 实心）；x in 3..6 地面 y=1（2m 落差，y==0 实心）；x >= 7 为悬崖虚空（无地面）
      drop_grid =
        for x <- 0..8, y <- 0..6, z <- -1..1, into: %{} do
          solid? = (x < 3 and y <= 2) or (x in 3..6 and y == 0)
          {{x, y, z}, if(solid?, do: :solid, else: :open)}
        end

      # 向下 2m 落差冲锋：应落地到 y=1.0 而非悬空保持 y=3.0
      assert {:clear, {lx, ly, _}} =
               SceneServer.Mob.Attack.resolve_lunge({0.5, 3.0, 0.5}, 0.0, 5.0, drop_grid, 1, 2)

      assert_in_delta lx, 5.5, 0.01
      assert_in_delta ly, 1.0, 0.01

      # 冲向无地面悬崖（x >= 7 全空气）：安全停在崖边 x < 7.0，不触发撞墙
      assert {:clear, {cx, cy, _}} =
               SceneServer.Mob.Attack.resolve_lunge({4.5, 1.0, 0.5}, 0.0, 4.0, drop_grid, 1, 2)

      assert cx >= 6.0 and cx < 7.0
      assert_in_delta cy, 1.0, 0.01

      # 反向面对 2m 台阶（从 x=4, y=1 向 -X 冲上 x<=2, y=3）：step_height=1 撞墙，step_height=2 自动上去
      assert {:wall, {wx, wy, _}, {2, 1, 0}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {4.5, 1.0, 0.5},
                 :math.pi(),
                 3.0,
                 drop_grid,
                 1,
                 2
               )

      assert wx >= 3.0 and wx < 4.0
      assert_in_delta wy, 1.0, 0.01

      assert {:clear, {ux, uy, _}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {4.5, 1.0, 0.5},
                 :math.pi(),
                 3.0,
                 drop_grid,
                 2,
                 2
               )

      assert_in_delta ux, 1.5, 0.01
      assert_in_delta uy, 3.0, 0.01

      # 对角线 45° 遇 L 型实心墙角（{1,1..2,0} 与 {0,1..2,1} 皆为实心）必须撞墙截停，禁止斜穿墙角
      corner_grid =
        for x <- 0..3, y <- 0..4, z <- 0..3, into: %{} do
          solid? = y == 0 or (y in 1..2 and ((x == 1 and z == 0) or (x == 0 and z == 1)))
          {{x, y, z}, if(solid?, do: :solid, else: :open)}
        end

      assert {:wall, {kx, ky, kz}, hit_cell} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {0.5, 1.0, 0.5},
                 :math.pi() / 4,
                 2.0,
                 corner_grid,
                 1,
                 2
               )

      assert kx < 1.0 and kz < 1.0
      assert_in_delta ky, 1.0, 0.01
      assert hit_cell in [{1, 1, 0}, {0, 1, 1}]
    end

    test "突进释放时若网格查询不可用，显式取消本次攻击而不原地空放" do
      field = Field.new(species_catalog: Species.all())

      {:ok, field, boar_id} =
        Field.spawn(field, :boar, {0.0, 1.0, 0.0},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      key = {309, 1, 1}
      pos = {7.0, 1.0, 0.0}
      {:ok, field, _} = Field.apply_effect(field, boar_id, hit_effect(key, pos), 100)
      player = %{key: key, pos: pos, hostile?: true, noise_level: 0.0, casting?: false}

      {field, _} = Field.step(field, [player], open_env(), 200, 0.1)
      assert field.mobs[boar_id].attack.phase == :windup
      assert field.mobs[boar_id].attack.name == :charge

      # 释放拍网格不可用：显式取消，不发 mob_attack_release、不进冷却
      broken_env = open_env(%{revision: 2, grid_fn: fn _, _ -> {:unavailable, :timeout} end})
      {field_after, events} = Field.step(field, [player], broken_env, 800, 0.1)

      refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))
      assert {:mob_attack_cancelled, boar_id, 1, :grid_unavailable} in events
      assert field_after.mobs[boar_id].attack.phase == :idle
      assert field_after.mobs[boar_id].pos == {0.0, 1.0, 0.0}
    end

    test "1m 起伏地形上，待机漫游、受惊逃跑与近战侧槽均自动上下单格台阶而不被目标层锁死" do
      # 巢点附近做成 1m 阶梯地形：原点 {0, 1, 0} 周围外圈抬升 1 格到 y=2
      ring_step_grid = fn {x, y, z} ->
        floor_y = if abs(x) <= 1 and abs(z) <= 1, do: 0, else: 1
        if y <= floor_y, do: :solid, else: :open
      end

      step_env = open_env(%{grid_fn: ring_step_grid})

      # 1) 待机漫游：巢点在 y=1，外圈全在 y=2，野猪应能迈上 y=2 并正常判定到达（不会永久卡在漫游态）
      wander_field = Field.new(species_catalog: Species.all(), idle_wander_radius_m: 4.0)

      {:ok, wander_field, boar_id} =
        Field.spawn(wander_field, :boar, {0.5, 1.0, 0.5},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      far_observer = %{
        key: {703, 1, 1},
        pos: {25.0, 2.0, 0.5},
        hostile?: false,
        noise_level: 0.0,
        casting?: false
      }

      {after_wander, climbed?, paused_on_step?} =
        Enum.reduce(1..60, {wander_field, false, false}, fn i, {acc, seen, paused} ->
          {next, _} = Field.step(acc, [far_observer], step_env, i * 100, 0.1)
          m = next.mobs[boar_id]
          {_, y, _} = m.pos
          seen = seen or y >= 2.0
          paused = paused or (y >= 2.0 and m.wander_goal == nil)
          {next, seen, paused}
        end)

      assert climbed?
      assert paused_on_step?
      assert after_wander.mobs[boar_id].state == :idle

      # 2) 受惊逃跑：鹿站在 {0.5, 1.0, 0.5}，玩家在 {-2.0, 2.0, 0.5} 方向，逃跑方向（+X）抬升 1 格到 y=2
      flee_field = Field.new(species_catalog: Species.all())

      {:ok, flee_field, deer_id} =
        Field.spawn(flee_field, :deer, {0.5, 1.0, 0.5},
          protected_fn: fn _ -> false end,
          yaw: 0.0,
          now_ms: 0
        )

      threat_player = %{
        key: {704, 1, 1},
        pos: {-2.0, 2.0, 0.5},
        hostile?: true,
        noise_level: 1.0,
        casting?: false
      }

      {:ok, flee_field, _} =
        Field.apply_effect(flee_field, deer_id, hit_effect({704, 1, 1}, {-2.0, 2.0, 0.5}), 50)

      after_flee =
        Enum.reduce(1..15, flee_field, fn i, acc ->
          {next, _} = Field.step(acc, [threat_player], step_env, i * 100, 0.1)
          next
        end)

      {fx, fy, _} = after_flee.mobs[deer_id].pos
      assert fx > 2.0
      assert_in_delta fy, 2.0, 0.01

      # 3) 近战侧槽（禁用 gap_closer，排除扑击旁路）：玩家在 {0.5, 1.0, 0.5}，其 2m 侧槽落在 y=2 台阶上
      # 野猪 melee_reach=2.2 < sqrt(2^2 + 1^2)=2.236：应先经 :flank_slot 逼近侧槽，随后进入 :approach 下阶贴近并近战出招，不发生侧槽↔接近死循环
      melee_boar = %{
        Species.fetch!(:boar)
        | attacks: Map.take(Species.fetch!(:boar).attacks, [:melee_attack])
      }

      flank_field = Field.new(species_catalog: Map.put(Species.all(), :boar, melee_boar))

      {:ok, flank_field, boar_flank_id} =
        Field.spawn(flank_field, :boar, {4.5, 2.0, 0.5},
          protected_fn: fn _ -> false end,
          yaw: :math.pi(),
          now_ms: 0
        )

      target_player = %{
        key: {705, 1, 1},
        pos: {0.5, 1.0, 0.5},
        hostile?: true,
        noise_level: 0.0,
        casting?: false
      }

      {:ok, flank_field, _} =
        Field.apply_effect(
          flank_field,
          boar_flank_id,
          hit_effect({705, 1, 1}, {0.5, 1.0, 0.5}),
          50
        )

      {after_flank, saw_flank?, attacked?} =
        Enum.reduce(1..30, {flank_field, false, false}, fn i, {acc, flanked?, hit?} ->
          {next, events} = Field.step(acc, [target_player], step_env, i * 100, 0.1)
          m = next.mobs[boar_flank_id]
          cued? = Enum.any?(events, &match?({:mob_action_cue, ^boar_flank_id, _, _, _, 1, _}, &1))
          {next, flanked? or m.last_action == :flank_slot, hit? or cued?}
        end)

      assert saw_flank?
      assert attacked?
      assert after_flank.mobs[boar_flank_id].unreachable == nil
    end

    test "2m 悬崖带侧边楼梯时，纯近战野怪不震荡，直接绕楼梯上高台并近战命中" do
      # x <= 1 且 z <= 2 为 y=3 高台；x >= 2 为 y=1 平地；z == 3 是从 x=3(y=1) -> x=2(y=2) -> x=1(y=3) 的外绕阶梯
      cliff_stairs = fn
        {x, y, z} when x in -1..6 and z in -1..5 and y in -1..7 ->
          floor_y =
            cond do
              x <= 1 and z <= 2 -> 3
              z == 3 and x <= 1 -> 3
              z == 3 and x == 2 -> 2
              true -> 1
            end

          if y < floor_y, do: :solid, else: :open

        _ ->
          nil
      end

      stairs_env = open_env(%{grid_fn: cliff_stairs, max_nodes: 256})

      melee_boar = %{
        Species.fetch!(:boar)
        | attacks: Map.take(Species.fetch!(:boar).attacks, [:melee_attack])
      }

      field = Field.new(species_catalog: Map.put(Species.all(), :boar, melee_boar))

      {:ok, field, id} =
        Field.spawn(field, :boar, {4.5, 1.0, 0.5},
          protected_fn: fn _ -> false end,
          yaw: :math.pi(),
          now_ms: 0
        )

      high_player = %{
        key: {706, 1, 1},
        pos: {0.5, 3.0, 0.5},
        hostile?: true,
        noise_level: 0.0,
        casting?: false
      }

      {:ok, field, _} =
        Field.apply_effect(field, id, hit_effect({706, 1, 1}, {0.5, 3.0, 0.5}), 50)

      {after_climb, attacked?} =
        Enum.reduce(1..60, {field, false}, fn i, {acc, hit?} ->
          {next, events} = Field.step(acc, [high_player], stairs_env, i * 100, 0.1)
          cued? = Enum.any?(events, &match?({:mob_action_cue, ^id, _, _, _, 1, _}, &1))
          {next, hit? or cued?}
        end)

      {_, climbed_y, _} = after_climb.mobs[id].pos
      assert climbed_y >= 2.99
      assert attacked?
      assert after_climb.mobs[id].state == :combat
    end

    test "resolve_lunge：顶棚净空不足阻停、单侧通桥对角通过、不同身高门楣按 height 裁决" do
      # 1) 上 1 格台阶但起步列头顶 (0, 3, 0) 为实心（height=2 需要 y=3 净空）-> 撞墙停步
      headroom_blocked = fn
        {0, 3, 0} ->
          :solid

        {x, y, z} when x in 0..3 and z in -1..1 and y in 0..5 ->
          floor_y = if x >= 1, do: 2, else: 1
          if y < floor_y, do: :solid, else: :open

        _ ->
          nil
      end

      assert {:wall, {px, 1.0, _}, {1, 1, 0}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {0.5, 1.0, 0.5},
                 0.0,
                 2.0,
                 headroom_blocked,
                 1,
                 2
               )

      assert px < 1.0

      # 2) 对角步进：仅 (1, 0) 一侧为墙、(0, 1) 正交桥可通 -> 允许绕桥通过而非误判撞墙
      one_open_bridge = fn
        {1, y, 0} when y in 1..2 ->
          :solid

        {x, y, z} when x in 0..2 and z in 0..2 and y in 0..4 ->
          if y == 0, do: :solid, else: :open

        _ ->
          nil
      end

      assert {:clear, {dx, 1.0, dz}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {0.5, 1.0, 0.5},
                 :math.pi() / 4,
                 1.4,
                 one_open_bridge,
                 1,
                 2
               )

      assert dx > 1.2 and dz > 1.2

      # 3) 低门楣（y=2 实心）：height=1 可钻过，height=2 撞上门楣 {1, 2, 0}
      low_lintel = fn
        {1, 2, 0} ->
          :solid

        {x, y, z} when x in 0..3 and z in -1..1 and y in 0..4 ->
          if y == 0, do: :solid, else: :open

        _ ->
          nil
      end

      assert {:clear, {lx, 1.0, _}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {0.5, 1.0, 0.5},
                 0.0,
                 2.0,
                 low_lintel,
                 1,
                 1
               )

      assert lx > 2.0

      assert {:wall, {bx, 1.0, _}, {1, 2, 0}} =
               SceneServer.Mob.Attack.resolve_lunge(
                 {0.5, 1.0, 0.5},
                 0.0,
                 2.0,
                 low_lintel,
                 1,
                 2
               )

      assert bx < 1.0
    end

    test "Runtime.spawn 传入 resolve_ground: true 时按 ground_fn 贴地生成" do
      {:ok, rep} = SceneServer.Movement.Replication.start_link(sink: fn _, _ -> :ok end)

      {:ok, rt} =
        Runtime.start(
          runtime_opts(rep, %{
            ground_fn: fn {x, _, z}, _ -> {:ok, {x, 511.0, z}} end
          })
        )

      on_exit(fn ->
        try do
          if Process.alive?(rt), do: GenServer.stop(rt)
        catch
          :exit, _ -> :ok
        end

        try do
          if Process.alive?(rep), do: GenServer.stop(rep)
        catch
          :exit, _ -> :ok
        end
      end)

      # 传入悬空坐标 y=513.01，启用 resolve_ground: true 后落在地面 511.0
      {:ok, id} =
        Runtime.spawn(rt, :boar, {20.0, 513.01, 40.5}, yaw: 0.0, resolve_ground: true)

      assert {:ok, %{pos: {20.0, 511.0, 40.5}}} = Runtime.observe_mob(rt, id)
    end
  end
end
