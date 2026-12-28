Code.require_file("../../support/scene_fixture.exs", __DIR__)

defmodule SceneServer.Mob.SceneIntegrationTest do
  use ExUnit.Case, async: false
  import MmoTest.SceneFixture
  alias MmoTest.SceneFixture.{Clock, Source}
  alias SceneServer.Movement.{Scene, Player, Replication, ToolAction}
  alias SceneServer.Mob.{Runtime, Delivery, Species, Territories}
  alias SceneServer.Body.Snapshot
  alias MmoContracts.{Movement, Session}
  @moduletag :t0
  @moduletag capture_log: true

  # 只替代 World 目录、准备与裁决，调用实际 World wrapper 和范围几何。
  defmodule Tools do
    use GenServer
    def init(_), do: {:ok, nil}
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def handle_call({:page_request, _, {:protection_holder, _}}, _, state),
      do: {:reply, {:ok, nil}, state}

    def handle_call({:page_request, _, msg}, _, s), do: {:reply, reply(msg), s}
    def handle_cast({:release_preparation, _, _}, s), do: {:noreply, s}

    defp reply({:tool_definition, id}) do
      {:ok,
       %{
         "range_macro" => 10,
         "body_impact" => %{"energy_j" => id, "impulse_ns" => 2.0, "contact_kind" => "blunt"}
       }}
    end

    defp reply({:prepare, _}), do: {make_ref(), nil, nil, []}
    defp reply({:body_tool, _, _, distance}) when distance > 0 and distance < 10, do: {:ok, 1.0}

    defp reply({:prepare_intent, {:tool_intent, actor, %{granularity: 6}}}) do
      hits =
        for t <- actor.area_targets,
            t.permitted,
            VoxelRegion.World.AreaTool.body_in_range?(actor.position, 5.0, t),
            do: {t, :torso}

      {:area, 42, hits, 1.0}
    end
  end

  # 沿用同一平地基底，按 World 公开投影形状提供视线、保护和材料。
  defmodule ReadWorld do
    defdelegate canonical_snapshot_and_subscribe(pid, box, subscriber, ref, chunks), to: Source

    # 只替代材料账本，同角色同来源的重放复用原记录。
    def material_supply(pid, cid, key, materials) do
      [{^pid, observer}] = :ets.lookup(:mob_test_ledger, pid)
      send(observer, {:supply, cid, key, materials})
      :ets.insert_new(:mob_test_ledger, {{cid, key}, materials})
      {:ok, 1}
    end

    def protection_holder(_, {-2, _, _}), do: exit(:readonly_exit)

    def protection_holder(_, {-3, _, _}) do
      receive do
        :never -> :timeout
      end
    end

    def protection_holder(_, {x, _, _}), do: {:ok, if(x < 0, do: {:guild, 1})}
    def sight_snapshot(_, _, [_]), do: %{hits: [nil]}

    def material_snapshot(_, [], cells) do
      rows =
        for {_, y, _} = cell <- cells,
            do: %{material: if(y == 0, do: 1, else: 0), refined: false, cell: Tuple.to_list(cell)}

      %{probe_occupancy: rows}
    end
  end

  defmodule FaultWorld do
    defdelegate canonical_snapshot_and_subscribe(pid, box, subscriber, ref, chunks), to: Source
    defdelegate protection_holder(pid, cell), to: ReadWorld
    def sight_snapshot(_, _, _), do: {:error, {:page_load_failed, :readonly_check}}
  end

  defmodule Hills do
    defdelegate canonical_snapshot_and_subscribe(pid, box, subscriber, ref, chunks), to: Source
    defdelegate protection_holder(pid, cell), to: ReadWorld
    defdelegate sight_snapshot(pid, origin, rays), to: ReadWorld

    def material_snapshot(_, [], cells) do
      rows =
        for {x, y, _} = cell <- cells do
          %{
            material: if(y < rem(x, 4) + 1, do: 1, else: 0),
            refined: false,
            cell: Tuple.to_list(cell)
          }
        end

      %{probe_occupancy: rows}
    end
  end

  # 只替代跨应用的队籍查询，在线身份和脚点仍由真实 Scene 提供。
  defmodule Party do
    def party_of(observer, 20) when is_pid(observer) do
      send(observer, {:party_lookup_started, self(), Process.get(:"$callers")})

      receive do
        :resume -> :none
      end
    end

    def party_of(:offline, 20), do: {:error, :party_unavailable}
    def party_of(:team, 20), do: {:ok, %{members: Enum.map([20, 21, 22, 23, 24], &%{cid: &1})}}
  end

  @rare %{material_id: 23, min_units: 12288, max_units: 12288, chance: 1.0, rarity: "rare"}
  @loot_table %{
    currency: %{min: 42, max: 42, chance: 1.0},
    materials: [%{material_id: 17, min_units: 3, max_units: 3, chance: 1.0}]
  }

  setup tags do
    base = start_scene(tags)
    # 扩展夹具的合法行走域，在 86 m 处铺设远处玩家的落脚块。
    base =
      if tags[:far_member] do
        ref = make_ref()
        :ok = Source.canonical_snapshot_and_subscribe(base.source, nil, self(), ref, [])
        assert_receive {:canonical_snapshot, ^ref, snapshot}
        floor = %{hd(snapshot.chunks) | coord: {5, 0, 0}, origin_m: {80, 0, 0}}

        snapshot = %{
          snapshot
          | chunks: snapshot.chunks ++ [floor],
            l0_max_exclusive: {4, 1, 1},
            regions: for(x <- -1..3, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
        }

        source = start_supervised!({Source, snapshot}, id: :wide_world)

        %{
          base
          | source: source,
            config: %{
              base.config
              | "l0_max_exclusive" => [4, 1, 1],
                "travel_max_exclusive_m" => [95.0, 30.0, 30.0]
            }
        }
      else
        base
      end

    # 由正式快照入口开启玩家的 1 Hz 身体积分。场地替身不额外注入接触热。
    base =
      if tags[:climate] do
        ref = make_ref()
        :ok = Source.canonical_snapshot_and_subscribe(base.source, nil, self(), ref, [])
        assert_receive {:canonical_snapshot, ^ref, snapshot}

        context = %{
          hp_enabled: false,
          thermal_enabled: true,
          ambient_kelvin: 293.15,
          digest: <<0::256>>
        }

        source =
          start_supervised!({Source, Map.put(snapshot, :property_context, context)},
            id: :thermal_world
          )

        %{base | source: source}
      else
        base
      end

    clock = :atomics.new(1, [])

    combat_x = if tags[:far_member], do: 95, else: 20

    config =
      if tags[:closed],
        do: base.config,
        else: Map.put(base.config, "test_combat_bounds_m", [[-20, -20, -20], [combat_x, 20, 20]])

    env = if tags[:blocked], do: %{grid_fn: fn _ -> nil end}, else: %{}

    cover = :ets.new(:cover, [:set, :protected])
    observer = self()

    env =
      if tags[:attack] do
        %{
          occluded_fn: fn a, b ->
            send(observer, {:sight, self(), a, b})

            case :ets.lookup(cover, :mode) do
              [{:mode, {:block_delivery, runtime}}] when self() != runtime ->
                send(observer, {:blocked_sight, self()})

                receive do
                  :clear -> false
                after
                  2000 -> exit(:test_sight_timeout)
                end

              mode ->
                mode == [{:mode, :covered}]
            end
          end
        }
      else
        env
      end

    weather =
      case tags[:weather] do
        :empty -> :ok = VoxelRegion.Weather.ensure_table(:mob_weather_test)
        :peer -> start_weather(MmoContracts.WorldTime.configured().epoch_us)
        nil -> nil
        _ -> start_weather()
      end

    peer = tags[:weather] == :peer
    table = if peer, do: :mob_peer_table, else: :mob_weather_test

    {api, env, specs} =
      if tags[:hills] do
        specs =
          for {species, x} <- Enum.with_index([:deer, :boar, :wolf, :arcanist, :deer], 8) do
            %{
              id: x,
              species_id: species,
              anchor: {x * 1.0, 2.0, 2.0},
              radius_m: 0,
              max_alive: 1,
              respawn_delay_ms: 45_000,
              pack_id: nil
            }
          end

        zone = fn
          _, {12, 2} -> %{security_tier: :city}
          _, {13, 2} -> exit(:zone_down)
          _, {_, 2} -> %{security_tier: :high_sec}
        end

        {Hills, Map.put(env, :zone_fn, zone), specs}
      else
        {if(tags[:fault], do: FaultWorld, else: ReadWorld), env, []}
      end

    {pack, specs} =
      cond do
        tags[:spider] ->
          file = Path.join(tags.tmp_dir, "spider.json")

          row = %{
            scene_id: 2,
            id: "cave",
            species_id: "cave_spider",
            anchor: [5.0, 3.0, 2.0],
            radius_m: 0,
            max_alive: 1,
            respawn_delay_ms: 45_000,
            pack_id: "spiders"
          }

          File.write!(
            file,
            Jason.encode!(%{
              schema: "voxim-mob-territories-v1",
              species: %{
                cave_spider: %{
                  extends: "wolf",
                  name: "洞穴毒蛛",
                  radius_m: 0.32,
                  height_m: 0.70,
                  vision_range_m: 0,
                  hearing_range_m: 0
                }
              },
              territories: [row],
              loot_tables: %{cave_spider: @loot_table}
            })
          )

          pack = Territories.load_file!(file)
          {pack, Territories.for_scene(pack, 2)}

        species = tags[:fantasy] ->
          pack =
            Territories.load_file!(
              Path.expand("../../../../../deploy/mobs/qinglan/territories.json", __DIR__)
            )

          row = Enum.find(Territories.for_scene(pack, 1), &(&1.species_id == species))

          # 将目标领地移到夹具平地，固定采样点。生产概率由领地测试核对。
          pack =
            if species == "ember_drake" do
              put_in(
                pack,
                [:loot_tables, species, Access.key(:materials), Access.at(1), :chance],
                1.0
              )
            else
              pack
            end

          {pack, [%{row | anchor: {tags[:anchor_x] || 5.0, 3.0, 2.0}, radius_m: 0.0}]}

        true ->
          {%{}, specs}
      end

    if tags[:loot] do
      :ets.new(:mob_test_ledger, [:named_table, :public])
      :ets.insert(:mob_test_ledger, {base.source, observer})
    end

    grant = fn key, account, amount, meta ->
      send(observer, {:grant, key, account, amount, meta})

      case tags[:loot] do
        :timeout ->
          receive do
            :never -> :ok
          end

        :failure ->
          {:error, :offline}

        _ ->
          :ets.insert_new(:mob_test_ledger, {key, account, amount})
          {:ok, 1}
      end
    end

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 2,
           scene_epoch: 7,
           world_ref: base.source,
           mob_loot_enabled: tags[:loot] != nil,
           economy_grant_fn: grant,
           party_source:
             case tags[:party] do
               :suspended -> {Party, observer}
               nil -> nil
               mode -> {Party, mode}
             end,
           roll_timeout_ms: 300,
           world_api: api,
           mob_species_catalog: Territories.species_catalog(pack),
           mob_loot_tables: Territories.loot_tables(pack),
           mob_territories: specs,
           sovereignty_enabled: tags[:hills] == true,
           clock: {Clock, clock},
           config: config,
           body_store: {MmoTest.BodyStore, store: base.store},
           weather_ref: if(peer, do: {VoxelRegion.Weather, :remote}),
           weather_pg_scope: :mob_weather_pg,
           weather_ets_table: if(weather, do: table),
           mob_env: env
         ] ++ Map.to_list(Map.take(tags, [:corpse_publish_ms]))},
        id: :mob_scene
      )

    await(fn -> Scene.observe(scene).initialized end)
    who = %{identity(2) | scene_id: 2}
    c = %{scene: scene, clock: clock, who: who, base: base, world: start_supervised!(Tools)}
    MmoTest.WorldAuthorityDouble.register_local(c.world)
    {p, start} = join(c, who, 20, "甲", "player")
    ready(c, who, p, start)
    advance(c, 32)
    await(fn -> Player.observe(p).active end)

    if specs == [] do
      {:ok, 1} = Scene.spawn_mob(scene, tags[:species] || :wolf, tags[:pos] || {5.0, 1.0, 2.0})
    end

    {:ok, view} = Scene.observe_mob(scene, 1)

    Map.merge(c, %{
      grant: grant,
      weather: weather,
      cover: cover,
      p: p,
      id: view.entity_id,
      life: view.life_generation
    })
  end

  defp join_member(c, cid, kind, x) do
    who = %{c.who | session_epoch: cid}
    {p, start} = join(c, who, cid, "队员#{cid}", kind, {x, 10.0, 5.0})
    ready(c, who, p, start)
    advance(c, 32)
    assert Player.observe(p).active
    assert_in_delta elem(Player.observe(p).state.position, 0), x, 0.01
    # 角色激活之后，推进到首次包含该角色的野怪采样拍。
    advance(c, 6 - rem(Scene.observe(c.scene).tick, 6))
    {p, who}
  end

  @tag loot: :success, party: :team, far_member: true
  test "近处玩家平分且各自独立抽取，远处、离线和 NPC 不参与", c do
    join_member(c, 21, "player", 6.0)
    join_member(c, 22, "player", 86.0)
    join_member(c, 23, "npc", 7.0)
    table = %{@loot_table | materials: [%{hd(@loot_table.materials) | max_units: 10000}]}
    :ok = Scene.put_mob_loot_tables(c.scene, %{wolf: table})
    {:ok, parsed} = SceneServer.Mob.Loot.parse_table(table)
    epoch = Scene.observe_mobs(c.scene).runtime_epoch
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)

    for cid <- [20, 21] do
      key = "mob_loot:2:#{epoch}:1:#{c.life}:p:#{cid}"
      personal = SceneServer.Mob.Loot.roll_common_materials(parsed, {2, epoch, 1, c.life, cid})
      assert_receive {:supply, ^cid, ^key, ^personal}
      assert_receive {:grant, ^key, {:character, ^cid}, 21, _}
    end

    await(fn -> length(Scene.observe_mobs(c.scene).recent_loots) >= 2 end)
    assert Enum.sort(Enum.map(Scene.observe_mobs(c.scene).recent_loots, & &1.cid)) == [20, 21]
    refute_received {:supply, _, _, _}
    refute_received {:grant, _, _, _, _}
  end

  @tag loot: :success, party: :team, far_member: true, species: :arcanist
  test "远处玩家本场有热量贡献仍有投票资格", c do
    {p, who} = join_member(c, 22, "player", 86.0)
    {:ok, actor} = Player.tool_context(p, who)
    {:ok, targets} = Scene.combat_targets(c.scene)
    {:mob, pid, 1} = List.last(targets)
    {:ok, target} = Runtime.hit_context(pid, 1, nil)
    spell = %{actor: actor, target: target, key: MmoContracts.Action.key(who, 1), q_j: 100}
    assert {:ok, %{status_after: :alive}} = Scene.receive_mob_effect(c.scene, 1, spell)
    assert %{active_rolls: [%{eligible_cids: [20, 22]}]} = kill_arcanist(c)
  end

  @tag loot: :success, party: :suspended, loot_lookup_down: true
  test "查询任务被杀后不遗留查询进程，归属者仅获一笔奖励", c do
    :ok = Scene.put_mob_loot_tables(c.scene, %{wolf: @loot_table})
    {:ok, [_, {:mob, runtime, 1}]} = Scene.combat_targets(c.scene)

    log =
      ExUnit.CaptureLog.capture_log([format: "$message\n"], fn ->
        assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
        assert_receive {:party_lookup_started, query, callers}

        # 杀死 Runtime 直接启动的任务，监视实际执行查询的进程，可检出嵌套任务失去调用者。
        assert runtime in callers
        task = [query | callers] |> Enum.take_while(&(&1 != runtime)) |> List.last()
        monitor = Process.monitor(query)
        Process.exit(task, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^query, :killed}
        assert_receive {:supply, 20, key, %{17 => 3}}
        assert_receive {:grant, ^key, {:character, 20}, 42, %{mob_id: 1}}
        await(fn -> Scene.observe_mobs(c.scene).recent_loots != [] end)

        # 覆盖原 100 ms 超时消息可能迟到的窗口，直接查两侧调用，避免账本去重掩盖重复。
        refute_receive {:grant, _, _, _, _}, 150
        refute_received {:supply, _, _, _}
      end)

    assert [%{event: :mob_loot_granted, cid: 20, loot_key: key}] =
             Scene.observe_mobs(c.scene).recent_loots

    assert [warning] =
             String.split(log, "\n")
             |> Enum.filter(&String.contains?(&1, "mob_loot_party_unavailable"))

    assert %{"cid" => 20, "loot_key" => kill, "reason" => reason} = Jason.decode!(warning)
    assert reason =~ "killed"
    assert key == kill <> ":p:20"
  end

  @tag loot: :success, party: :suspended, loot_p1: true
  test "同拍三次热死亡的队籍超时不阻塞场步与投射物采样", c do
    :ok = Scene.put_mob_loot_tables(c.scene, %{wolf: @loot_table})
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {6.0, 1.0, 2.0})
    {:ok, 3} = Scene.spawn_mob(c.scene, :wolf, {7.0, 1.0, 2.0})
    {:ok, actor} = Player.tool_context(c.p, c.who)
    {:ok, targets} = Scene.combat_targets(c.scene)

    for {:mob, pid, id} <- targets do
      {:ok, target} = Runtime.hit_context(pid, id, nil)

      spell = %{
        actor: actor,
        target: target,
        key: MmoContracts.Action.key(c.who, id),
        q_j: 900_000
      }

      assert {:ok, %{status_after: :alive}} = Scene.receive_mob_effect(c.scene, id, spell)
    end

    before = Scene.observe_mobs(c.scene).server_tick

    log =
      ExUnit.CaptureLog.capture_log([format: "$message\n"], fn ->
        for _ <- 1..(before + 6 - Scene.observe(c.scene).tick), do: tick(c)
        assert_receive {:party_lookup_started, _, _}
        assert {:ok, _} = Scene.projectile_targets(c.scene)
        assert %{server_tick: tick, dropped_ticks: 0} = Scene.observe_mobs(c.scene)
        assert tick == before + 6

        for id <- 1..3 do
          assert_receive {:grant, key, {:character, 20}, 42, %{mob_id: ^id}}
          assert_receive {:supply, 20, ^key, %{17 => 3}}
        end

        await(fn -> length(Scene.observe_mobs(c.scene).recent_loots) == 3 end)
      end)

    warnings =
      for line <- String.split(log, "\n"),
          String.contains?(line, "mob_loot_party_unavailable") do
        assert %{"cid" => 20, "reason" => ":timeout", "loot_key" => key} = Jason.decode!(line)
        key <> ":p:20"
      end

    receipts = Scene.observe_mobs(c.scene).recent_loots
    assert Enum.all?(receipts, &(&1.event == :mob_loot_granted))
    assert Enum.sort(warnings) == Enum.sort(Enum.map(receipts, & &1.loot_key))
  end

  @tag loot: :success, party: :team, species: :arcanist, loot_p1: true
  test "离场后下一拍前击杀不分给刚离开的队友，旧投票资格不变", c do
    {_, who} = join_member(c, 21, "player", 6.0)
    assert %{active_rolls: [%{roll_id: old}]} = kill_arcanist(c)
    assert_receive {:grant, _, {:character, 21}, 21, %{mob_id: 1}}
    assert_receive {:grant, _, {:character, 20}, 21, %{mob_id: 1}}
    {:ok, 2} = Scene.spawn_mob(c.scene, :arcanist, {5.0, 1.0, 2.0})
    {:ok, view} = Scene.observe_mob(c.scene, 2)
    table = %{@loot_table | materials: [hd(@loot_table.materials), @rare]}
    :ok = Scene.put_mob_loot_tables(c.scene, %{arcanist: table})
    tick = Scene.observe_mobs(c.scene).server_tick
    :ok = Scene.leave(c.scene, who)
    next = Map.merge(c, %{mob_id: 2, id: view.entity_id, life: view.life_generation})
    assert {:body, %{body: %{life: 0}}} = kill_mob(next, 3, 5)
    assert_receive {:grant, key, {:character, 20}, 42, %{mob_id: 2}}
    assert_receive {:supply, 20, ^key, %{17 => 3, 23 => 12288}}
    assert %{server_tick: ^tick} = Scene.observe_mobs(c.scene)

    assert %{active_rolls: [%{roll_id: ^old, eligible_cids: [20, 21]}]} =
             Scene.observe_loot_rolls(c.scene)

    refute_received {:grant, _, {:character, 21}, _, _}
    refute_received {:supply, 21, _, _}
  end

  defp kill_arcanist(c) do
    table = %{@loot_table | materials: [@rare]}

    :ok = Scene.put_mob_loot_tables(c.scene, %{arcanist: table})
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
    await(fn -> Enum.any?(Scene.observe_mobs(c.scene).recent_loots, &(&1.mob_id == 1)) end)
    Scene.observe_loot_rolls(c.scene)
  end

  @tag loot: :success, species: :arcanist
  test "单人稀有物直接入包", c do
    assert %{active_rolls: [], recent_roll_results: []} = kill_arcanist(c)
    assert_receive {:supply, 20, _, %{23 => 12288}}
  end

  @tag loot: :success, species: :arcanist, party: :offline
  test "队伍服务不可用时告警并保留归属者奖励", c do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{active_rolls: []} = kill_arcanist(c)
        assert_receive {:supply, 20, _, %{23 => 12288}}
        assert_receive {:grant, _, {:character, 20}, 42, _}
      end)

    assert log =~ "mob_loot_party_unavailable"
  end

  @tag loot: :success, species: :arcanist, party: :team
  test "需求优先，末票立即结算，后续场步不重复发奖", c do
    join_member(c, 21, "player", 6.0)
    assert %{active_rolls: [%{roll_id: id, eligible_cids: [20, 21]}]} = kill_arcanist(c)
    assert {:ok, :voted} = Scene.cast_loot_roll(c.scene, 20, id, :need)
    assert {:ok, :settled} = Scene.cast_loot_roll(c.scene, 21, id, :greed)

    assert %{active_rolls: [], recent_roll_results: [%{winner_cid: 20, roll_id: ^id}]} =
             Scene.observe_loot_rolls(c.scene)

    assert_receive {:supply, 20, ^id, %{23 => 12288}}
    assert {:error, :not_found} = Scene.cast_loot_roll(c.scene, 21, id, :greed)
    advance(c, 18)
    refute_received {:supply, _, ^id, _}
  end

  @tag loot: :success, species: :arcanist, party: :team
  test "场时间到期自动贪婪并按胜者入账", c do
    join_member(c, 21, "player", 6.0)
    assert %{active_rolls: [%{roll_id: id}]} = kill_arcanist(c)
    advance(c, 18)

    assert %{active_rolls: [], recent_roll_results: [%{winner_cid: cid, rolls: rolls}]} =
             Scene.observe_loot_rolls(c.scene)

    assert cid in [20, 21]
    assert Enum.all?(rolls, fn {_, r} -> r.auto and r.choice == :greed and r.roll in 1..99 end)
    assert_receive {:supply, ^cid, ^id, %{23 => 12288}}
  end

  @tag :loot_review
  @tag loot: :success
  test "同场 NPC 工具击杀正常致死，只有玩家击杀入账", c do
    assert :ok = Scene.put_mob_loot_tables(c.scene, %{wolf: @loot_table})
    who = %{c.who | session_epoch: 3}
    {npc, start} = join(c, who, 30, "巡逻员", "npc", {5.0, 10.0, 5.0})
    ready(c, who, npc, start)
    advance(c, 32)
    attacker = %{c | p: npc, who: who}
    assert {:ok, %{controller: :npc}} = Player.tool_context(npc, who)
    assert {:body, %{source_id: 30, body: %{life: life}}} = hit(attacker, 1, 5, 400)
    assert life < 100
    assert {:ok, %{threat_top: [_ | _]}} = Scene.observe_mob(c.scene, 1)
    assert {:body, %{source_id: 30, body: %{life: 0}}} = kill_mob(attacker, 2, 5)
    assert {:ok, %{state: :dead}} = Scene.observe_mob(c.scene, 1)
    assert {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {5.0, 1.0, 2.0})
    {:ok, view} = Scene.observe_mob(c.scene, 2)
    player = Map.merge(c, %{id: view.entity_id, life: view.life_generation, mob_id: 2})
    assert {:body, %{source_id: 20, body: %{life: 0}}} = kill_mob(player, 1, 5)
    assert_receive {:grant, key, {:character, 20}, 42, %{mob_id: 2}}, 1000
    await(fn -> Enum.any?(Scene.observe_mobs(c.scene).recent_loots, &(&1.mob_id == 2)) end)

    assert [%{cid: 20, loot_key: ^key, event: :mob_loot_granted}] =
             Scene.observe_mobs(c.scene).recent_loots

    refute_received {:supply, 30, _, _}
    refute_received {:grant, _, {:character, 30}, _, _}
    assert :ets.lookup(:mob_test_ledger, {20, key}) == [{{20, key}, %{17 => 3}}]
    assert :ets.lookup(:mob_test_ledger, key) == [{key, {:character, 20}, 42}]
    assert :ets.match_object(:mob_test_ledger, {{30, :_}, :_}) == []
    assert :ets.match_object(:mob_test_ledger, {:_, {:character, 30}, :_}) == []
  end

  @tag loot: :success, tmp_dir: true
  test "登记两次后玩家击杀仅入账一次，材料与铜币共用生命键", c do
    dir = Path.expand("../../../../../deploy/mobs/qinglan", __DIR__)
    file = Path.join(c.tmp_dir, "pack.json")
    pack = File.read!(Path.join(dir, "territories.json")) |> Jason.decode!()
    row = Map.put(hd(pack["territories"]), "scene_id", 2)

    File.write!(
      file,
      Jason.encode!(
        Map.merge(pack, %{"territories" => [row], "loot_tables" => %{wolf: @loot_table}})
      )
    )

    register_twice(c, file)
    epoch = Scene.observe_mobs(c.scene).runtime_epoch
    key = "mob_loot:2:#{epoch}:1:#{c.life}:p:20"
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
    assert_receive {:supply, 20, ^key, %{17 => 3}}, 1000

    assert_receive {:grant, ^key, {:character, 20}, 42,
                    %{source: "mob_loot", scene_id: 2, species_id: "wolf", mob_id: 1} = meta},
                   1000

    await(fn -> Scene.observe_mobs(c.scene).recent_loots != [] end)

    assert [%{event: :mob_loot_granted, loot_key: ^key, cid: 20}] =
             Scene.observe_mobs(c.scene).recent_loots

    assert {:ok, _} = ReadWorld.material_supply(c.base.source, 20, key, %{17 => 3})
    assert {:ok, _} = c.grant.(key, {:character, 20}, 42, meta)
    assert :ets.lookup(:mob_test_ledger, {20, key}) == [{{20, key}, %{17 => 3}}]
    assert :ets.lookup(:mob_test_ledger, key) == [{key, {:character, 20}, 42}]
  end

  defp register_twice(c, file) do
    script = File.read!(Path.expand("../../../../../deploy/mobs/qinglan/register.exs", __DIR__))

    ExUnit.CaptureIO.capture_io(fn ->
      for _ <- 1..2 do
        assert {[%{territories: 1}], _} =
                 Code.eval_string(script,
                   territories_file: file,
                   route_fn: fn 2 -> {:ok, %{scene_ref: c.scene}} end
                 )
      end
    end)
  end

  defp spawn_variant(c, attrs, foot) do
    {:ok, catalog} = Species.parse_catalog(%{"variant" => Map.put(attrs, "extends", "wolf")})
    :ok = Scene.put_mob_species(c.scene, catalog)
    {:ok, id} = Scene.spawn_mob(c.scene, "variant", foot)
    {:ok, view} = Scene.observe_mob(c.scene, id)
    Map.merge(c, %{mob_id: id, id: view.entity_id, life: view.life_generation})
  end

  for vision <- [22, 0] do
    @tag review: true, pos: {18.0, 1.0, 2.0}
    test "听距为零、视距为 #{vision} 的个体在近身和受击后持续推进", c do
      attrs = %{"hearing_range_m" => 0, "vision_range_m" => unquote(vision)}
      c = spawn_variant(c, attrs, {0.5, 1.0, 2.0})
      advance(c, 4)
      assert {:ok, %{max_awareness: score}} = Scene.observe_mob(c.scene, c.mob_id)
      assert score > 0 == unquote(vision) > 0
      assert {:body, %{body: %{life: life}}} = hit(c, 1, 5, 400)
      assert life < 100
      advance(c, 6)
      assert {:ok, %{current_target: {20, _, _}}} = Scene.observe_mob(c.scene, c.mob_id)
    end
  end

  @tag review: true, pos: {18.0, 1.0, 2.0}
  test "g5 向下命中跨格 6 m 个体顶部，中心超出旧候选范围", c do
    {:ok, %{eye: {x, y, z}}} = Player.tool_context(c.p, c.who)
    c = spawn_variant(c, %{"height_m" => 6}, {x, y - 15.5, z})
    id = c.id
    assert {:body, %{target_id: ^id, part: :head, body: %{life: life}}} = hit(c, 1, 5, 400)
    assert life < 100
  end

  @tag review: true, pos: {18.0, 1.0, 2.0}
  test "g6 近身判定区与 28 m 胶囊相交时返回工具回执", c do
    c = spawn_variant(c, %{"height_m" => 28}, {5.0, 1.0, 2.0})
    id = c.id
    assert {:area, 42, [%{target_id: ^id, body: %{life: life}}]} = hit(c, 1, 6, 400)
    assert life < 100
  end

  @tag :tmp_dir
  @tag spider: true, loot: :success
  test "同包自定义物种贴地复制、在线登记、工具击杀和五秒退场", c do
    who = c.who
    id = c.id
    advance(c, 4)

    assert_receive {:mmo_reliable, ^who, _,
                    %Session.EntityEnter{
                      entity_id: ^id,
                      kind: 2,
                      name: "洞穴毒蛛",
                      state: %Session.State{position: {5.0, 1.35, 2.0}}
                    }}

    file = Path.join(c.tmp_dir, "spider.json")
    pack = Jason.decode!(File.read!(file))
    File.write!(file, Jason.encode!(put_in(pack, ["species", "cave_spider", "mass_kg"], 12)))
    register_twice(c, file)
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    assert {:ok, %{profile: %{mass_kg: 12.0}}} = Runtime.hit_context(pid, 1, id)
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
    assert_receive {:supply, 20, key, %{17 => 3}}
    assert_receive {:grant, ^key, {:character, 20}, 42, %{species_id: "cave_spider"}}
    advance(c, 294)

    assert_receive {:mmo_datagram, ^who,
                    %Movement.Snapshot{records: [%{entity_id: ^id, body_status: 2}]}}

    refute_received {:mmo_reliable, _, _, %Session.EntityLeave{entity_id: ^id}}
    advance(c, 7)

    assert_receive {:mmo_reliable, ^who, _,
                    %Session.EntityLeave{entity_id: ^id, server_tick: tick}}

    assert tick in 336..337
  end

  @tag loot: :success
  test "领地刷新的狼被玩家加热致死，优先采用领地掉落", c do
    spec = %{
      id: :woods,
      species_id: :wolf,
      anchor: {8.0, 1.0, 2.0},
      radius_m: 0,
      max_alive: 1,
      respawn_delay_ms: 10000,
      pack_id: nil,
      loot_table: @loot_table
    }

    assert :ok = Scene.put_mob_territory(c.scene, spec)
    assert %{total_mobs: 2} = advance(c, 6)
    {:ok, [_, {:mob, pid, 1}, {:mob, pid, 2}]} = Scene.combat_targets(c.scene)
    {:ok, actor} = Player.tool_context(c.p, c.who)
    {:ok, target} = Runtime.hit_context(pid, 2, nil)
    spell = %{actor: actor, target: target, key: MmoContracts.Action.key(c.who, 1), q_j: 900_000}
    assert {:ok, %{status_after: :alive} = receipt} = Scene.receive_mob_effect(c.scene, 2, spell)
    assert {:ok, ^receipt} = Scene.receive_mob_effect(c.scene, 2, spell)
    advance(c, 6)
    assert {:ok, %{state: :dead}} = Scene.observe_mob(c.scene, 2)
    assert_receive {:grant, _, {:character, 20}, 42, %{mob_id: 2}}, 1000
    await(fn -> Scene.observe_mobs(c.scene).recent_loots != [] end)

    assert [%{mob_id: 2, currency: 42, materials: %{17 => 3}, event: :mob_loot_granted}] =
             Scene.observe_mobs(c.scene).recent_loots
  end

  for mode <- [:failure, :timeout] do
    @tag loot: mode
    test "铜币发放 #{mode} 显式失败并保持场推进", c do
      {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
      assert :ok = Runtime.put_loot_tables(pid, %{wolf: @loot_table})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
          assert_receive {:grant, _, _, _, _}, 1000
          assert %{server_tick: 36} = advance(c, 6)
          await(fn -> Scene.observe_mobs(c.scene).recent_loots != [] end, 4000)
        end)

      assert log =~ "mob_loot_failed"

      assert [%{event: :mob_loot_failed, reason: reason, materials: %{17 => 3}}] =
               Scene.observe_mobs(c.scene).recent_loots

      assert reason =~ if(unquote(mode) == :failure, do: "offline", else: "timeout")
      assert Process.alive?(pid)
    end
  end

  @tag taxonomy: true, fantasy: "azure_slime"
  test "史莱姆领地贴地刷出，观察可查六级分类与词条", c do
    assert {:ok,
            %{
              species_id: "azure_slime",
              home_pos: {5.0, 1.0, 2.0},
              taxonomy: %{
                kingdom: "ooze",
                phylum: "gelatinosa",
                class: "myxomycetida",
                order: "mana_feeder",
                family: "slimidae",
                genus: "gelas"
              },
              traits: ["mana_core", "elastic_body"]
            }} = Scene.observe_mob(c.scene, 1)
  end

  @tag taxonomy: true, fantasy: "ember_drake", loot: :success, party: :team
  test "幼龙贴地刷出，工具击杀后队伍分配萤石，尸体发布五秒", c do
    assert {:ok,
            %{
              species_id: "ember_drake",
              home_pos: {5.0, 1.0, 2.0},
              taxonomy: %{
                kingdom: "draconia",
                phylum: "chordata_winged",
                class: "draconida",
                order: "apex_drake",
                family: "draconidae",
                genus: "draco"
              },
              traits: ["dragon_scales", "fire_born"]
            }} = Scene.observe_mob(c.scene, 1)

    join_member(c, 21, "player", 6.0)
    id = c.id
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5, 25_000)
    await(fn -> Scene.observe_loot_rolls(c.scene).active_rolls != [] end)

    assert %{active_rolls: [%{roll_id: roll, eligible_cids: [20, 21]}]} =
             Scene.observe_loot_rolls(c.scene)

    assert {:ok, :voted} = Scene.cast_loot_roll(c.scene, 20, roll, :need)
    assert {:ok, :settled} = Scene.cast_loot_roll(c.scene, 21, roll, :greed)
    assert_receive {:supply, 20, ^roll, %{23 => 16384}}
    assert %{corpse_publish_ms: 5000} = advance(c, 294)
    refute_received {:mmo_reliable, _, _, %Session.EntityLeave{entity_id: ^id}}
    advance(c, 7)
    assert_receive {:mmo_reliable, _, _, %Session.EntityLeave{entity_id: ^id}}
  end

  @tag thermal_review: true, fantasy: "ember_drake", loot: :success, attack: true
  test "幼龙脱战 60 秒痊愈后休眠，下一战热死亡只奖励新贡献者", c do
    # 观察者维持活跃积分，掩体阻止视觉重新引战。
    :ets.insert(c.cover, {:mode, :covered})
    {p8, who8} = join_member(c, 8, "player", 6.0)
    assert {:body, %{body: %{life: life}}} = hit(%{c | p: p8, who: who8}, 1, 5, 400)
    assert life < 100
    :ok = Scene.leave(c.scene, who8)
    advance(c, 3600)
    {:ok, healed} = Scene.observe_mob(c.scene, 1)
    :ok = Scene.leave(c.scene, c.who)
    advance(c, 6)
    {:ok, asleep} = Scene.observe_mob(c.scene, 1)

    {p9, who9} = join_member(c, 9, "player", 6.0)
    assert {:body, _} = hit(%{c | p: p9, who: who9}, 1, 5, 400)

    :ok =
      Scene.put_mob_heat_sources(c.scene, [%{pos: asleep.pos, temp_k: 10000.0, radius_m: 16.0}])

    advance(c, 600)
    assert {:ok, %{state: :dead}} = Scene.observe_mob(c.scene, 1)
    assert_receive {:grant, _, {:character, cid}, _, %{species_id: "ember_drake"}}, 1000
    assert cid == 9
    refute_received {:grant, _, {:character, 8}, _, _}
    assert %{life: 100, state: :idle, burn_dose: +0.0, frost_dose: +0.0} = healed
    assert %{state: :dormant, lod: :dormant} = asleep
  end

  @tag :hills
  test "启动领地自动贴地复制四物种，城区拒刷且保留领地", c do
    assert %{territories: 5, total_mobs: 4} = advance(c, 6)
    assert {:error, :protected_area} = Scene.spawn_mob(c.scene, :deer, {12.0, 1.0, 2.0})

    assert {:unavailable, {:sovereignty_error, {:exit, :zone_down}}} =
             Scene.spawn_mob(c.scene, :deer, {13.0, 1.0, 2.0})

    who = c.who

    for {name, y} <- [{"荒原鹿", 1.75}, {"荆棘野猪", 2.55}, {"荒野灰狼", 3.5}, {"遗迹秘术师", 4.9}] do
      assert_receive {:mmo_reliable, ^who, _,
                      %Session.EntityEnter{
                        kind: 2,
                        name: ^name,
                        state: %Session.State{grounded: 1, position: {_, ^y, _}}
                      }},
                     1000
    end
  end

  defp advance(c, n) do
    for _ <- 1..n do
      tick(c)
      target = Scene.observe(c.scene).tick

      if rem(target, 6) == 0,
        do: await(fn -> Scene.observe_mobs(c.scene).server_tick == target end)
    end

    Scene.observe_mobs(c.scene)
  end

  defp kill_mob(c, seq, g, energy \\ 10_000) do
    {:body, _} = hit(c, seq, g, energy)
    hit(c, seq + 1, g, energy)
  end

  defp hit(c, seq, g, energy, action \\ 1) do
    {:ok, ctx} = Player.tool_context(c.p, c.who)
    {:ok, %{pos: {x, y, z}}} = Scene.observe_mob(c.scene, Map.get(c, :mob_id, 1))
    {a, b, d} = ctx.eye
    len = SceneServer.Mob.Geometry.distance(ctx.eye, {x, y + 0.5, z})

    request = %{
      client_intent_seq: seq,
      request_id: seq,
      action: action,
      owner: {c.id, 0},
      incarnation: c.life,
      direction: {(x - a) / len, (y + 0.5 - b) / len, (z - d) / len},
      granularity: g,
      tool_id: energy
    }

    ToolAction.run(c.p, c.who, c.world, request, %{})
  end

  # peer 从订阅帧的 t0 按 Scene 测试钟推进，固定起点以隔离季节、风速对降温的影响。
  # 本地 ETS 由运行时按实际服务器时刻采样，覆写过渡须在采样前开始。
  defp start_weather(t \\ MmoContracts.ServerTime.server_us() - 2_000_000) do
    caps =
      for name <- ~w(steering_wind eady_growth_rate relative_humidity),
          do: %{"id" => name, "availability" => "available", "reason" => nil, "substitute" => nil}

    months =
      for m <- 1..12 do
        %{
          "month" => m,
          "air_temperature_c" => m * 1.0,
          "precipitation_mm_day" => 2.0,
          "relative_humidity" => 0.65,
          "near_surface_wind_en_m_s" => [1.0, 1.5],
          "steering_flow_toward_bearing_deg" => 90.0,
          "eady_growth_rate_per_day" => 0.8,
          "wind_shear_en_m_s" => [15.0, 2.0]
        }
      end

    export = %{
      "schema_version" => 2,
      "source" => %{
        "terrain_source" => "civ_atlas",
        "world_seed" => 42,
        "surface_fingerprint" => "sf",
        "global_circulation_fingerprint" => "gcf",
        "build_result_hash" => "brh",
        "climate_profile" => "diagnostic_seasonal_v1",
        "quality_profile" => "standard",
        "sekai_package_version" => "0.1.1"
      },
      "region" => %{
        "anchor_cell" => 100,
        "anchor_lat_deg" => 35.0,
        "anchor_lon_deg" => 106.0,
        "heading_deg" => 0.0,
        "scale" => 1.0,
        "elevation_m" => %{"mean" => 850.0, "min" => 500.0, "max" => 1200.0}
      },
      "capabilities" => caps,
      "months" => months
    }

    {:ok, config, _} =
      MmoContracts.Weather.Calibration.build_from_export(export, String.duplicate("b", 64),
        years: 1,
        k: :auto
      )

    start_supervised!(%{id: :mob_weather_pg, start: {:pg, :start_link, [:mob_weather_pg]}})

    start_supervised!(
      {VoxelRegion.Weather,
       [
         name: nil,
         config: config,
         auto_tick: false,
         now_us_fn: fn -> t end,
         ets_table: :mob_weather_test,
         pg_scope: :mob_weather_pg
       ]}
    )
  end

  @tag weather: true
  test "权威表消失时模式不变，健康与故障原因可见", c do
    advance(c, 2)
    assert %{weather_mode: :ets, weather_health: :ok} = Scene.observe_mobs(c.scene)
    :ok = stop_supervised(VoxelRegion.Weather)
    advance(c, 6)

    assert %{weather_mode: :ets, weather_health: :unavailable, weather_error: :ets_missing} =
             Scene.observe_mobs(c.scene)
  end

  @tag weather: :empty, pos: {50.0, 1.0, 2.0}
  test "空天气表的 ambient 空步不报告恢复，首次真实取样才恢复", c do
    advance(c, 2)
    assert {:ok, %{lod: :ambient}} = Scene.observe_mob(c.scene, 1)

    for i <- 1..6 do
      if i > 1, do: advance(c, 6)

      assert %{weather_health: :unavailable, weather_error: :sample_missing} =
               Scene.observe_mobs(c.scene)
    end

    start_weather()
    advance(c, 6)
    assert Scene.observe_mobs(c.scene).weather_health == :unavailable
    advance(c, 24)
    assert %{weather_health: :ok, weather_error: nil} = Scene.observe_mobs(c.scene)
  end

  @tag weather: :peer
  test "peer 天气表只有空间配置，野怪使用 Scene 订阅的权威宏观帧", c do
    assert_receive {:mmo_reliable, _, _, %Session.WeatherFrame{}}
    assert :unavailable = VoxelRegion.Weather.sample_at(:mob_peer_table, {5, 1, 2}, nil)

    assert {:ok, _} =
             VoxelRegion.Weather.set_override(c.weather, %{air_temperature_c: -100.0},
               transition_s: 1
             )

    assert_receive {:mmo_reliable, _, _, %Session.WeatherFrame{to: %{air_temperature_c: -100.0}}}
    advance(c, 68)
    assert %{weather_mode: :subscription, weather_health: :ok} = Scene.observe_mobs(c.scene)
    {:ok, v} = Scene.observe_mob(c.scene, 1)
    assert v.skin_k < 308.47
  end

  @tag weather: true, pos: {0.1, 1.0, 2.0}, species: :arcanist
  test "天气表浓雾遮蔽正面玩家，极寒持续积伤后减速，散雾恢复感知", c do
    cold = %{fog: 1.0, air_temperature_c: -100.0, wind_speed_mps: 80.0}
    assert {:ok, _} = VoxelRegion.Weather.set_override(c.weather, cold, transition_s: 1)

    assert {:ok, %{fog: 1.0}} =
             VoxelRegion.Weather.sample_at(:mob_weather_test, {0.1, 1.0, 2.0}, nil)

    advance(c, 2)
    assert {:ok, %{max_awareness: awareness}} = Scene.observe_mob(c.scene, 1)
    assert awareness == 0
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    # 按实际 100 ms 节拍推进热网络。玩家在视距外但仍在活跃半径内。
    for batch <- 1..150 do
      for i <- 1..100 do
        step = 6 + (batch - 1) * 100 + i

        GenServer.cast(
          pid,
          {:scene_tick, step * 6, step * 100, 1, [%{key: {20, 2, 1}, pos: {32.0, 1.0, 2.0}}],
           :local, div(step * 6 * 1_000_000, 60)}
        )
      end

      assert Runtime.observe(pid).server_tick == (6 + batch * 100) * 6
    end

    {:ok, v} = Scene.observe_mob(c.scene, 1)
    assert v.frost_dose >= 300 and v.movement_factor < 1 and v.body_status == :alive
    assert {:ok, _} = VoxelRegion.Weather.set_override(c.weather, %{fog: 0.0}, transition_s: 1)

    GenServer.cast(
      pid,
      {:scene_tick, 15007 * 6, 1_500_700, 1, [%{key: {20, 2, 1}, pos: {2.0, 1.0, 2.0}}], :local,
       div(15007 * 6 * 1_000_000, 60)}
    )

    {:ok, v} = Runtime.observe_mob(pid, 1)
    assert v.max_awareness > 0
  end

  test "Scene 管理领地与篝火，近火野狼逃离", c do
    spec = %{
      id: :wood,
      anchor: {15, 1, 2},
      radius_m: 1,
      species_id: :deer,
      max_alive: 2,
      pack_id: nil,
      respawn_delay_ms: 0
    }

    assert %{weather_mode: :static, weather_health: :ok} = Scene.observe_mobs(c.scene)
    assert :ok = Scene.put_mob_territory(c.scene, spec)

    assert :ok =
             Scene.put_mob_heat_sources(c.scene, [
               %{pos: {4.5, 1.0, 2.0}, temp_k: 650, radius_m: 3},
               %{pos: {5.0, 1000.0, 2.0}, temp_k: 650, radius_m: 3}
             ])

    assert {:error, :invalid_heat_sources} =
             Scene.put_mob_heat_sources(c.scene, [%{pos: {5, 1, 2}, temp_k: 650, radius_m: 0}])

    assert Scene.observe_mobs(c.scene).heat_sources == 2
    advance(c, 2)
    assert {:ok, %{action: :flee_heat}} = Scene.observe_mob(c.scene, 1)
    assert {:ok, %{territory_id: :wood}} = Scene.observe_mob(c.scene, 2)
    assert :ok = Scene.remove_mob_territory(c.scene, :wood)
    assert :ok = Scene.put_mob_heat_sources(c.scene, [])
    advance(c, 6)
    assert Scene.observe_mobs(c.scene).total_mobs == 2
  end

  defp taunt_player(c) do
    actor = Player.observe(c.p)
    {:ok, ctx} = Player.hit_context(c.p)
    {x, y, z} = ctx.position
    feet = {x, y - ctx.profile.half_height, z}

    assert :ok =
             Scene.taunt_mob(
               c.scene,
               1,
               {20, actor.entity_epoch, actor.life_generation},
               feet,
               3000
             )

    feet
  end

  defp begin_attack(c) do
    feet = taunt_player(c)
    advance(c, 2)
    assert_receive {:sight, pid, _, foot}
    assert foot == feet
    assert {:ok, %{attack_phase: :windup, action_seq: 1}} = Runtime.observe_mob(pid, 1)
    :erlang.trace(pid, true, [:receive])
    pid
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "在线移除前摇中的招式立即撤销令牌", c do
    pid = begin_attack(c)
    {:ok, catalog} = Species.parse_catalog(%{"wolf" => %{"attacks" => %{}}})
    assert :ok = Runtime.put_species(pid, catalog)
    assert {:ok, %{attack_phase: :idle, has_attack_token?: false}} = Runtime.observe_mob(pid, 1)
    advance(c, 24)
    assert life(c) == 100
  end

  defp life(c) do
    {:ok, %{body: report}} = Player.hit_context(c.p, 20)
    report.life
  end

  defp queued_charge(c) do
    pid = begin_attack(c)
    advance(c, 36)
    assert_receive {:mmo_reliable, _, _, %Movement.Impulse{}}, 1000
    assert Player.observe(c.p).pending_impulses == 1
    pid
  end

  defp await_settlement(pid) do
    assert_receive {:trace, ^pid, :receive, event} when elem(event, 0) == :mob_attack_settled,
                   1000

    Runtime.observe_mob(pid, 1)
  end

  @tag attack: true, species: :boar, pos: {8.0, 1.0, 2.0}
  test "冲量已排队，出手者死亡后旧回执不写死体", c do
    pid = queued_charge(c)
    {:ok, actor} = Player.tool_context(c.p, c.who)
    {:ok, target} = Runtime.hit_context(pid, 1, nil)

    hit1 = %{
      actor: actor,
      target: target,
      part: :torso,
      key: MmoContracts.Action.key(c.who, 12),
      impact: %{energy_j: 15_000, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, _} = Runtime.receive_effect(pid, 1, hit1)

    assert {:ok, %{body: %{life: 0}}} =
             Runtime.receive_effect(pid, 1, %{hit1 | key: MmoContracts.Action.key(c.who, 13)})

    {:ok, %{last_combat_contact_ms: before_settle}} = Runtime.observe_mob(pid, 1)
    advance(c, 12)
    assert {:ok, %{state: :dead, last_combat_contact_ms: ^before_settle}} = await_settlement(pid)
    assert life(c) < 100
  end

  @tag attack: true, species: :boar, pos: {8.0, 1.0, 2.0}
  test "玩家 21 嘲讽换敌后，玩家 20 的冲量回执不刷新新战斗", c do
    pid = queued_charge(c)
    key = {21, 3, 1}
    assert :ok = Scene.taunt_mob(c.scene, 1, key, {7, 1, 2}, 3000)
    # 玩家先执行下一拍冲量，早于下一次野怪采样。
    advance(c, 3)
    assert {:ok, %{current_target: ^key, last_combat_contact_ms: nil}} = await_settlement(pid)
    assert life(c) < 100
  end

  @tag attack: true, species: :boar, pos: {8.0, 1.0, 2.0}
  test "回执在下一野怪步返回时只登记释放毫秒", c do
    pid = queued_charge(c)
    assert_receive {:sight, worker, _, _} when worker != pid, 1000
    :erlang.suspend_process(worker)

    try do
      advance(c, 6)
    after
      :erlang.resume_process(worker)
    end

    assert {:ok, %{last_combat_contact_ms: 1200}} = await_settlement(pid)
  end

  defp effect(c, name) do
    {:ok, target} = Player.hit_context(c.p)

    %{
      key: {:mob_attack, 2, c.life, 1, 1},
      request_id: 1,
      part: :torso,
      actor: %{
        cid: c.id,
        identity: %{session_epoch: c.life},
        kind: :beast,
        controller: :beast,
        position: {5.0, 1.5, 2.0},
        life_generation: c.life
      },
      target: target,
      impact:
        Map.take(Species.fetch!(:boar).attacks[name], [:energy_j, :impulse_ns, :contact_kind])
    }
  end

  test "超时未接纳的新作用恢复后不排队，过期请求有明确拒绝", c do
    e = effect(c, :charge)
    :sys.suspend(c.p)

    result =
      try do
        Delivery.submit(c.p, e, 50)
      after
        :sys.resume(c.p)
      end

    assert result == :timeout_unknown
    assert Player.observe(c.p).pending_impulses == 0

    assert {:error, :request_expired} =
             Player.receive_effect(
               c.p,
               Map.put(e, :accept_deadline_ms, System.monotonic_time(:millisecond))
             )

    advance(c, 6)
    assert life(c) == 100
    assert Player.body_snapshot(c.p).effect_receipts == %{}
  end

  test "已离场的目标进程单列不可用", c do
    e = effect(c, :charge)
    :ok = Scene.leave(c.scene, c.who)
    ref = Process.monitor(c.p)
    assert_receive {:DOWN, ^ref, :process, _, _}, 1000
    assert :target_unavailable = Delivery.submit(c.p, e, 50)
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "同帧两只狼首击序号都为 1，回执独立结算", c do
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {2.0, 1.0, 4.25})
    actor = Player.observe(c.p)

    :ok =
      Scene.taunt_mob(
        c.scene,
        2,
        {20, actor.entity_epoch, actor.life_generation},
        {2.0, 1.0, 2.0},
        3000
      )

    pid = begin_attack(c)
    advance(c, 18)

    for id <- [1, 2] do
      assert_receive {:trace, ^pid, :receive, {:mob_attack_settled, {^id, 1}, {:hit, _}}}, 1000
      assert {:ok, %{last_combat_contact_ms: 900}} = Runtime.observe_mob(pid, id)
    end

    assert map_size(Player.body_snapshot(c.p).effect_receipts) == 2
  end

  test "已接纳冲量等待超时为未知，重复在途回复延后，最终仅执行一次", c do
    e = effect(c, :charge)
    pending = Task.async(fn -> Delivery.submit(c.p, e, 1000) end)
    assert_receive {:mmo_reliable, _, _, %Movement.Impulse{}}, 1000
    assert :timeout_unknown = Task.await(pending)
    assert Player.observe(c.p).pending_impulses == 1
    assert :deferred_transfer = Delivery.submit(c.p, e, 500)
    advance(c, 6)
    assert life(c) < 100
    assert {:hit, %{action_seq: 1}} = Delivery.submit(c.p, e, 500)
    assert map_size(Player.body_snapshot(c.p).effect_receipts) == 1
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "异步遮挡返回前玩家已移动，重新采样后判定落空", c do
    pid = begin_attack(c)
    :ets.insert(c.cover, {:mode, {:block_delivery, pid}})
    # 仅阻塞投递进程，场步的感知继续返回无遮挡。
    advance(c, 18)
    assert_receive {:blocked_sight, worker}, 1000
    :ets.delete(c.cover, :mode)
    move_left(c)
    send(worker, :clear)

    assert_receive {:trace, ^pid, :receive,
                    {:mob_attack_settled, {1, 1}, {:miss, :out_of_range}}},
                   1000

    assert life(c) == 100
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "运行时关闭时停止等待遮挡的在途投递", c do
    pid = begin_attack(c)
    :ets.insert(c.cover, {:mode, {:block_delivery, pid}})
    advance(c, 18)
    assert_receive {:blocked_sight, worker}, 1000
    ref = Process.monitor(worker)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1000
    assert life(c) == 100
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "狼在脚点射程边缘命中，回执序号和真实接触一致", c do
    pid = begin_attack(c)
    advance(c, 18)

    assert_receive {:trace, ^pid, :receive,
                    {:mob_attack_settled, {1, 1}, {:hit, %{action_seq: 1, source_id: id}}}},
                   1000

    assert id == c.id
    assert life(c) < 100
    assert {:ok, %{last_combat_contact_ms: 900}} = Runtime.observe_mob(pid, 1)
  end

  @tag attack: true, species: :boar, pos: {8.0, 1.0, 2.0}
  test "冲锋排入冲量队列，等待玩家应用期间场已完成释放步", c do
    pid = begin_attack(c)
    advance(c, 36)

    assert_receive {:mmo_reliable, _, _,
                    %Movement.Impulse{apply_tick: tick, impulse_ns: {x, _, _}}},
                   1000

    assert x < 0
    assert Player.observe(c.p).pending_impulses == 1
    assert life(c) == 100
    assert Runtime.observe(pid).server_tick == 72

    assert {:ok, %{attack_phase: :recovery, last_combat_contact_ms: nil}} =
             Runtime.observe_mob(pid, 1)

    advance(c, 12)

    assert_receive {:trace, ^pid, :receive,
                    {:mob_attack_settled, {1, 1}, {:hit, %{apply_tick: ^tick}}}},
                   1000

    assert life(c) < 100
    assert Player.observe(c.p).pending_impulses == 0
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "前摇中掩体遮挡，释放落空", c do
    pid = begin_attack(c)
    :ets.insert(c.cover, {:mode, :covered})
    advance(c, 18)

    assert_receive {:trace, ^pid, :receive, {:mob_attack_settled, {1, 1}, {:miss, :occluded}}},
                   1000

    assert life(c) == 100
    assert {:ok, %{last_combat_contact_ms: nil}} = Runtime.observe_mob(pid, 1)
  end

  defp move_left(c) do
    seq = Player.observe(c.p).processed_input_seq

    frames =
      for i <- 1..6,
          do: %Movement.InputFrame{
            input_seq: seq + i,
            axis_x: -32767,
            axis_z: 0,
            yaw: 0,
            action_flags: 0
          }

    Player.input(
      c.p,
      c.who,
      %Movement.InputBatch{identity: c.who, frames: frames},
      :atomics.get(c.clock, 1)
    )

    advance(c, 18)
    assert elem(Player.observe(c.p).state.position, 0) < 1.95
  end

  @tag attack: true, pos: {2.0, 1.0, 2.1}
  test "贴近侧移脱离锁定角，狼不追踪转身补命中", c do
    pid = begin_attack(c)
    move_left(c)

    assert_receive {:trace, ^pid, :receive, {:mob_attack_settled, {1, 1}, {:miss, :off_axis}}},
                   1000

    assert life(c) == 100
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "真实移动在释放前离开射程，不发生伤害", c do
    pid = begin_attack(c)
    move_left(c)

    assert_receive {:trace, ^pid, :receive,
                    {:mob_attack_settled, {1, 1}, {:miss, :out_of_range}}},
                   1000

    assert life(c) == 100
  end

  @tag attack: true, closed: true, pos: {4.25, 1.0, 2.0}
  test "战斗范围关闭时玩家拒绝主动攻击", c do
    pid = begin_attack(c)
    advance(c, 18)

    assert_receive {:trace, ^pid, :receive,
                    {:mob_attack_settled, {1, 1}, {:rejected, :combat_not_permitted}}},
                   1000

    assert life(c) == 100
    assert {:ok, %{last_combat_contact_ms: nil}} = Runtime.observe_mob(pid, 1)
  end

  @tag :corpse
  @tag corpse_publish_ms: 300
  test "本地与邻区保留死亡快照，停止命中并在发布窗口到期后退场", c do
    who = identity(1)
    {p, start} = join(c.base, who, 10, "乙", "player")
    ready(c.base, who, p, start)
    advance(c.base, 32)
    await(fn -> Player.observe(p).active end)
    a = Scene.observe(c.scene).replication_pid
    b = Scene.observe(c.base.scene).replication_pid
    :ok = Scene.connect_neighbour(c.scene, b, 0)
    :ok = Scene.connect_neighbour(c.base.scene, a, 0)
    assert %{total_mobs: 1, tick_count: 6} = advance(c, 2)
    tick(c)
    id = c.id
    runtime_epoch = Scene.observe_mobs(c.scene).runtime_epoch

    assert_receive {:mmo_reliable, _, _,
                    %Session.EntityEnter{
                      identity: local,
                      entity_id: ^id,
                      kind: 2,
                      entity_epoch: ^runtime_epoch,
                      name: "荒野灰狼",
                      state: %Session.State{grounded: 1}
                    } = enter},
                   1000

    assert enter.state.position == {5.0, 1.5, 2.0}
    roundtrip(Session.Codec, enter)
    assert local == c.who

    assert_receive {:mmo_datagram, ^local,
                    %Movement.Snapshot{records: [%{entity_id: ^id}]} = snapshot},
                   1000

    assert hd(snapshot.records).state.position == enter.state.position
    roundtrip(Movement.Codec, snapshot)
    tick(c.base)
    assert_receive {:mmo_reliable, ^who, _, %Session.EntityEnter{entity_id: ^id, kind: 2}}, 1000
    assert_receive {:mmo_datagram, ^who, %Movement.Snapshot{server_tick: 36}}
    assert length(Replication.observe(a)) == 1
    assert Scene.tool_candidates(c.scene) == {:ok, [c.p]}
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, context} = Runtime.hit_context(pid, 1, id)
    assert %{profile: %{radius: 0.42, half_height: 0.5}, body: %{life: 100}} = context
    assert context.position == enter.state.position
    assert {:ok, [_]} = Runtime.hit_contexts_in_range(pid, context.position, 0.1)
    {:ok, actor} = Player.tool_context(c.p, c.who)

    effect = %{
      actor: actor,
      target: context,
      key: MmoContracts.Action.key(c.who, 3),
      part: :torso,
      impact: %{energy_j: 600, impulse_ns: 2.0, contact_kind: :blunt}
    }

    assert {:error, :stale_life} =
             Runtime.receive_effect(pid, 1, put_in(effect.target.life_generation, c.life + 1))

    assert {:error, :stale_owner} =
             Runtime.receive_effect(pid, 1, put_in(effect.target.id, id + 1))

    assert {:error, :combat_not_permitted} =
             Runtime.receive_effect(pid, 1, put_in(effect.actor.position, {50.0, 1.0, 2.0}))

    assert {:body, %{body: %{life: 100}, source_id: 0}} = hit(c, 0, 5, 400, 0)
    assert {:body, r} = hit(c, 1, 5, 400)
    roundtrip(Session.Codec, ToolAction.message(r, c.who, 1))
    assert %{life: first_life, target_id: ^id, source_id: 20} = ToolAction.public_receipt(r)
    assert first_life < 100 and first_life > 50
    assert {:body, ^r} = hit(c, 1, 5, 400)
    assert {:area, 42, [%{body: %{life: second_life}}]} = hit(c, 2, 6, 400)
    assert second_life < first_life

    previous_level = Logger.level()
    Logger.configure(level: :info)

    log =
      try do
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          assert {:area, 42, [%{body: %{life: _}}]} = hit(c, 3, 6, 10_000)
          assert {:area, 42, [%{body: %{life: 0}}]} = hit(c, 4, 6, 10_000)
          # 只读调用排在提交后的日志和复制之后。
          assert {:ok, %{state: :dead, life: 0}} = Runtime.observe_mob(pid, 1)
        end)
      after
        Logger.configure(level: previous_level)
      end

    assert log =~ "mob_died"

    assert {:ok, %{body: %{life: 0}, action_seq: 4}} =
             Runtime.receive_effect(pid, 1, %{effect | key: MmoContracts.Action.key(c.who, 4)})

    assert {:error, :dead} =
             Runtime.receive_effect(pid, 1, %{effect | key: MmoContracts.Action.key(c.who, 5)})

    assert {:ok, %{state: :dead, died_at_ms: 600}} = Runtime.observe_mob(pid, 1)
    assert Scene.combat_targets(c.scene) == {:ok, [c.p]}
    assert Runtime.candidates(pid) == {:ok, []}
    assert Runtime.hit_contexts_in_range(pid, context.position, 1) == {:ok, []}
    assert Runtime.projectile_contexts(pid) == {:ok, []}

    # 击杀发生在第 36 拍的野怪投影后。下一次公共帧就要携带同一拍的死亡状态。
    dead = SceneServer.Body.status_code(:dead)
    life = c.life
    generation = enter.interest_generation
    tick(c)

    assert_receive {:mmo_datagram, ^local,
                    %Movement.Snapshot{
                      server_tick: 36,
                      records: [
                        %{
                          entity_id: ^id,
                          entity_epoch: ^runtime_epoch,
                          interest_generation: ^generation,
                          life_generation: ^life,
                          body_status: ^dead,
                          state: %{velocity: velocity}
                        }
                      ]
                    } = death}

    assert velocity == {0.0, 0.0, 0.0}
    roundtrip(Movement.Codec, death)
    tick(c.base)
    assert_receive {:mmo_datagram, ^who, %Movement.Snapshot{server_tick: 36, records: records}}
    assert Enum.any?(records, &(&1.entity_id == id and &1.body_status == dead))

    # 第 48 拍距死亡 200 ms，仍然可见。第 54 拍恰好满 300 ms。
    advance(c, 11)

    assert_receive {:mmo_datagram, ^local,
                    %Movement.Snapshot{
                      server_tick: 48,
                      records: [%{entity_id: ^id, body_status: ^dead}]
                    }}

    refute_received {:mmo_reliable, _, _, %Session.EntityLeave{entity_id: ^id}}
    advance(c, 6)
    assert_receive {:mmo_reliable, ^local, _, %Session.EntityLeave{entity_id: ^id} = leave}, 1000
    assert leave.server_tick in 54..55
    assert leave.interest_generation == generation
    roundtrip(Session.Codec, leave)
    tick(c.base)
    assert_receive {:mmo_reliable, ^who, _, %Session.EntityLeave{entity_id: ^id}}, 1000
    assert {:ok, %{state: :dead, died_at_ms: 600}} = Runtime.observe_mob(pid, 1)
  end

  @tag :corpse
  test "默认发布五秒，显式时长必须是保留期内的非负整数", c do
    assert %{corpse_publish_ms: 5_000} = Scene.observe_mobs(c.scene)

    opts = %{
      scene_id: 2,
      world_api: ReadWorld,
      world_ref: c.base.source,
      mob_env: %{},
      sovereignty_enabled: false,
      field_opts: [corpse_retain_ms: 100]
    }

    for ms <- [-1, 1.5, 101] do
      assert {:error, {%ArgumentError{}, _}} =
               Runtime.start(Map.put(opts, :corpse_publish_ms, ms))
    end

    for {config, expected} <- [{opts, 100}, {Map.put(opts, :corpse_publish_ms, 0), 0}] do
      {:ok, runtime} = Runtime.start(config)
      assert Runtime.observe(runtime).corpse_publish_ms == expected
      GenServer.stop(runtime)
    end
  end

  test "受击呼救唤醒第二只狼，真实路点驱动位移", c do
    assert {:error, :protected_area} = Scene.spawn_mob(c.scene, :wolf, {-1.0, 1.0, 2.0})
    assert {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {17.0, 1.0, 2.0})
    assert {:body, _} = hit(c, 1, 5, 60)
    advance(c, 2)

    assert {:ok, %{pos: {x, 1.0, _}, current_target: {20, 2, _}, nav_status: :ok}} =
             Scene.observe_mob(c.scene, 2)

    assert x < 17.0
  end

  @tag :closed
  test "战斗关闭拒绝两种工具", c do
    for g <- [5, 6], do: assert({:error, :combat_not_permitted} = hit(c, g, g, 60))
    assert {:ok, %{life: 100}} = Scene.observe_mob(c.scene, 1)
  end

  @tag :blocked
  test "持续阻断进入回巢，保留原作用并拒绝新击", c do
    assert {:body, r} = hit(c, 1, 5, 60)
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, t} = Runtime.hit_context(pid, 1, nil)
    {:ok, actor} = Player.tool_context(c.p, c.who)
    key = {20, 2, actor.life_generation}
    assert :ok = Scene.taunt_mob(c.scene, 1, key, actor.position, 6000)
    advance(c, 326)
    assert {:ok, %{state: :evade}} = Scene.observe_mob(c.scene, 1)
    assert {:ok, %{admission: {:error, :evading}}} = Runtime.hit_context(pid, 1, nil)

    effect = %{
      actor: actor,
      target: t,
      key: MmoContracts.Action.key(c.who, 1),
      part: r.part,
      impact: %{energy_j: 60.0, impulse_ns: 2.0, contact_kind: :blunt}
    }

    assert {:ok, ^r} = Runtime.receive_effect(pid, 1, effect)
    assert {:error, :evading} = hit(c, 2, 6, 60)
  end

  @tag :fault
  test "一次只读失败不击穿 Scene 与 Player", c do
    advance(c, 2)
    assert Process.alive?(c.scene) and Process.alive?(c.p)

    assert {:ok,
            %{nav_status: {:unavailable, {:world_error, {:page_load_failed, :readonly_check}}}}} =
             Scene.observe_mob(c.scene, 1)

    assert Player.observe(c.p).active
  end

  test "Runtime 异常退出撤下目标，玩家继续在线", c do
    advance(c, 2)
    tick(c)
    id = c.id
    assert_receive {:mmo_reliable, _, _, %Session.EntityEnter{entity_id: ^id}}, 1000
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    Process.exit(pid, :kill)
    assert_receive {:mmo_reliable, _, _, %Session.EntityLeave{entity_id: ^id}}, 1000
    assert Scene.observe_mobs(c.scene) == {:error, :invalid_state}
    assert Player.observe(c.p).active
    assert Runtime.receive_effect(pid, 1, %{}) == {:error, :invalid_state}
  end

  test "移交后威胁与一跳呼救用实体代次，回执用会话代次", c do
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {12.0, 1.0, 2.0})
    {:ok, actor} = Player.tool_context(c.p, c.who)
    assert actor.entity_epoch == 2
    identity = %{c.who | session_epoch: 28}
    actor = %{actor | identity: identity, entity_epoch: 9, life_generation: 1}
    {:ok, target} = Runtime.hit_context(pid, 1, nil)

    hit = %{
      actor: actor,
      target: target,
      key: MmoContracts.Action.key(identity, 11),
      part: :torso,
      impact: %{energy_j: 60.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, %{source_session: 28} = r} = Runtime.receive_effect(pid, 1, hit)

    for tick <- [36, 42, 48] do
      GenServer.cast(
        pid,
        {:scene_tick, tick, div(tick * 1000, 60), 1, [%{key: {20, 9, 1}, pos: actor.feet}],
         :local, div(tick * 1_000_000, 60)}
      )

      assert {:ok, %{current_target: {20, 9, 1}}} = Runtime.observe_mob(pid, 1)
      assert {:ok, %{current_target: {20, 9, 1}}} = Runtime.observe_mob(pid, 2)
    end

    assert {:ok, ^r} = Runtime.receive_effect(pid, 1, hit)
  end

  defp roundtrip(codec, message) do
    assert {:ok, bytes} = codec.encode(message)
    assert {:ok, ^message} = codec.decode(IO.iodata_to_binary(bytes))
  end

  test "停顿期间 Scene 保持推进，只留最新待处理拍", c do
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    before = Scene.observe_mobs(c.scene)
    :sys.suspend(pid)

    try do
      for _ <- 1..56, do: tick(c)
    after
      :sys.resume(pid)
    end

    await(fn -> Scene.observe_mobs(c.scene).server_tick == 90 end)
    after_tick = Scene.observe_mobs(c.scene)
    assert after_tick.tick_count == before.tick_count + 2
    assert after_tick.dropped_ticks == 8
  end

  test "范围查询只返回球内活体，含垂直距离", c do
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {5.0, 65.0, 2.0})
    assert {:ok, [%{player: {:mob, ^pid, 1}}]} = Runtime.hit_contexts_in_range(pid, {5, 1, 2}, 5)
    assert {:body, %{body: %{life: 0}}} = kill_mob(c, 1, 5)
    assert {:ok, []} = Runtime.hit_contexts_in_range(pid, {5, 1, 2}, 5)
  end

  @tag :mob_protection
  test "启用主权后即使两个注册进程均缺失也拒绝刷怪，跳过日志保留原始编号", c do
    refute Process.whereis(WorldServer.Sovereignty)
    refute Process.whereis(WorldServer.Supervisor)

    clock = :atomics.new(1, [])

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 3,
           scene_epoch: 7,
           world_ref: c.base.source,
           world_api: ReadWorld,
           config: c.base.config,
           clock: {Clock, clock},
           sovereignty_enabled: true
         ]},
        id: :missing_sovereignty
      )

    await(fn -> Scene.observe(scene).initialized end)

    spec = %{
      id: "city_edge",
      species_id: :deer,
      anchor: {5, 1, 2},
      radius_m: 0,
      max_alive: 1,
      respawn_delay_ms: 1000,
      pack_id: nil
    }

    :ok = Scene.put_mob_territory(scene, spec)

    {stats, log} =
      ExUnit.CaptureLog.with_log(fn ->
        advance(%{scene: scene, clock: clock}, 6)
      end)

    assert %{territories: 1, total_mobs: 0} = stats
    assert log =~ ~s("event":"mob_spawn_skipped")
    assert log =~ ~s("territory_id":"city_edge")
    assert log =~ "sovereignty_error"
  end

  @tag :mob_protection
  test "地块读取与主权共用 500 ms 预算，权威进程阻塞时及时退出", c do
    # 现役入口直连 World。第一笔读地块成功后暂停同一权威，下一笔必须在期限内明确失败。
    zone = fn world, _ ->
      :ok = :sys.suspend(world)
      {:error, :unavailable}
    end

    {:ok, runtime} =
      Runtime.start(%{
        scene_id: 2,
        scene_epoch: 7,
        world_api: VoxelRegion.World,
        world_ref: c.world,
        sovereignty_enabled: true,
        mob_env: %{zone_fn: zone}
      })

    try do
      spawn_one = fn -> Runtime.spawn(runtime, :deer, {5, 1, 2}, []) end
      {us, result} = :timer.tc(spawn_one)

      # 另留 150 ms 给调度、日志和调用者收信，能区分两次 500 ms 或默认 5 s 等待。
      assert us < 650_000
      assert {:unavailable, {:sovereignty_error, _}} = result
      {us, result} = :timer.tc(spawn_one)
      assert us < 650_000
      assert {:unavailable, {:world_error, :timeout}} = result
      assert Runtime.observe(runtime).total_mobs == 0
    after
      :sys.resume(c.world)
      GenServer.stop(runtime)
    end
  end

  test "刷怪查询退出或限时未回复都明确拒绝且保留运行时", c do
    before = Scene.observe_mobs(c.scene)

    assert {:unavailable, {:world_error, {:exit, :readonly_exit}}} =
             Scene.spawn_mob(c.scene, :wolf, {-2, 1, 1})

    assert {:unavailable, {:world_error, :timeout}} = Scene.spawn_mob(c.scene, :wolf, {-3, 1, 1})
    assert Scene.observe_mobs(c.scene) == before
    assert Player.observe(c.p).active
  end

  test "独立冷启动的两个 BEAM 不重复分配首个 runtime_epoch" do
    script = """
    {:ok, pid} = SceneServer.Mob.Runtime.start(%{scene_id: 2, world_api: nil,world_ref: nil,mob_env: %{},sovereignty_enabled: false})
    IO.write(SceneServer.Mob.Runtime.observe(pid).runtime_epoch)
    GenServer.stop(pid)
    """

    epochs =
      for _ <- 1..2 do
        {out, 0} =
          System.cmd("elixir", [
            "--erl",
            "+S 2:2",
            "-pa",
            Application.app_dir(:scene_server, "ebin"),
            "-e",
            script
          ])

        String.to_integer(out)
      end

    assert Enum.uniq(epochs) == epochs
  end

  @tag attack: true, pos: {4.25, 1.0, 2.0}
  test "同场重建首击作用键不同，玩家真实快照恢复后两次均受伤", c do
    pid = begin_attack(c)
    advance(c, 18)
    await_settlement(pid)
    saved = Player.body_snapshot(c.p)
    assert Snapshot.decode!(Snapshot.encode(saved)) == saved
    [old_key] = Map.keys(saved.effect_receipts)
    assert {:mob_attack, 2, _, 1, 1} = old_key
    first = life(c)
    assert first < 100
    :ok = Scene.leave(c.scene, c.who)
    who = %{c.who | session_epoch: 3}
    {player, start} = join(c, who, 20, "甲", "player")
    ready(c, who, player, start)
    advance(c, 32)
    assert Player.body_snapshot(player).effect_receipts == saved.effect_receipts
    actor = Player.observe(player)
    {:ok, ctx} = Player.hit_context(player)
    {x, y, z} = ctx.position
    foot = {x, y - ctx.profile.half_height, z}
    key = {20, actor.entity_epoch, actor.life_generation}

    opts = %{
      scene_id: 2,
      scene_epoch: 7,
      world_api: ReadWorld,
      world_ref: c.base.source,
      sovereignty_enabled: false,
      replication: self(),
      mob_env: %{},
      combat_scope: ctx.scope
    }

    {:ok, fresh} = Runtime.start(opts)

    try do
      {:ok, 1} = Runtime.spawn(fresh, :wolf, {4.25, 1.0, 2.0}, [])
      :ok = Runtime.taunt(fresh, 1, key, foot, 3000)
      :erlang.trace(fresh, true, [:receive])

      for tick <- [6, 12, 18, 24] do
        GenServer.cast(
          fresh,
          {:scene_tick, tick, div(tick * 1000, 60), 1,
           [%{key: key, pos: foot, player_pid: player}], :local, div(tick * 1_000_000, 60)}
        )
      end

      await_settlement(fresh)
      keys = Map.keys(Player.body_snapshot(player).effect_receipts)
      assert [{:mob_attack, 2, epoch, 1, 1}] = keys -- [old_key]
      assert epoch != elem(old_key, 2)
      assert life(%{c | p: player}) < first
    after
      GenServer.stop(fresh)
    end
  end

  test "同配置重建后旧生命句柄不能击中新实例", c do
    opts = %{
      scene_id: 2,
      scene_epoch: 7,
      world_api: ReadWorld,
      world_ref: c.base.source,
      sovereignty_enabled: false,
      replication: self(),
      mob_env: %{},
      combat_scope: {{-20, -20, -20}, {20, 20, 20}}
    }

    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, old} = Runtime.hit_context(pid, 1, nil)
    {:ok, actor} = Player.tool_context(c.p, c.who)
    {:ok, fresh} = Runtime.start(opts)

    try do
      {:ok, 1} = Runtime.spawn(fresh, :wolf, {5.0, 1.0, 2.0}, [])
      {:ok, current} = Runtime.hit_context(fresh, 1, nil)
      assert current.id == old.id
      refute current.identity == old.identity

      hit = %{
        key: MmoContracts.Action.key(c.who, 1),
        actor: actor,
        target: old,
        part: :torso,
        impact: %{energy_j: 60.0, impulse_ns: 0.0, contact_kind: :blunt}
      }

      assert {:error, :stale_life} = Runtime.receive_effect(fresh, 1, hit)
    after
      GenServer.stop(fresh)
    end
  end

  test "超时排队的工具受击在恢复后不扣血、不登记回执", c do
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, target} = Runtime.hit_context(pid, 1, nil)
    {:ok, actor} = Player.tool_context(c.p, c.who)

    hit = %{
      key: MmoContracts.Action.key(c.who, 7),
      actor: actor,
      target: target,
      part: :torso,
      impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    :ok = :sys.suspend(pid)

    result =
      try do
        Runtime.receive_effect(pid, 1, hit, 50)
      after
        :ok = :sys.resume(pid)
      end

    assert {:ok, %{life: 100, threat_top: []}} = Scene.observe_mob(c.scene, 1)
    assert result == {:error, :timeout}
    advance(c, 2)
    assert {:ok, %{life: 100}} = Scene.observe_mob(c.scene, 1)
    assert {:ok, %{body: %{life: hurt_life}}} = Runtime.receive_effect(pid, 1, hit)
    assert hurt_life < 100
    assert {:ok, %{life: ^hurt_life}} = Scene.observe_mob(c.scene, 1)
  end

  @tag skill: true, attack: true, fantasy: "ember_drake", anchor_x: 15.0, far_member: true
  test "幼龙吐息只可靠通知可见观察者，命中升温且受伤", c do
    who = c.who
    id = c.id
    {_, far} = join_member(c, 22, "player", 86.0)

    assert_receive {:mmo_reliable, ^who, 1,
                    %Session.EntityEnter{entity_id: ^id, entity_epoch: epoch}},
                   1000

    {:ok, before_hit} = Player.hit_context(c.p, 20)
    taunt_player(c)

    advance(c, 6)
    assert {:ok, %{action: "fire_breath"}} = Scene.observe_mob(c.scene, 1)

    assert_receive {:mmo_reliable, ^who, 1,
                    %Movement.ActionCue{
                      identity: ^who,
                      entity_id: ^id,
                      entity_epoch: ^epoch,
                      action_id: "attack_breath",
                      phase: 1,
                      cue_seq: 1,
                      duration_ms: 900
                    } = cue},
                   1000

    assert cue.life_generation == c.life
    advance(c, 54)

    assert_receive {:mmo_reliable, ^who, 1,
                    %Movement.ActionCue{entity_id: ^id, phase: 2, cue_seq: 2, duration_ms: 650} =
                      release},
                   1000

    assert release.server_tick == cue.server_tick + 54
    await(fn -> life(c) < before_hit.body.life end)
    assert {:ok, after_hit} = Player.hit_context(c.p, 20)
    assert after_hit.tissue_k > before_hit.tissue_k

    await(fn ->
      {:ok, mob} = Scene.observe_mob(c.scene, 1)
      is_integer(mob.last_combat_contact_ms)
    end)

    Replication.observe(Scene.observe(c.scene).replication_pid)
    refute_received {:mmo_reliable, ^far, _, %Movement.ActionCue{}}
  end

  for mode <- [:stagger, :kill] do
    @tag skill: true, attack: true, pos: {4.25, 1.0, 2.0}
    test "前摇受击 #{mode} 硬直或死亡可靠取消", c do
      id = c.id
      who = c.who
      advance(c, 8)
      assert_receive {:mmo_reliable, ^who, 1, %Session.EntityEnter{entity_id: ^id}}, 1000
      taunt_player(c)

      advance(c, 6)

      assert_receive {:mmo_reliable, ^who, 1,
                      %Movement.ActionCue{
                        entity_id: ^id,
                        phase: 1,
                        cue_seq: 1,
                        action_id: "attack"
                      }},
                     1000

      {:body, %{body: %{life: life}}} =
        if unquote(mode) == :kill, do: kill_mob(c, 1, 5), else: hit(c, 1, 5, 600)

      assert life == 0 == (unquote(mode) == :kill)

      assert_receive {:mmo_reliable, ^who, 1,
                      %Movement.ActionCue{entity_id: ^id, phase: 3, cue_seq: 2, duration_ms: 0}},
                     1000
    end
  end

  @tag skill_review: true, climate: true, attack: true, fantasy: "ember_drake", anchor_x: 15.0
  test "开启气候后，吐息经过玩家身体积分产生可见烧伤", c do
    who = c.who
    {:ok, before_hit} = Player.hit_context(c.p, 20)
    refute List.keymember?(before_hit.body.injuries, "trauma.thermal.burn", 0)
    taunt_player(c)
    advance(c, 6)
    assert {:ok, %{action: "fire_breath"}} = Scene.observe_mob(c.scene, 1)
    advance(c, 54)
    await(fn -> life(c) < before_hit.body.life end)

    await(
      fn ->
        {:ok, ctx} = Player.hit_context(c.p, 20)
        List.keymember?(ctx.body.injuries, "trauma.thermal.burn", 0)
      end,
      1500
    )

    {:ok, after_hit} = Player.hit_context(c.p, 20)
    assert after_hit.tissue_k > before_hit.tissue_k

    # 机械伤在接纳当拍推送，烧伤在热积分后另发。按权威身体步匹配，不能把第一条非空伤表当烧伤。
    assert_burn(who, System.monotonic_time(:millisecond) + 1000)
  end

  defp assert_burn(who, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))
    assert_receive {:mmo_reliable, ^who, 1, %Session.BodyState{injuries: injuries}}, remaining

    unless Enum.any?(injuries, &(&1.tag == "trauma.thermal.burn" and &1.severity > 0)),
      do: assert_burn(who, deadline)
  end
end
