Code.require_file("../../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
Code.require_file("../../../../voxel_region/test/item_case.exs", __DIR__)

defmodule SceneServer.Movement.BeaconTravelTest do
  @moduledoc """
  只测试：传送信标出发（Voxim `Docs/Gameplay/Beacon.md`）的角色 owner 侧，经真实流送 Scene + Player。

  世界与入场同 `ReviveRelocationTest`（y = 500 一层地面，出生柱 (40, 558, 40)，碰撞窗口半径 1 tile）；本进程扮 World：
  收到 Player 发来的 `{:prepare_beacon …}` / `{:commit_beacon …}` 后按场景回 `{:beacon_prepared …}` / `{:beacon_committed …}`。
  期望（独立依据）：

  - 放行后落点在当前窗口里（半径 1 tile 的窗口覆盖整个 3×3 tile 世界）：不请求新窗口，Relocate 的 apply_tick =
    放行时模拟 tick + 1；落脚点 = 落点探针 x/z 不变、y 与出生点相同（同一胶囊、同一层地面），回执 `{:ok, 0}` 恰好一次。
    落点在窗口外时走复活同一条流送路径（`ReviveRelocationTest` 覆盖）。
  - 读条中按 +x 走，离起点超过 0.25 m 即回 `{:error, :beacon_moved}`，不发结束校验、不瞬移。
  - 结束校验拒绝（目的核心已失）照实回原因，不瞬移，动作槽释放。

  徒手分选（Voxim `Docs/Items.md` §3.2，0x7F action 6 / 7）与信标共用同一读条；本进程同样扮 World 收 `{:prepare_sort …}` /
  `{:commit_sort …}`。World 只在结束校验时提交（`ore_sort_world_test` 核对扣料与产物），所以“没发结束校验”即“没有新事务、不扣料”：

  - 放行：结束校验的事务 seq 原样回执一次，动作槽释放、原地不瞬移。
  - 读条中再发分选或信标、或以不大于上次的 client_intent_seq 重放：`cast_too_soon`，不发新的开始校验。
  - 读条中走开 0.25 m 以上、或 action 7 取消：回 `cast_cancelled`，不发结束校验；没有可取消的分选时取消回 `already_released`。

  施法前摇（魔法 v2 切片 6，设计 §5.5 打断行；决策稿 §6.1、§13 P6-1、Q6-4、Q6-5）与读条同一打断距离，本进程同样扮 World
  收 `{:player_spell_request …}`、回 `{:cast_prepared …}`（计划带各步时长）：

  - 前摇中按 +x 走开 0.25 m 以上：Player 发 `{:cancel_cast, key, :interrupted_moved, k}`，k 按已流逝时间对照各步时长求出；
    不自己回等待方，World 的结账回复经它原样转交一次。
  - 受到工具冲击（Body 新增创伤）即以 `interrupted_wounded` 打断；投射物热（不改创伤）不打断（Q6-5 手感项，8b 实跑请用户确认，见决策稿 §11.3 #30）。
  """
  use ExUnit.Case, async: false
  alias SceneServer.Movement.{Scene, Player}
  alias MmoContracts.{Session, Movement, Voxel}

  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_ref, _pid, _delay), do: :ok
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, message),
      do: send(pid, {:reliable, identity, purpose, message})

    def datagram(pid, identity, message), do: send(pid, {:datagram, identity, message})
    def close(pid, identity, reason), do: send(pid, {:closed, identity, reason})
  end

  defmodule Source do
    use MmoTest.WorldAuthorityDouble
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, opts}
    def authority_ref(pid), do: pid

    def canonical_snapshot_and_subscribe(pid, box, subscriber, ref, _include_chunks \\ true),
      do: GenServer.call(pid, {:canonical_snapshot, box, subscriber, ref, true})

    def ensure(_state, _level, _region), do: :ok

    def world_call({:canonical_snapshot, box, subscriber, ref, _}, _, state) do
      send(
        subscriber,
        {:canonical_snapshot, ref, SceneServer.Movement.BeaconTravelTest.snapshot(box)}
      )

      {:reply, :ok, state}
    end

    def handle_info({:simulation_windows, source, _boxes, ref}, state) do
      send(source, {:simulation_windows_result, ref, :ok})
      {:noreply, state}
    end

    def handle_info(message, state) do
      send(state.owner, {:authority, message})
      {:noreply, state}
    end
  end

  @landing {70.5, 558.0, 40.5}

  # y = 500 一层地面（同 ReviveRelocationTest）；y = 250 另一层，只在请求盒覆盖 y tile 3 时出现（“更低的窗口”用例）。
  def snapshot({{x0, y0, z0}, {x1, y1, z1}} = box) do
    layer = fn h ->
      for _z <- 0..15,
          cy <- 0..15,
          _x <- 0..15,
          into: <<>>,
          do: <<if(cy == rem(h, 16), do: 1, else: 0)>>
    end

    floors = %{31 => layer.(500), 15 => layer.(250)}

    chunks =
      for x <- (x0 * 4)..(x1 * 4 - 1),
          y <- (y0 * 4)..(y1 * 4 - 1),
          z <- (z0 * 4)..(z1 * 4 - 1),
          Map.has_key?(floors, y),
          do: %Voxel.ChunkOccupancy{
            coord: {x, y, z},
            n: 16,
            scale_m: 1.0,
            origin_m: {x * 16.0, y * 16.0, z * 16.0},
            cells: floors[y]
          }

    %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: elem(box, 0),
      l0_max_exclusive: elem(box, 1),
      chunks: chunks,
      regions: for(x <- x0..(x1 - 1), y <- y0..(y1 - 1), z <- z0..(z1 - 1), do: {{x, y, z}, <<>>})
    }
  end

  # bottom：场景最低 y tile；移动范围下沿与出生下限都取该 tile 底 + 16 m（青岚这两者远低于出生窗口）。
  # extra：追加的配置键（伤口用例给 `test_combat_bounds_m`，否则本场禁伤、作用被 Harm 拒绝）。
  defp config(bottom, extra) do
    path = Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)

    profile =
      File.read!(path) |> Jason.decode!() |> Map.fetch!("profile") |> Map.put("fixed_hz", 60)

    floor_y = bottom * 64 + 16.0

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, bottom, -1],
      "l0_max_exclusive" => [2, 10, 2],
      "travel_min_m" => [-48.0, floor_y, -48.0],
      "travel_max_exclusive_m" => [112.0, 624.0, 112.0],
      "spawn_probes_m" => [[40.0, 558.0, 40.0]],
      "spawn_min_y_m" => floor_y,
      "profile" => profile,
      "collision_window_radius_tiles" => 1
    }
    |> Map.merge(extra)
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

  defp wait(fun, attempts \\ 4000) do
    if value = fun.(),
      do: value,
      else:
        (
          assert(attempts > 0)
          Process.sleep(1)
          wait(fun, attempts - 1)
        )
  end

  defp tick(ctx, tick) do
    :atomics.put(ctx.clock, 1, div(tick * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    wait(fn -> Scene.observe(ctx.scene).tick >= tick end)
  end

  defp step(ctx, p, seq, axis_x) do
    frame = %Movement.InputFrame{
      input_seq: seq,
      axis_x: axis_x,
      axis_z: 0,
      yaw: 0,
      action_flags: 0
    }

    Player.input(p, identity(), %Movement.InputBatch{identity: identity(), frames: [frame]})
    tick(ctx, seq + ctx.origin - 1)
    wait(fn -> Player.observe(p).processed_input_seq == seq end)
  end

  # 入场、就绪，原地站 4 帧。
  defp enter(bottom \\ 7, extra \\ %{}) do
    clock = :atomics.new(1, signed: true)
    source = start_supervised!({Source, %{owner: self()}})
    MmoTest.WorldAuthorityDouble.register_local(source)
    body_store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_ref: source,
           config: config(bottom, extra),
           clock: {Clock, clock},
           sink: Sink,
           body_store: {MmoTest.BodyStore, store: body_store},
           world_api: Source
         ]}
      )

    wait(fn -> Scene.observe(scene).initialized end)
    ctx = %{scene: scene, clock: clock}
    {:ok, p} = Scene.join(scene, identity(), %{id: 20}, self())
    tick(ctx, 1)
    assert_receive {:reliable, _, :control, %Session.SessionStart{} = start}, 2000
    Player.time_probe(p, identity(), %Session.TimeProbe{request_id: 1, client_send_us: 1})
    %{baseline: {seq, revision}} = :sys.get_state(p)
    Player.ready(p, identity(), seq, revision)
    tick(ctx, 3)
    assert_receive {:reliable, _, :control, %Session.InputStart{origin_tick: origin}}, 2000
    ctx = Map.put(ctx, :origin, origin)
    tick(ctx, origin - 1)
    wait(fn -> Player.observe(p).simulation_tick == origin - 1 end)
    for seq <- 1..4, do: step(ctx, p, seq, 0)
    {ctx, p, start}
  end

  defp depart(p, from \\ "qinglan", to \\ "ruyuan", seq \\ 50) do
    ref = make_ref()

    request = %{
      request_id: 3,
      client_intent_seq: seq,
      logical_scene_id: 1,
      from: from,
      to: to
    }

    Player.beacon_travel(p, identity(), request, {self(), ref})
    assert_receive {:authority, {:prepare_beacon, key, actor, ^request}}, 2000
    assert actor.cid == 20 and actor.position == Player.observe(p).state.position
    {ref, key, request}
  end

  defp craft_world do
    alias VoxelRegion.World

    root =
      Path.join(System.tmp_dir!(), "craft_#{System.pid()}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    # 碰撞继续使用 Scene 夹具，制作消息原样转给真实 World。
    path = Path.expand("../../../../../deploy/gameplay/qinglan/properties.json", __DIR__)

    env =
      Path.expand(
        "../../../../voxel_region/test/fixtures/combustion/environment-radiation.json",
        __DIR__
      )

    world =
      start_supervised!(
        {World,
         world_profile: VoxelRegion.TestSupport.isolated_profile(),
         source: VoxelRegion.TestSupport.Source,
         root: root,
         name: nil,
         observer: self(),
         log: VoxelRegion.OverlayLog.File,
         property_catalog_path: path,
         thermal_environment_path: env,
         production_materials: [11, 19, 24]}
      )

    {world, root}
  end

  test "制作占用动作槽，走开取消且不扣料，静止才提交" do
    alias VoxelRegion.World
    {world, _} = craft_world()
    {:ok, _} = World.material_supply(world, 20, "pick", %{11 => 16 * 4096, 19 => 8 * 4096})
    initial = World.material_balances(world, 20)
    {ctx, p, _} = enter()
    request = %{request_id: 1, item_id: 1, slots: [{"head", 11}]}
    ref = make_ref()
    Player.craft_item(p, identity(), request, {self(), ref})
    assert_receive {:authority, {:prepare_craft, key, _, _} = prepare}, 2000
    send(world, prepare)
    wait(fn -> match?(%{phase: :windup}, :sys.get_state(p).action) end)
    {x, _, _} = Player.observe(p).state.position

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^ref, {:error, :cast_cancelled}}
    assert elem(Player.observe(p).state.position, 0) - x > 0.25
    refute_receive {:authority, {:commit_craft, ^key, _, _}}, 0
    assert World.material_balances(world, 20) == initial
    Player.craft_item(p, identity(), %{request | request_id: 2}, {self(), ref})
    assert_receive {:authority, {:prepare_craft, k, _, _} = next}, 2000
    send(world, next)
    refute_receive {:authority, {:commit_craft, ^k, _, _}}, 1800
    assert_receive {:authority, {:commit_craft, ^k, _, _} = commit}, 2000
    send(world, commit)
    assert_receive {^ref, {:ok, %{count: 1}}}
    assert [%{item_id: 1, count: 1}] = World.item_balances(world, 20)
    assert Enum.all?(World.material_balances(world, 20), &(&1.balance == 0))
  end

  test "溜槽分选使用 World 确认的半时长" do
    {_, p, _} = enter()

    Player.ore_sort(
      p,
      identity(),
      %{client_intent_seq: 60, material: 89, sluice_coord: {0, 0, 0}},
      {self(), make_ref()}
    )

    assert_receive {:authority, {:prepare_sort, key, _, _}}, 2000
    send(p, {:sort_prepared, key, {:ok, 1.5}})
    refute_receive {:authority, {:commit_sort, ^key, _, _}}, 1400
    assert_receive {:authority, {:commit_sort, ^key, _, _}}, 1000
    send(p, {:sort_committed, key, {:ok, 1}})
  end

  @tag :forge
  test "Player 的动作姿态不回调工具入口，真实 World 热提交放行并结算" do
    alias VoxelRegion.{ItemCase, TestSupport, World}
    {w, root} = craft_world()
    {_, p, _} = enter()
    {:ok, %{eye: {x, y, z}}} = Player.tool_context(p, identity())
    core = {floor(x), floor(y), floor(z) + 1}
    :ok = TestSupport.activate_simulation(w, {core, {floor(x) + 1, floor(y) + 1, floor(z) + 2}})
    {:ok, _} = World.material_supply(w, 20, "forge", %{24 => 65536, 19 => 32768})
    {:ok, _} = World.apply_edit(w, :operator, core, 24)

    :ok =
      World.thermal_experiment(w, ItemCase.heat_fixture(root, core, 68_000_000.0, 34_000_000.0))

    heat = fn ->
      send(w, :thermal_commit)
      wait(fn -> TestSupport.simulation_settled?(w) end)
    end

    heat.()
    ref = make_ref()
    req = %{request_id: 3, item_id: 2, slots: [{"head", 24}], station_coord: core}
    Player.craft_item(p, identity(), req, {self(), ref})
    assert_receive {:authority, {:prepare_craft, key, _, ^req} = prepare}, 2000
    send(w, prepare)
    assert_receive {:authority, {:start_forge, ^key, _, ^req} = mount}, 2000
    send(w, mount)
    for _ <- 1..16, do: heat.()
    assert_receive {:authority, {:commit_craft, ^key, _, ^req} = finish}, 2000

    # 同一 Player 在提交前已依次投递工件进度。最后一拍只是工时已满，库存还未结算。
    owner = identity()
    assert_receive {:reliable, ^owner, :control, %Session.ForgeProgress{} = first}
    assert first.identity == owner and first.request_id == req.request_id and first.item_id == 2
    assert {first.station_x, first.station_y, first.station_z} == core
    assert first.work_ms == 0 and first.blank_kelvin < first.min_kelvin
    assert first.station_kelvin > first.blank_kelvin

    assert_receive {:reliable, ^owner, :control,
                    %Session.ForgeProgress{work_ms: 4000, required_ms: 4000} = final}

    assert final.world_seq > first.world_seq and final.blank_kelvin >= final.min_kelvin
    assert World.item_balances(w, 20) == []
    send(w, finish)
    assert_receive {^ref, {:ok, %{item_id: 2, count: 1}}}, 2000
  end

  # 另外用可控的 World 回复检查乱序与中断分支。
  defp begin_forge(player, request_id) do
    request = %{
      request_id: request_id,
      item_id: 2,
      slots: [{"head", 24}],
      station_coord: {40, 558, 41}
    }

    waiter = make_ref()
    Player.craft_item(player, identity(), request, {self(), waiter})
    assert_receive {:authority, {:prepare_craft, key, _, ^request}}
    send(player, {:craft_prepared, key, {:ok, :forge}})
    assert_receive {:authority, {:start_forge, ^key, %{player: ^player}, ^request}}
    {waiter, key}
  end

  @tag :forge
  test "热锻只接受本次工件就绪，移动撤销前一件，迟到结果与墙钟不放行" do
    {ctx, p, _} = enter()
    {first, old} = begin_forge(p, 1)

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^first, {:error, :cast_cancelled}}
    assert_receive {:authority, {:cancel_forge, ^old}}
    {second, key} = begin_forge(p, 2)
    send(p, {:forge_progress, old, %{}, 1050.0, 42})
    send(p, {:forge_ready, old, :ok})
    send(p, {:release_cast, key})
    assert %{key: ^key, phase: :windup, timer: nil} = :sys.get_state(p).action
    refute_received {:reliable, _, :control, %Session.ForgeProgress{}}
    send(p, {:forge_ready, key, :ok})
    send(p, {:forge_ready, key, :ok})
    assert_receive {:authority, {:commit_craft, ^key, %{player: ^p}, %{request_id: 2}}}
    send(p, {:craft_committed, key, {:ok, %{count: 1}}})
    assert_receive {^second, {:ok, %{count: 1}}}
    assert :sys.get_state(p).action == nil
    refute_receive {:authority, {:commit_craft, _, _, _}}, 0
  end

  @tag :forge
  test "热锻失效原样拒绝并释放槽，随后 World 退出也不遗留等待者" do
    {_, p, _} = enter()
    {first, key} = begin_forge(p, 1)
    send(p, {:forge_ready, key, {:error, :invalid_station}})
    assert_receive {^first, {:error, :invalid_station}}
    {second, _} = begin_forge(p, 2)
    refute_receive {:authority, {:cancel_forge, ^key}}, 0
    refute_receive {:authority, {:commit_craft, ^key, _, _}}, 0
    assert :ok = stop_supervised(Source)
    assert_receive {^second, {:error, :cast_cancelled}}
  end

  test "放行：落点在当前窗口里，下一个 tick 直接 Relocate 到落点柱上的地面、不请求新窗口，回执一次" do
    released(enter())
  end

  # Hello 63：大地图任意位置无源信标出发（from == ""），真实流送 Scene + Player 透传空 from 与玩家当前位置，
  # 读条完成直接 Relocate 落地；读条中走开超 0.25 m 照样打断回 :beacon_moved。
  test "大地图无源信标出发（Hello 63，from: \"\"）：远离任意信标正常读条落地 Relocate" do
    released(enter(), "")
  end

  test "大地图无源信标出发（Hello 63，from: \"\"）：读条中移动超 0.25 m 打断回 :beacon_moved" do
    {ctx, p, _} = enter()
    {ref, key, request} = depart(p, "", "ruyuan", 51)
    assert request.from == ""
    send(p, {:beacon_prepared, key, {:ok, 30.0}})
    origin = Player.observe(p).state.position

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^ref, {:error, :beacon_moved}}, 2000
    {x0, _, _} = origin
    {x1, _, _} = Player.observe(p).state.position
    assert x1 - x0 > 0.25
    refute_receive {:authority, {:commit_beacon, _, _, _}}, 50
    refute_receive {:reliable, _, :voxel, %Voxel.Relocate{}}, 0
  end

  # Hello 63 跨世界浮空岛无源信标出发：真实流送 Scene + Player 挂载 FloatingIslandBridge 后，
  # 远离任何信标直接发 from: "" → to: "galaxia:skybridge_gate"，经桥接跳过源信标、免调谐校验公共信标并完成 Relocate 落地。
  test "浮空岛无源信标出发（Hello 63，from: \"\" → galaxia:skybridge_gate）：真实 Scene + Player 远程登岛且非公共信标拒未调谐" do
    test_pid = self()
    # 落点在岛域内，出生点在外，沿用真实岛域判定。
    {:ok, island} =
      MmoContracts.FloatingIsland.galaxia_default(%{
        envelope: %{shape: :cylinder, radius_m: 16, min_y: -32, max_y: 64}
      })

    anchor = {64, 496, 32}

    # 轻量岛域 World 替身：只响应 beacon_check_destination（校验绝不调用 beacon_check_source）。
    island_world =
      start_supervised!(%{
        id: :island_world_stub,
        start:
          {Task, :start_link,
           [
             fn ->
               loop = fn loop ->
                 receive do
                   {:"$gen_call", from, {:page_request, _, {:prepare, _}}} ->
                     GenServer.reply(from, {make_ref(), Source, nil, []})
                     loop.(loop)

                   {:"$gen_call", from,
                    {:page_request, _, {:canonical_snapshot, box, pid, ref, _, _, _}}} ->
                     send(pid, {:canonical_snapshot, ref, snapshot(box)})
                     GenServer.reply(from, :ok)
                     loop.(loop)

                   {:"$gen_call", from,
                    {:page_request, _req, {:beacon_check_destination, cid, id, opts}}} ->
                     send(test_pid, {:island_dest_check, cid, id, opts})
                     check_attuned? = Keyword.get(opts, :check_attuned, true)

                     reply =
                       cond do
                         id == "skybridge_gate" and not check_attuned? ->
                           {:ok,
                            %{
                              id: "skybridge_gate",
                              core_m: {74.0625, -35.9375, -1859.9375},
                              landing:
                                MmoContracts.FloatingIsland.main_to_local(@landing, anchor),
                              windup_base_s: 0.02,
                              windup_per_km_s: 0.01
                            }}

                         id == "palmin_cathedral" and check_attuned? ->
                           {:error, :not_attuned}

                         true ->
                           {:error, :unexpected_check}
                       end

                     GenServer.reply(from, reply)
                     loop.(loop)

                   {:"$gen_call", from, {:page_request, _req, {:beacon_check_source, _, _}}} ->
                     send(test_pid, :unexpected_source_check)
                     GenServer.reply(from, {:error, :unexpected_source_check})
                     loop.(loop)
                 end
               end

               loop.(loop)
             end
           ]}
      })

    MmoTest.WorldAuthorityDouble.register_local(island_world)
    coord_name = :"Elixir.WorldServer.FloatingIsland.Galaxia"

    _coord =
      start_supervised!(%{
        id: :galaxia_coord_stub,
        start:
          {Task, :start_link,
           [
             fn ->
               Process.register(self(), coord_name)

               snap = %{
                 island_id: "galaxia",
                 active_step: 0,
                 active_anchor: anchor,
                 next_move_at_us: 0
               }

               routing = %{
                 island: island,
                 active_anchor: anchor,
                 main_world: self(),
                 island_world: island_world,
                 public_beacons: MapSet.new(["skybridge_gate"])
               }

               loop = fn loop ->
                 receive do
                   {:"$gen_call", from, {:subscribe, _pid}} ->
                     GenServer.reply(from, {:ok, snap})
                     loop.(loop)

                   {:"$gen_call", from, :routing_info} ->
                     GenServer.reply(from, routing)
                     loop.(loop)
                 end
               end

               loop.(loop)
             end
           ]}
      })

    wait(fn -> Process.whereis(coord_name) != nil end)
    {ctx, p, start} = enter()

    assert_receive {:authority, {:caster_map_entry, 20, "map_entry:join:20:1", _, _}}
    # 1. 非公共浮空岛信标：未调谐显式拒绝，且绝不触发源信标校验
    deny_ref = make_ref()

    Player.beacon_travel(
      p,
      identity(),
      %{
        request_id: 90,
        client_intent_seq: 52,
        logical_scene_id: 1,
        from: "",
        to: "galaxia:palmin_cathedral"
      },
      {self(), deny_ref}
    )

    assert_receive {:island_dest_check, 20, "palmin_cathedral", [check_attuned: true]}, 2000
    assert_receive {^deny_ref, {:error, :not_attuned}}, 2000
    refute_receive :unexpected_source_check, 50

    refute_receive {:authority, {:caster_map_entry, _, _, _, _}}, 0

    # 2. 公共登岛信标 galaxia:skybridge_gate：from: "" 跳过源信标、免调谐通过读条并完成 Relocate 落地
    ok_ref = make_ref()

    Player.beacon_travel(
      p,
      identity(),
      %{
        request_id: 91,
        client_intent_seq: 53,
        logical_scene_id: 1,
        from: "",
        to: "galaxia:skybridge_gate"
      },
      {self(), ok_ref}
    )

    assert_receive {:island_dest_check, 20, "skybridge_gate", [check_attuned: false]}, 2000
    assert_receive {:island_dest_check, 20, "skybridge_gate", [check_attuned: false]}, 2000
    assert_receive {^ok_ref, {:ok, 0}}, 2000

    assert_receive {:reliable, _, :voxel, %Voxel.Relocate{state: spawned}}, 2000
    {lx, _, lz} = @landing
    {_, ground_y, _} = start.state.position
    assert spawned.position == {lx, ground_y, lz}
    refute_receive :unexpected_source_check, 50
    refute_receive {:authority, {:prepare_beacon, _, _, _}}, 50

    step(ctx, p, 5, 0)
    {x, _, z} = Player.observe(p).state.position
    assert {x, z} == {lx, lz}
    assert_receive {:authority, {:caster_map_entry, 20, "map_entry:beacon:53:20:1", _, _}}
  end

  # 青岚驿 → 如园（出生窗口 y≈518，如园 y≈306）：落点在更低的窗口里。落脚点按新窗口的移动域向下找，不沿用首个窗口的下沿
  # （2026-10-30 青岚实跑：下沿冻结在出生窗口 449.5 m，如园窗口里判 :outside → 会话以原因 4 结束）。
  # 期望：先流送覆盖落点的窗口，Relocate 与该窗口同一 apply_tick、先于窗口下发；落脚点 = 落点 x/z、y 比出生点低 250（两层地面差）。
  test "落点在更低的窗口：流送覆盖落点的窗口，在新窗口里找到地面，Relocate 先于同一 apply_tick 的窗口" do
    {ctx, p, start} = enter(3)
    {ref, key, request} = depart(p)
    send(p, {:beacon_prepared, key, {:ok, 0.05}})
    assert_receive {:authority, {:commit_beacon, ^key, _, ^request}}, 2000
    send(p, {:beacon_committed, key, {:ok, {70.5, 280.0, 40.5}}})
    assert_receive {^ref, {:ok, 0}}, 2000

    # 覆盖落点的窗口异步到达：等它排进 Player 的 FIFO 且异步原生窗构建就绪再推进 tick（同 ReviveRelocationTest 流送用例）。
    wait(fn ->
      s = :sys.get_state(p)
      s.revive == :window and :queue.len(s.updates.queue) > 0
    end)

    wait(fn -> Player.observe(p).collision_window_build == :ready end)

    step(ctx, p, 5, 0)

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: apply_tick, state: spawned}},
                   2000

    assert_receive {:reliable, _, :voxel,
                    %Voxel.CollisionWindow{apply_tick: ^apply_tick, l0_min: {_, 3, _}}},
                   2000

    {_, start_y, _} = start.state.position
    {sx, sy, sz} = spawned.position
    assert {sx, sz} == {70.5, 40.5}
    assert_in_delta sy, start_y - 250, 1.0e-9
    assert :sys.get_state(p).failure == nil
  end

  defp released({ctx, p, start}, from \\ "qinglan") do
    assert_receive {:authority, {:caster_map_entry, 20, "map_entry:join:20:1", _, _}}
    {ref, key, request} = depart(p, from)
    assert {:error, :casting} = Player.tool_context(p, identity())

    send(p, {:beacon_prepared, key, {:ok, 0.05}})
    assert_receive {:authority, {:commit_beacon, ^key, _, ^request}}, 2000
    requested = :sys.get_state(p).requested_window
    committed_at = Player.observe(p).simulation_tick
    send(p, {:beacon_committed, key, {:ok, @landing}})
    assert_receive {^ref, {:ok, 0}}, 2000
    apply_tick = committed_at + 1

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: ^apply_tick, state: spawned}},
                   2000

    {lx, _, lz} = @landing
    {_, ground_y, _} = start.state.position
    assert spawned.position == {lx, ground_y, lz}
    assert :sys.get_state(p).requested_window == requested

    step(ctx, p, 5, 0)
    {x, _, z} = Player.observe(p).state.position
    assert {x, z} == {lx, lz}
    assert {:ok, _} = Player.tool_context(p, identity())
    refute_receive {:authority, {:caster_map_entry, _, _, _, _}}, 50
    refute_receive {^ref, _}, 50
  end

  test "读条中走开 0.25 m 以上即打断，不发结束校验、不瞬移" do
    {ctx, p, _} = enter()
    {ref, key, _} = depart(p)
    send(p, {:beacon_prepared, key, {:ok, 30.0}})
    origin = Player.observe(p).state.position

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^ref, {:error, :beacon_moved}}, 2000
    {x0, _, _} = origin
    {x1, _, _} = Player.observe(p).state.position
    assert x1 - x0 > 0.25
    refute_receive {:authority, {:commit_beacon, _, _, _}}, 50
    refute_receive {:reliable, _, :voxel, %Voxel.Relocate{}}, 0
  end

  test "结束校验拒绝照实回原因，不瞬移，动作槽释放" do
    {_ctx, p, _} = enter()
    {ref, key, _} = depart(p)
    send(p, {:beacon_prepared, key, {:ok, 0.01}})
    assert_receive {:authority, {:commit_beacon, ^key, _, _}}, 2000
    send(p, {:beacon_committed, key, {:error, :beacon_lost}})
    assert_receive {^ref, {:error, :beacon_lost}}, 2000
    assert {:ok, _} = Player.tool_context(p, identity())
    refute_receive {:reliable, _, :voxel, %Voxel.Relocate{}}, 50
  end

  defp start_sort(p, seq) do
    ref = make_ref()

    request = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 6,
      coord: {0, 0, 0},
      tool_id: 24,
      material: 89
    }

    Player.ore_sort(p, identity(), request, {self(), ref})
    {ref, request}
  end

  test "分选放行：结束校验的事务 seq 原样回执一次，动作槽释放、不瞬移" do
    {_ctx, p, _} = enter()
    position = Player.observe(p).state.position
    {ref, request} = start_sort(p, 60)
    assert_receive {:authority, {:prepare_sort, key, actor, ^request}}, 2000
    assert actor.cid == 20
    assert {:error, :casting} = Player.tool_context(p, identity())
    send(p, {:sort_prepared, key, {:ok, 0.01}})
    assert_receive {:authority, {:commit_sort, ^key, _, ^request}}, 2000
    send(p, {:sort_committed, key, {:ok, 77}})
    assert_receive {^ref, {:ok, 77}}, 2000
    assert {:ok, _} = Player.tool_context(p, identity())
    assert Player.observe(p).state.position == position
    refute_receive {^ref, _}, 50
    refute_receive {:reliable, _, :voxel, %Voxel.Relocate{}}, 0
  end

  test "分选读条中再发分选或信标、重放旧序号：cast_too_soon，不发新的开始校验；开始校验拒绝照实回" do
    {_ctx, p, _} = enter()
    {ref, _} = start_sort(p, 60)
    assert_receive {:authority, {:prepare_sort, key, _, _}}, 2000
    {again, _} = start_sort(p, 61)
    assert_receive {^again, {:error, :cast_too_soon}}, 2000
    beacon = make_ref()

    Player.beacon_travel(
      p,
      identity(),
      %{request_id: 3, client_intent_seq: 62, logical_scene_id: 1, from: "a", to: "b"},
      {self(), beacon}
    )

    assert_receive {^beacon, {:error, :cast_too_soon}}, 2000
    refute_receive {:authority, {:prepare_sort, _, _, _}}, 50
    refute_receive {:authority, {:prepare_beacon, _, _, _}}, 0

    send(p, {:sort_prepared, key, {:error, :insufficient_material}})
    assert_receive {^ref, {:error, :insufficient_material}}, 2000
    assert {:ok, _} = Player.tool_context(p, identity())
    {replay, _} = start_sort(p, 60)
    assert_receive {^replay, {:error, :cast_too_soon}}, 2000
    refute_receive {:authority, {:prepare_sort, _, _, _}}, 50
  end

  test "分选读条中走开 0.25 m 以上即打断：cast_cancelled，不发结束校验" do
    {ctx, p, _} = enter()
    {ref, _} = start_sort(p, 60)
    assert_receive {:authority, {:prepare_sort, key, _, _}}, 2000
    send(p, {:sort_prepared, key, {:ok, 30.0}})
    origin = Player.observe(p).state.position

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^ref, {:error, :cast_cancelled}}, 2000
    {x0, _, _} = origin
    {x1, _, _} = Player.observe(p).state.position
    assert x1 - x0 > 0.25
    refute_receive {:authority, {:commit_sort, _, _, _}}, 50
  end

  test "取消分选：读条中取消回 cast_cancelled、不发结束校验；没有可取消的分选回 already_released" do
    {_ctx, p, _} = enter()
    assert {:error, :already_released} = Player.cancel_sort(p, identity())
    {ref, _} = start_sort(p, 60)
    assert_receive {:authority, {:prepare_sort, key, _, _}}, 2000
    send(p, {:sort_prepared, key, {:ok, 30.0}})
    wait(fn -> match?(%{phase: :windup}, :sys.get_state(p).action) end)
    assert :ok = Player.cancel_sort(p, identity())
    assert_receive {^ref, {:error, :cast_cancelled}}, 2000
    assert {:error, :already_released} = Player.cancel_sort(p, identity())
    assert {:ok, _} = Player.tool_context(p, identity())
    refute_receive {:authority, {:commit_sort, _, _, _}}, 50
    refute_receive {^ref, _}, 0
  end

  # 施法前摇：经角色 owner 的公共入口发起，扮 World 接纳前摇并给出计划（各步 {调整, 注能} 秒；`basic_attack` 是 World 判定的
  # 持物普攻，这里由替身直接给出）；返回 {等待标签, 动作键, relay}。
  defp windup(p, steps, basic_attack \\ false) do
    ref = make_ref()

    request = %{
      action: 1,
      client_intent_seq: 70,
      request_id: 5,
      logical_scene_id: 1,
      direction: {1.0, 0.0, 0.0}
    }

    Player.cast_spell(
      p,
      identity(),
      request,
      %{caster_recipient: {self(), make_ref()}},
      {self(), ref}
    )

    assert_receive {:authority,
                    {:player_spell_request, _, relay,
                     {:prepare_cast, key, actor, ^request, relay}}},
                   2000

    assert actor.position == Player.observe(p).state.position

    send(
      p,
      {:cast_prepared, key,
       %{windup_s: 60.3, checkpoint_s: nil, steps: steps, basic_attack: basic_attack}}
    )

    wait(fn -> match?(%{phase: :windup}, :sys.get_state(p).action) end)
    {ref, key, relay}
  end

  test "P6-1 施法前摇中走开 0.25 m 以上即打断：interrupted_moved 带进行中的步 k，结账回复只经 World 转交一次" do
    {ctx, p, _} = enter()
    # 第 1 步从 0 s 起注能 60 s：此刻处在第 1 步，k = 1。
    {ref, key, relay} = windup(p, [%{adjust_s: 0.0, inject_s: 60.0}])
    origin = Player.observe(p).state.position

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {:authority, {:cancel_cast, ^key, :interrupted_moved, 1}}, 2000
    {x0, _, _} = origin
    {x1, _, _} = Player.observe(p).state.position
    assert x1 - x0 > 0.25 and x1 - x0 < 0.5
    refute_receive {:authority, {:authorize_cast, _, _, _}}, 50
    refute_received {^ref, _}

    settled = {:ok, %{seq: 9, outcome: :interrupted_moved, fail_step: 1, caster: %{}}}
    GenServer.reply(relay, settled)
    assert_receive {^ref, ^settled}, 2000
    refute_receive {^ref, _}, 50
  end

  # 用户 2026-11-26 裁定：持物普攻不受移动打断（上一轮已验收的法杖演示含跑动连射）。“是否普攻”由 World 在前摇开始时判定，
  # 随计划给出；Player 只读这一位。期望：走出 0.25 m 以上不打断、不发取消，到期照常授权，World 的结算经原 relay 转交一次。
  test "持物普攻边走边打：走出 0.25 m 以上不打断，到期照常授权并转交结算" do
    {ctx, p, _} = enter()
    {ref, key, relay} = windup(p, [%{adjust_s: 0.0, inject_s: 60.0}], true)
    {x0, _, _} = Player.observe(p).state.position

    Enum.reduce_while(5..120, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      {x, _, _} = Player.observe(p).state.position
      if x - x0 > 0.4, do: {:halt, seq}, else: {:cont, nil}
    end)

    {x1, _, _} = Player.observe(p).state.position
    assert x1 - x0 > 0.4
    refute_receive {:authority, {:cancel_cast, _, _, _}}, 50
    assert %{phase: :windup, basic_attack: true} = :sys.get_state(p).action

    # 到期（替代 60 s 计时器直接投递同一到期消息）：照常向 World 授权，带此刻姿态。
    send(p, {:release_cast, key})
    assert_receive {:authority, {:authorize_cast, ^key, actor, _}}, 2000
    assert actor.position == Player.observe(p).state.position
    settled = {:ok, %{seq: 9, outcome: nil, fail_step: 0, caster: %{}}}
    GenServer.reply(relay, settled)
    assert_receive {^ref, ^settled}, 2000
  end

  test "伤口事件打断前摇（持物普攻同样打断）：工具冲击新增创伤 → interrupted_wounded；投射物热不改创伤、不打断（Q6-5）" do
    {_ctx, p, _} =
      enter(7, %{"test_combat_bounds_m" => [[-48.0, 464.0, -48.0], [112.0, 624.0, 112.0]]})

    # 第 1 步调整 60 s：仍在第一笔注能前，k = 0。持物普攻只免除移动打断，受伤照样打断（用户 2026-11-26 裁定）。
    {_ref, key, _relay} = windup(p, [%{adjust_s: 60.0, inject_s: 1.0}], true)
    {:ok, target} = Player.hit_context(p)
    source = %{identity: identity(), position: target.position, cid: 999, life_generation: 1}

    heat = %{
      key: {:projectile, 1},
      q_j: 50.0,
      position: target.position,
      target: target,
      actor: source
    }

    assert {:ok, _} = Player.receive_effect(p, heat)
    refute_receive {:authority, {:cancel_cast, _, _, _}}, 100
    assert %{phase: :windup} = :sys.get_state(p).action

    hit = %{
      key: {identity(), 11},
      target: target,
      request_id: 42,
      part: :torso,
      # 动量切片 1c（I7）：躯干 depth = 0.2 对应的机械钝击能量，经唯一外伤曲线新增创伤并打断前摇。
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: source
    }

    assert {:ok, _} = Player.receive_effect(p, hit)
    assert_receive {:authority, {:cancel_cast, ^key, :interrupted_wounded, 0}}, 2000
    assert :sys.get_state(p).action == nil
  end

  # R7 回归（RC2）：冷传送信标在 :preparing 装页耗时已覆盖读条时间时，不再额外空等一整段 windup_s。
  test "R7: 冷信标 :preparing 耗时计入读条窗口，装页超时后立即提交不再双等" do
    {_ctx, p, _} = enter()
    {ref, key, request} = depart(p)
    Process.sleep(130)
    send(p, {:beacon_prepared, key, {:ok, 0.1}})
    # 准备耗时已 >= 100 ms，必须立即发 commit_beacon 而非再睡 100 ms。
    assert_receive {:authority, {:commit_beacon, ^key, _, ^request}}, 50
    send(p, {:beacon_committed, key, {:ok, @landing}})
    assert_receive {^ref, {:ok, 0}}, 2000
  end

  # R7 回归（RC2）：:preparing 期间移动超过 0.25 m 与 :windup 同样按 :beacon_moved 打断，迟到回执被忽略。
  test "R7: 冷信标 :preparing 期间走开超过 0.25 m 即打断" do
    {ctx, p, _} = enter()
    {ref, key, _} = depart(p)

    Enum.reduce_while(5..80, nil, fn seq, _ ->
      step(ctx, p, seq, 32767)
      if :sys.get_state(p).action == nil, do: {:halt, seq}, else: {:cont, nil}
    end)

    assert_receive {^ref, {:error, :beacon_moved}}, 2000
    send(p, {:beacon_prepared, key, {:ok, 0.05}})
    refute_receive {:authority, {:commit_beacon, ^key, _, _}}, 100
  end
end
