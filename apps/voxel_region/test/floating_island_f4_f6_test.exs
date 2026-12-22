defmodule VoxelRegion.FloatingIslandF4F6Test do
  @moduledoc """
  真实模块集成测试（Testing.md §2.2）：
  - F4 岛内混合领地（`:reserved` 主城核心 + `{:guild, org_id}` 公会区成员可编、外人被拒 + `claim_policy`
    禁认领主城半径与公会成员准入）；
  - F6 接缝双域只读碰撞合并（`VoxelRegion.FloatingIslandSeam` 将大陆桥头 chunk 与 16 m 对齐浮空岛边缘
    chunk 按格并集合并，岛换泊后原主世界断桥保持不变）。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.{CanonicalSnapshot, ChunkOccupancy}
  alias VoxelRegion.{Access, FloatingIslandSeam, Protection, World}
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @current "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @claim_tool 20

  setup do
    root =
      Path.join(System.tmp_dir!(), "floating_island_f4_f6_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    %{
      root: root,
      catalog: Path.join(@fixtures, "combustion/#{@current}.json"),
      env: Path.join(@fixtures, "combustion/environment-radiation.json")
    }
  end

  defp start_world(ctx, opts) do
    start_supervised!(
      {World,
       Keyword.merge(
         [
           name: :"fi_f4_world_#{System.unique_integer([:positive])}",
           source: Source,
           log: Log,
           root: ctx.root,
           property_catalog_path: ctx.catalog,
           thermal_environment_path: ctx.env,
           prefab_catalog_path: Path.join(ctx.root, "prefabs"),
           observer: self()
         ],
         opts
       )}
    )
  end

  test "禁止将岛上未来 birth 或同号 Fine 身份重标为主域整区" do
    for birth <- [20, 101] do
      row = %{
        definition_id: <<1::256>>,
        anchor: {0, 0, 0},
        orientation: 0,
        fine: %{mask: <<1, 0::504>>, representatives: [11]}
      }

      p = %MmoContracts.Voxel.Payload{
        cells: :binary.copy(<<0, 0>>, 66 * 66 * 66),
        instances: %{{birth, 0} => row}
      }

      bytes = MmoContracts.Voxel.Payload.encode(p, %{}, 101, 2)
      assert <<"VXRF", _::binary>> = bytes
      plain = MmoContracts.Voxel.Payload.encode(%{p | instances: %{}}, %{}, 40, 1)

      for {main, island} <- [{plain, bytes}, {bytes, plain}, {bytes, bytes}] do
        assert {:error, :fine_unsupported} =
                 FloatingIslandSeam.merge_with_island_snapshot(
                   struct(CanonicalSnapshot,
                     l0_min: {0, 0, 0},
                     l0_max_exclusive: {1, 1, 1},
                     transaction_seq: 40,
                     content_version: 1,
                     regions: [{{0, 0, 0}, main}],
                     chunks: []
                   ),
                   struct(CanonicalSnapshot, regions: [{{0, 0, 0}, island}], chunks: []),
                   {0, 0, 0}
                 )
      end
    end
  end

  describe "F4: 岛内混合领地（主城保留 + 公会公共区 + 玩家领地准入）" do
    test "author_regions 支持 {:guild, org_id} 与 :reserved，且 Access.character_principal 正确放行公会成员/拦截外人",
         ctx do
      world =
        start_world(ctx,
          claim_policy: %{forbidden_radius_m: 600, required_guild_id: 42}
        )

      assert {:ok, _seq} =
               World.author_regions(world, [
                 %{holder: :reserved, min: {-10, -10}, max: {10, 10}},
                 %{holder: {:guild, 42}, min: {20, -10}, max: {40, 10}}
               ])

      # 验证公会成员主体的写权限（通过唯一 Access 契约）
      guild_member = Access.character_principal(%{cid: 101, guild_id: 42})
      outsider = Access.character_principal(%{cid: 202, guild_id: 99})
      solo = Access.character_principal(%{cid: 303})

      assert guild_member == {:character, 101, 42}
      assert outsider == {:character, 202, 99}
      assert solo == {:character, 303}

      # 构造等价 protection 验证：公会成员可改 {:guild, 42} 但不可改 :reserved；外人两处皆不可改
      p =
        Protection.new()
        |> Protection.apply(%{
          {1, 1} => %{
            holder: :reserved,
            min: {-10, -10},
            max: {10, 10},
            created_seq: 1,
            created_by: 0
          },
          {1, 2} => %{
            holder: {:guild, 42},
            min: {20, -10},
            max: {40, 10},
            created_seq: 1,
            created_by: 0
          }
        })

      assert :ok = Access.authorize_cells(guild_member, p, [{25, 0, 0}], :character_intent)

      assert {:error, :protected_region} =
               Access.authorize_cells(guild_member, p, [{0, 0, 0}], :character_intent)

      assert {:error, :protected_region} =
               Access.authorize_cells(outsider, p, [{25, 0, 0}], :character_intent)

      assert {:error, :protected_region} =
               Access.authorize_cells(solo, p, [{25, 0, 0}], :character_intent)

      # 非法 guild_id（<= 0）被 author_regions 边界拒绝
      assert {:error, :invalid_region} =
               World.author_regions(world, [%{holder: {:guild, 0}, min: {50, 0}, max: {60, 10}}])
    end

    test "claim_policy 在主城 600 m 禁认领半径内与非本公会成员处拒绝个人认领，在外围卫星岛放行本公会成员",
         ctx do
      world =
        start_world(ctx,
          claim_policy: %{forbidden_radius_m: 600, required_guild_id: 42}
        )

      # 在三个位置各放一块实心格：主城内 (100,0,0)、卫星岛 (1800,0,0) 与 (1805,0,5)
      assert {:ok, _} = World.apply_edit(world, :operator, {100, 0, 0}, 1)
      assert {:ok, _} = World.apply_edit(world, :operator, {1800, 0, 0}, 1)
      assert {:ok, _} = World.apply_edit(world, :operator, {1805, 0, 5}, 1)

      players = %{
        101 =>
          start_supervised!(
            {Actor,
             %{
               cid: 101,
               gate: self(),
               identity: make_ref(),
               eye: {0.0, 0.0, 0.0},
               position: {0.0, 0.0, 0.0},
               tick_us: 16_667
             }},
            id: :actor_101
          ),
        202 =>
          start_supervised!(
            {Actor,
             %{
               cid: 202,
               gate: self(),
               identity: make_ref(),
               eye: {0.0, 0.0, 0.0},
               position: {0.0, 0.0, 0.0},
               tick_us: 16_667
             }},
            id: :actor_202
          )
      }

      click = fn cid, guild_id, {tx, ty, tz} ->
        pos = {tx + 0.5, ty + 2.0, tz + 0.5}
        player = players[cid]
        seq = System.unique_integer([:positive, :monotonic])

        id = make_ref()

        actor = %{
          cid: cid,
          guild_id: guild_id,
          gate: self(),
          identity: id,
          player: player,
          refresh: fn _p, _id ->
            {:ok,
             %{
               cid: cid,
               guild_id: guild_id,
               gate: self(),
               identity: id,
               player: player,
               eye: pos,
               position: pos,
               tick_us: 16_667
             }}
          end,
          eye: pos,
          position: pos,
          tick_us: 16_667,
          received_us: seq * 1_000_000,
          clock_node: node()
        }

        query = %{
          request_id: seq,
          client_intent_seq: seq,
          logical_scene_id: 1,
          action: 0,
          tool_id: @claim_tool,
          direction: {0.0, -1.0, 0.0},
          micro: {0, 0, 0},
          granularity: 0,
          incarnation: 0,
          owner: {0, 0},
          material: 0
        }

        {:ok, hit} = World.tool_intent(world, actor, query)

        exec =
          query
          |> Map.merge(Map.take(hit, [:micro, :granularity, :incarnation, :owner, :material]))
          |> Map.put(:action, 1)

        World.tool_intent(world, actor, exec)
      end

      # 1. 非本公会成员（guild_id: 99）即使在卫星岛外围 (1800,0,0) 也不能认领
      assert {:error, :guild_membership_required} = click.(202, 99, {1800, 0, 0})

      # 2. 本公会成员（guild_id: 42）在主城 600 m 禁认领半径内 (100,0,0) 被拒
      assert {:error, :claim_forbidden_zone} = click.(101, 42, {100, 0, 0})

      # 3. 本公会成员在卫星岛外围 (1800,0,0) -> (1805,0,5) 两角认领成功：本人可编辑，外人受保护拦截
      assert {:ok, _seq1} = click.(101, 42, {1800, 0, 0})
      assert {:ok, _seq2} = click.(101, 42, {1805, 0, 5})
      assert [] == World.protected_cells(world, 101, [{1800, 0, 0}])
      assert [{1800, 0, 0}] == World.protected_cells(world, 202, [{1800, 0, 0}])
    end
  end

  describe "F6: 桥头接缝双域只读碰撞 chunk 合并" do
    defp chunk_with_cells(coord, entries) do
      map = Map.new(entries)

      cells =
        for z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
          <<Map.get(map, {x, y, z}, 0)>>
        end

      {cx, cy, cz} = coord

      %ChunkOccupancy{
        coord: coord,
        n: 16,
        scale_m: 1.0,
        origin_m: {cx * 16.0, cy * 16.0, cz * 16.0},
        cells: cells
      }
    end

    defp cell_at(%ChunkOccupancy{cells: cells}, {x, y, z}) do
      idx = x + 16 * (y + 16 * z)
      :binary.at(cells, idx)
    end

    test "主世界桥头 chunk 与浮空岛边缘 chunk 按 16 m 偏移无损并集合并并保持升序" do
      # 锚点 {0, 3008, 0} -> chunk_offset = {0, 188, 0}
      offset = {0, 188, 0}

      # 主世界桥面位于 chunk {156, 188, 0} 的 (0,0,0) 格（材质表面类 1）
      bridge_chunk = chunk_with_cells({156, 188, 0}, [{{0, 0, 0}, 1}])

      # 浮空岛边缘悬崖位于岛局部 chunk {156, 0, 0} 的 (1,0,0) 格（材质表面类 2）以及相邻 chunk {155, 0, 0}
      island_edge = chunk_with_cells({156, 0, 0}, [{{1, 0, 0}, 2}])
      island_inner = chunk_with_cells({155, 0, 0}, [{{15, 0, 0}, 3}])

      snap = %CanonicalSnapshot{
        content_version: 1,
        transaction_seq: 10,
        l0_min: {0, 0, 0},
        l0_max_exclusive: {1, 1, 1},
        regions: [],
        chunks: [bridge_chunk]
      }

      merged_snap =
        FloatingIslandSeam.inject_into_snapshot(snap, [island_edge, island_inner], offset)

      # 严格按 coord 升序排列
      assert Enum.map(merged_snap.chunks, & &1.coord) == [{155, 188, 0}, {156, 188, 0}]

      [inner, seam] = merged_snap.chunks
      assert inner.origin_m == {155 * 16.0, 188 * 16.0, 0.0}
      assert cell_at(inner, {15, 0, 0}) == 3

      # 同一个接缝 chunk 同时保留主世界桥面 (0,0,0) 与浮空岛悬崖 (1,0,0)，角色可无缝走过
      assert cell_at(seam, {0, 0, 0}) == 1
      assert cell_at(seam, {1, 0, 0}) == 2
      assert cell_at(seam, {2, 0, 0}) == 0
    end
  end
end
