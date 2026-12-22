Code.require_file("../support/movement_fixture.exs", __DIR__)

defmodule WorldServer.TopologyTest do
  @moduledoc "只测试：拓扑文件在本节点启动两个 Scene（一个经本地 Replica、一个直连 World），写路由并连接相邻 Scene。"
  use ExUnit.Case, async: false
  alias SceneServer.Movement.Scene

  setup do
    base = WorldServer.MovementFixture.prepare()

    for {id, name} <- [voxel: VoxelRegion.Supervisor, scene: SceneServer.Supervisor] do
      start_supervised!(%{
        id: id,
        type: :supervisor,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one, name: name]]}
      })
    end

    start_supervised!(
      {VoxelRegion.World,
       [
         name: VoxelRegion.World,
         source: VoxelRegion.GeneratedStore,
         root: base <> "/world",
         manifest_path: base <> "/Voxim/Docs/R6/runtime/s4_worldgen_manifest.json"
       ]}
    )

    previous = Application.get_env(:world_server, :movement_routes)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:world_server, :movement_routes, previous),
        else: Application.delete_env(:world_server, :movement_routes)
    end)

    {:ok, base: base}
  end

  @tag timeout: 120_000
  test "topology file starts both Scenes, routes them to the World and aligns their timelines", %{
    base: base
  } do
    raw = File.read!(base <> "/Voxim/Docs/M1/fixtures/demo-config.json") |> Jason.decode!()

    # 两个 Scene 在 X = 41 m 分界，各自一个出生点（同 M4a 移交用例）。
    configs =
      for id <- 1..2 do
        bound = if id == 1, do: "travel_max_exclusive_m", else: "travel_min_m"

        config =
          raw
          |> Map.put("spawn_probes_m", [Enum.at(raw["spawn_probes_m"], id - 1)])
          |> Map.update!(bound, fn [_, y, z] -> [41, y, z] end)

        path = Path.join(base, "scene-#{id}.json")
        File.write!(path, Jason.encode!(config))
        path
      end

    report = Path.join(base, "topology-state.json")
    path = Path.join(base, "topology.json")

    File.write!(
      path,
      Jason.encode!(%{
        scenes: [
          %{scene_id: 1, config: Enum.at(configs, 0), node: "local", replica: true},
          %{scene_id: 2, config: Enum.at(configs, 1), node: "local"}
        ],
        neighbours: [[1, 2]],
        report: report
      })
    )

    start_supervised!({WorldServer.Topology, path})
    world = Process.whereis(VoxelRegion.World)

    assert Application.fetch_env!(:world_server, :movement_routes) == %{
             1 => %{scene_ref: {Scene, node()}, world_ref: world, scene_epoch: 1},
             2 => %{scene_ref: {:voxim_scene2, node()}, world_ref: world, scene_epoch: 1}
           }

    {:ok, a} = Scene.neighbour_endpoint({Scene, node()})
    {:ok, b} = Scene.neighbour_endpoint({:voxim_scene2, node()})
    assert a.origin_us == b.origin_us

    # Replica 已彻底移除：所有 Scene 均直连权威 World，VoxelRegion.Supervisor 中无 Replica 子进程。
    assert Supervisor.which_children(VoxelRegion.Supervisor) == []

    assert %{"scenes" => [%{"scene_id" => 1}, %{"scene_id" => 2}]} =
             report |> File.read!() |> Jason.decode!()

    # M-RC0 回归：Scene 1 仅配 1 个出生探针，Topology 必须注入 MMO max_players 容量而非被探针数锁死为 1 人。
    state1 = :sys.get_state({Scene, node()})
    assert state1.max_players == MmoContracts.WorldProfile.default_mmo_max_players()
  end

  @tag timeout: 120_000
  test "sharded topology boots per-zone ZoneSupervisors, Halo peers, CoarseAggregator and ShardRouter",
       %{
         base: base
       } do
    # 停掉 setup 中默认的单 World，改由 sharded Topology 通过 ZoneSupervisor 拉起双 WorldShard。
    :ok = stop_supervised!(VoxelRegion.World)

    prev_base = Application.get_env(:voxel_region, :world_base_opts)
    prev_router = Application.get_env(:voxel_region, :shard_router)

    on_exit(fn ->
      if prev_base,
        do: Application.put_env(:voxel_region, :world_base_opts, prev_base),
        else: Application.delete_env(:voxel_region, :world_base_opts)

      if prev_router,
        do: Application.put_env(:voxel_region, :shard_router, prev_router),
        else: Application.delete_env(:voxel_region, :shard_router)
    end)

    Application.put_env(:voxel_region, :world_base_opts,
      source: VoxelRegion.GeneratedStore,
      root: base <> "/world",
      manifest_path: base <> "/Voxim/Docs/R6/runtime/s4_worldgen_manifest.json",
      log: VoxelRegion.OverlayLog.File
    )

    raw = File.read!(base <> "/Voxim/Docs/M1/fixtures/demo-config.json") |> Jason.decode!()
    [_, py, pz] = hd(raw["spawn_probes_m"])

    # 两片 L3（512 m）对齐流送分区：Zone 1 X < 0 (rx_max = 0)，Zone 2 X >= 0 (rx_min = 0)。
    configs =
      for {id, bound, probe_x} <- [
            {1, "travel_max_exclusive_m", -16},
            {2, "travel_min_m", 16}
          ] do
        config =
          raw
          |> Map.put("collision_window_radius_tiles", 1)
          |> Map.put("spawn_probes_m", [[probe_x, py, pz]])
          |> Map.update!(bound, fn [_, y, z] -> [0, y, z] end)

        path = Path.join(base, "sharded-scene-#{id}.json")
        File.write!(path, Jason.encode!(config))
        path
      end

    path = Path.join(base, "sharded-topology.json")

    File.write!(
      path,
      Jason.encode!(%{
        scenes: [
          %{
            scene_id: 1,
            config: Enum.at(configs, 0),
            node: "local",
            shard: %{shard_id: "zone_west", shard_code: 1, rx_max: 0}
          },
          %{
            scene_id: 2,
            config: Enum.at(configs, 1),
            node: "local",
            shard: %{shard_id: "zone_east", shard_code: 2, rx_min: 0}
          }
        ],
        neighbours: [[1, 2]]
      })
    )

    start_supervised!({WorldServer.Topology, path})

    routes = Application.fetch_env!(:world_server, :movement_routes)
    assert routes[1].world_ref == {VoxelRegion.World, node()}
    assert routes[2].world_ref == {:voxim_world_shard_2, node()}
    assert VoxelRegion.World.shard_info(routes[1].world_ref).shard_code == 1
    assert VoxelRegion.World.shard_info(routes[2].world_ref).shard_code == 2

    router = Application.fetch_env!(:voxel_region, :shard_router)
    assert length(router.shards) == 2
    assert router.coarse == {VoxelRegion.CoarseAggregator, node()}

    # 通过 ShardRouter 一次混批查询西片 L0 {-1,0,0}、东片 L0 {0,0,0} 和聚合器 L4 {0,0,0}。
    req =
      MmoContracts.Voxel.Codec.encode_request(0, [
        %{level: 0, region: {-1, 0, 0}, have_seq: 0, have_hash: 0},
        %{level: 0, region: {0, 0, 0}, have_seq: 0, have_hash: 0},
        %{level: 4, region: {0, 0, 0}, have_seq: 0, have_hash: 0}
      ])
      |> IO.iodata_to_binary()

    assert {:ok, reply} = VoxelRegion.ShardRouter.serve(router, req)

    assert {:ok, _cv, [_, _, _]} =
             MmoContracts.Voxel.Codec.decode_reply(IO.iodata_to_binary(reply))
  end
end
