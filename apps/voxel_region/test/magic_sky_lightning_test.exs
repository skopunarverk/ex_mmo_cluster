defmodule VoxelRegion.MagicSkyLightningTest do
  @moduledoc """
  只测试。真实 World 使用发布配方向下释放导电结构。通过热电石的开路读数，
  区分世界中实际发生的热电变化与单纯的光柱表现。角色授权和时钟使用测试替身。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{TestSupport, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @fixtures Path.expand("fixtures/combustion", __DIR__)
  @materials "b4d8bf35d98ca527df900e049878795ffc6428f51a71f7a14ca2b0a55158607f.json"
  @cid 1001
  @box {{0, 0, 0}, {3, 12, 3}}
  @sink {1, 0, 1}

  @doc "共用测试时钟的同一时间线，服务器时间接口的单位为微秒。"
  def now(clock), do: WorldClock.now(clock) * 1_000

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
      source: Source,
      log: Log,
      clock: {WorldClock, clock},
      server_clock: {__MODULE__, clock},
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
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {0.5625, 7.5, 1.5625},
      feet: {0.5625, 6.0, 1.5625},
      tick_us: 16_667,
      controller: :player
    }

    actor = Map.put(actor, :player, start_supervised!({Actor, actor}))
    assert {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), actor.identity})
    %{w: w, actor: actor, clock: clock}
  end

  test "天降神雷从准星落点上方生成，接触释放后热电石升温并产生开路电动势", c do
    catalog = Catalog.load(Catalog.published_path())
    assert %{program: program} = Enum.find(catalog.presets, &(&1.id == "sky_lightning"))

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

    assert {:ok, %{material: 11} = hit} = World.tool_intent(c.w, c.actor, query)

    request =
      hit
      |> Map.take([:micro, :granularity, :incarnation, :owner, :material])
      |> Map.merge(%{
        request_id: 2,
        client_intent_seq: 2,
        logical_scene_id: 1,
        action: 1,
        catalog_digest: catalog.digest,
        direction: query.direction,
        program: program
      })

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, TestSupport.tiles(@box), self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000
    actor = Map.merge(c.actor, %{received_us: now(c.clock), clock_node: node()})
    assert {:ok, %{outcome: nil}} = TestSupport.spell(c.w, actor, request)
    assert [{id, %{caster: @cid, live: 1} = shot}] = Map.to_list(observe(c.w).structures)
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
