defmodule VoxelRegion.MagicSkyLightningTest do
  @moduledoc """
  只测试。真实 World 使用发布配方向下释放导电结构。通过热电石的开路读数，
  区分世界中实际发生的热电变化与单纯的光柱表现。角色授权和时钟使用测试替身。
  同一射线对照不同形成锚。投射物后端只记录交付，不模拟其他角色接触或移动。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{TestSupport, World}
  alias VoxelRegion.Magic.{Catalog, Momentum, Program}
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @fixtures Path.expand("fixtures/combustion", __DIR__)
  @materials "b4d8bf35d98ca527df900e049878795ffc6428f51a71f7a14ca2b0a55158607f.json"
  @cid 1001
  @box {{0, 0, 0}, {3, 12, 3}}
  @sink {1, 0, 1}

  @doc "共用测试时钟的同一时间线，服务器时间接口的单位为微秒。"
  def now(clock), do: WorldClock.now(clock) * 1_000

  defmodule Backend do
    @moduledoc "施法者身份取每例独立的测试进程，异步交付直接发回该进程。"
    def deliver(hit), do: send(hit.actor.identity, {:delivered, hit})

    def poll(shots, clock, :static) do
      now = MmoContracts.ServerTime.server_us(clock)

      for {id, shot} <- shots do
        age = (now - shot.t0_us) / 1.0e6
        {id, shot.age_s, {:sample, age, shot.projectile_source, nil, now}}
      end
    end
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "sky_lightning_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    prefabs = Path.join(root, "prefabs")
    File.mkdir_p!(prefabs)
    clock = start_supervised!({WorldClock, 1_000_000})

    opts = [
      name: nil,
      root: root,
      observer: self(),
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: Source,
      log: Log,
      clock: {WorldClock, clock},
      server_clock: {__MODULE__, clock},
      projectile_backend: Backend,
      prefab_catalog_path: prefabs,
      property_catalog_path: Path.join(@fixtures, @materials),
      thermal_environment_path: Path.join(@fixtures, "environment-radiation.json"),
      magic_catalog_path: Catalog.published_path()
    ]

    w = start_supervised!({World, opts})
    :ok = TestSupport.activate_simulation(w, @box)

    # 角色脚下独立一格，施法废热不会触及实验样本。沿 Y 轴放两块间隔石格，
    # 下方为开路的铜—热电石—电阻合金。三种材料开始时均处于环境温度。
    assert {:ok, _} =
             World.apply_edits(w, [
               {{0, 5, 1}, 11},
               {{1, 4, 1}, 11},
               {{1, 2, 1}, 11},
               {{1, 0, 0}, 24},
               {@sink, 43},
               {{1, 0, 2}, 40}
             ])

    actor = %{
      cid: @cid,
      gate: self(),
      identity: self(),
      life_generation: 1,
      position: {0.5625, 6.0, 1.5625},
      refresh: &Actor.tool_context/2,
      eye: {0.5625, 7.5, 1.5625},
      feet: {0.5625, 6.0, 1.5625},
      tick_us: 16_667,
      controller: :player
    }

    actor = Map.put(actor, :player, start_supervised!({Actor, actor}))
    assert {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), actor.identity})
    %{w: w, actor: actor, clock: clock, catalog: Catalog.load(Catalog.published_path())}
  end

  defp preset(c, id), do: Enum.find(c.catalog.presets, &(&1.id == id)).program

  defp launch(c, program, aim \\ %{}) do
    # 视线与竖直方向有夹角。若错误沿用手边或准星方向，起点与落点均不符。
    norm = :math.sqrt(29.0)

    query = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: {2 / norm, -5 / norm, 0.0},
      micro: {12, 39, 12},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    query = Map.merge(query, aim)
    assert {:ok, %{material: 11} = hit} = World.tool_intent(c.w, c.actor, query)

    request =
      hit
      |> Map.take([:micro, :granularity, :incarnation, :owner, :material])
      |> Map.merge(%{
        request_id: 2,
        client_intent_seq: 2,
        logical_scene_id: 1,
        action: 1,
        catalog_digest: c.catalog.digest,
        direction: query.direction,
        program: program
      })

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, TestSupport.tiles(@box), self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000
    actor = Map.merge(c.actor, %{received_us: now(c.clock), clock_node: node()})
    assert {:ok, %{outcome: nil}} = TestSupport.spell(c.w, actor, request)
    birth()
  end

  defp birth do
    assert_receive {:canonical_delta, %{transaction: %{structures: entries}}}, 5_000
    assert [{id, %{caster: @cid, live: 1, massless: false} = shot}] = Map.to_list(entries)
    refute shot.velocity == {0.0, 0.0, 0.0}
    {id, shot}
  end

  for id <- ~w(fireball railgun_coin) do
    test "手边发射 #{id} 只向本次施法者交付一次精确反冲", c do
      program = preset(c, unquote(id))
      assert {:ok, %{groups: [%{shape: [shape]}]}} = Program.decode_ir(program, c.catalog)
      {{seq, 0}, shot} = launch(c, program)
      expected = Momentum.throw_recoil(shape.params["mass_g"], shot.velocity)
      caster = self()

      assert_receive {:delivered,
                      %{
                        key: {:throw_recoil, _, ^seq},
                        target: %{id: @cid, identity: ^caster, life_generation: 1},
                        impulse_ns: ^expected,
                        source_kind: 3
                      }},
                     5_000

      refute_receive {:delivered, %{key: {:throw_recoil, _, _}}}
    end
  end

  test "手边火球贴墙零时接触仍向施法者交付反冲", c do
    assert {:ok, _} = World.apply_edits(c.w, [{{1, 7, 1}, 11}])
    aim = %{direction: {1.0, 0.0, 0.0}, micro: {8, 60, 12}}
    {{seq, 0}, shot} = launch(c, preset(c, "fireball"), aim)
    assert shot.flight_s == 0.0
    assert_receive {:delivered, %{key: {:throw_recoil, _, ^seq}, target: %{id: @cid}}}, 5_000
  end

  test "格面发射有初速的火球不向施法者交付反冲", c do
    # 只把发布火球的〈握〉换成无引用的〈附〉，由正式入口解码并裁决格面。
    <<2, 1, 1, 7::16, rest::binary>> = preset(c, "fireball")
    {_, shot} = launch(c, <<2, 1, 1, 8::16, 255, rest::binary>>)
    assert shot.anchor_type == 1
    refute_receive {:delivered, %{key: {:throw_recoil, _, _}}}
  end

  test "火雨首发与后续两发都不向施法者交付反冲", c do
    {first, _} = launch(c, preset(c, "fire_rain"))

    ids =
      for emitted <- 2..3 do
        # 出生广播先于下一发计时器注册。同步读回 World，等本次结算结束再拨测试时钟。
        World.seq(c.w)
        WorldClock.advance(c.clock, 500)

        # 首发飞行约 0.80 秒。第三发等待姿态时，首发落地与新生广播顺序不固定，分别核对两笔事务。
        if emitted == 3 do
          assert_receive {:canonical_delta,
                          %{transaction: %{structures: %{^first => %{live: 2, caster: @cid}}}}},
                         5_000
        end

        {id, shot} = birth()
        assert {0.0, -1.5, 0.0} == shot.velocity
        id
      end

    assert length(Enum.uniq([first | ids])) == 3
    refute_receive {:delivered, %{key: {:throw_recoil, _, _}}}
  end

  test "天降神雷从准星落点上方生成，施法者无反冲，接触释放后热电石升温并产生开路电动势", c do
    {id, shot} = launch(c, preset(c, "sky_lightning"))
    assert %{^id => ^shot} = observe(c.w).structures
    refute_receive {:delivered, %{key: {:throw_recoil, _, _}}}
    assert :conduct in shot.coupling
    assert :flying in shot.status
    {x, y, z} = shot.origin
    assert {floor(x), floor(z)} == {1, 1}
    assert_in_delta y, 10.0, 0.26
    {vx, vy, vz} = shot.velocity
    assert_in_delta vx, 0.0, 1.0e-6
    assert_in_delta vz, 0.0, 1.0e-6
    assert vy < 0.0

    WorldClock.advance(c.clock, 100)

    assert_receive {:canonical_delta,
                    %{transaction: %{structures: %{^id => %{live: 2, rest: {rx, ry, rz}}}}}},
                   5_000

    assert {floor(rx), floor(rz)} == {1, 1}
    assert_in_delta ry, 1.0, 0.26
    hit_state = observe(c.w)
    refute Map.has_key?(hit_state.structures, id)
    assert hit_state.thermal.sources[@sink].remaining_j > 0

    # 第一笔消耗有限热源。电路按提交前温度求解，下一笔才能读到新温差。
    heated = commit(c.w)
    assert heated.temperature_kelvin > 293.15
    measured = commit(c.w)
    assert measured.source_emf_v > 0.0
    assert_in_delta measured.source_current_a, 0.0, 1.0e-9
  end

  defp observe(world), do: TestSupport.observe(world, [@cid], TestSupport.tiles(@box))

  defp commit(world) do
    previous = World.seq(world)
    send(world, :thermal_commit)
    assert_receive {:canonical_delta, %{transaction_seq: seq}} when seq > previous, 5_000

    row = Enum.find(Map.values(observe(world).damage), &(&1.micro == {8, 0, 8}))
    assert %{material: 43} = row
    row
  end
end
