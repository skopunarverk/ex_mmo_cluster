defmodule VoxelRegion.PrefabDagFineUnificationTest do
  @moduledoc """
  预制件多级 DAG 与 Fine64 跨尺度正交统一验证（决策稿 2026-12-19）：
  1. 组合 DAG 引用 Solid/Decor Fine64 子节点：编译、冲突拒绝、单笔放置/整树拆除守恒、单子叶 0x7C 热替换保留父槽位；
  2. 纯 Fine64 复合容器蓝图：VXR5 区域载荷祖先闭合，且子叶全部毁灭后自动回收空壳父节点；
  3. Solid Fine64 1/8 m 砖级排他：同 1 m³ 宏格内「普通微格台面 + Solid 精细件」及「双 Solid 精细件」共处、128³ 碰撞合并与局部伤害隔离；
  4. 单一目录 SSOT（published_prefabs 完整覆盖 manifest）与复合 DAG 在线 >32,768 微格实例化复用预算。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{Prefab, World}
  alias VoxelRegion.TestSupport.{Actor, Source}

  @path Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
  @decor_id VoxelRegion.Prefab.Fine.id()
  @solid_id VoxelRegion.Prefab.Fine.solid_id()
  @solid_alt_id VoxelRegion.Prefab.Fine.solid_alt_id()
  @corner_y3_id VoxelRegion.Prefab.Fine.belfry_id("fine64_belfry_corner_y3.vxpd")

  setup do
    root = Path.join(System.tmp_dir!(), "prefab-unify-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      source: Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(@path, "properties.json"),
      prefab_catalog_path: Path.join(@path, "prefabs"),
      gm_tools: true,
      production_materials: [10, 11, 12, 18, 19, 21, 46, 47, 48, 49, 50, 51, 91]
    ]

    actor = %{cid: 1001, gate: self(), identity: :unify_a, eye: {2.0625, 1.5625, 0.0625}, tick_us: 16_667, refresh: &Actor.tool_context/2}
    other = %{cid: 2002, gate: spawn(fn -> Process.sleep(:infinity) end), identity: :unify_b, eye: {2.0625, 1.5625, 0.0625}, tick_us: 16_667, refresh: &Actor.tool_context/2}

    %{
      w: start_supervised!({World, opts}),
      opts: opts,
      actor: Map.put(actor, :player, start_supervised!({Actor, actor}, id: :actor_a)),
      other: Map.put(other, :player, start_supervised!({Actor, other}, id: :actor_b))
    }
  end

  defp balance(w, cid \\ 1001, mat \\ 11) do
    case Enum.find(World.material_balances(w, cid), &(&1.material == mat)) do
      nil -> 0
      row -> row.balance
    end
  end

  test "1. 组合 DAG 引用 Solid/Decor Fine64 子节点：冲突拦截、单笔放置/整树拆除守恒与单子叶 0x7C 热替换", c do
    # 负例 A：普通微格与 Solid Fine64 子节点的占砖 (0, 8, 0) 重叠 -> 拒绝发布 :overlapping_definition
    bad_solid_overlap =
      Prefab.encode(%{
        cells: [{{0, 8, 0}, 11}],
        macro_cells: [],
        attachments: [],
        children: [%{slot: 1, definition_id: @solid_id, anchor: {0, 8, 0}, orientation: 0}]
      })

    assert {:error, :overlapping_definition} = World.publish_prefab(c.w, c.actor, bad_solid_overlap, "bad_solid")

    # 负例 B：两个 Decor Fine64 子节点在相同锚点重叠 -> 拒绝发布 :overlapping_definition
    bad_decor_overlap =
      Prefab.encode(%{
        cells: [],
        macro_cells: [],
        attachments: [],
        children: [
          %{slot: 1, definition_id: @decor_id, anchor: {0, 0, 0}, orientation: 0},
          %{slot: 2, definition_id: @decor_id, anchor: {0, 0, 0}, orientation: 0}
        ]
      })

    assert {:error, :overlapping_definition} = World.publish_prefab(c.w, c.actor, bad_decor_overlap, "bad_decor")

    # 正例：20 颗普通 1/8 m 石基座 (y=7) + slot 1 Solid 精细件 (y=8..15) + slot 2 Decor 精细件 (x=8, y=8..15)
    base_cells = for x <- 0..4, z <- 0..3, do: {{x, 7, z}, 11}

    shrine_bytes =
      Prefab.encode(%{
        cells: base_cells,
        macro_cells: [],
        attachments: [],
        children: [
          %{slot: 1, definition_id: @solid_id, anchor: {0, 8, 0}, orientation: 0},
          %{slot: 2, definition_id: @decor_id, anchor: {8, 8, 0}, orientation: 0}
        ]
      })

    assert {:ok, shrine_id} = World.publish_prefab(c.w, c.actor, shrine_bytes, "composite_shrine")

    assert {:ok, _} = World.material_supply(c.w, 1001, "shrine_mat", %{11 => 3_000_000})
    start_bal = balance(c.w)
    u_micro = :sys.get_state(c.w).material_units_per_micro

    :ok = World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), :shrine_sub, false)
    assert_receive {:canonical_snapshot, :shrine_sub, _}, 5000

    # 单笔 0x7A 在线放置整棵跨尺度组合蓝图
    assert {:ok, birth} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: shrine_id,
               orientation: 0,
               anchor: {16, 0, 16},
               client_intent_seq: 1
             })

    assert_receive {:canonical_delta, %{transaction_seq: ^birth, chunks: [chunk1]}}, 5000
    assert chunk1.n == 128
    # 普通基座微格 (16, 7, 16) 与 Solid 子叶微格 (16, 8, 16) 均产生物理阻挡
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk1, {16, 7, 16}) > 0
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk1, {16, 8, 16}) > 0

    expected_cost = 20 * u_micro + 688_128 + 16_992
    assert balance(c.w) == start_bal - expected_cost

    st1 = :sys.get_state(c.w)
    assert st1.instances[{birth, 1}].parent_id == {birth, 0}
    assert st1.instances[{birth, 1}].component_slot == 1
    assert st1.instances[{birth, 2}].parent_id == {birth, 0}
    assert st1.instances[{birth, 2}].component_slot == 2

    # 单片 Fine64 子节点 0x7C 热替换：将 {birth, 1} (Solid -> SolidAlt) 原地替换，必须保留 parent_id={birth,0}, slot=1！
    assert {:ok, swap_seq} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @solid_alt_id,
               instance_id: {birth, 1},
               client_intent_seq: 2
             })

    st2 = :sys.get_state(c.w)
    refute Map.has_key?(st2.instances, {birth, 1})
    assert st2.instances[{swap_seq, 0}].parent_id == {birth, 0}
    assert st2.instances[{swap_seq, 0}].component_slot == 1
    assert balance(c.w) == start_bal - (20 * u_micro + 360_448 + 16_992)

    # 整棵复合树 0x7C 替换（以及含已损 Fine 子叶时整树替换被拒 :instance_damaged）
    shrine_v2_bytes =
      Prefab.encode(%{
        cells: base_cells,
        macro_cells: [],
        attachments: [],
        children: [
          %{slot: 1, definition_id: @solid_id, anchor: {0, 8, 0}, orientation: 1},
          %{slot: 2, definition_id: @decor_id, anchor: {8, 8, 0}, orientation: 0}
        ]
      })

    assert {:ok, shrine_v2_id} = World.publish_prefab(c.w, c.actor, shrine_v2_bytes, "composite_shrine_v2")

    assert {:ok, root_swap_seq} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: shrine_v2_id,
               instance_id: {birth, 0},
               client_intent_seq: 3
             })

    # 非本人尝试整树拆除复合根 {root_swap_seq, 0}（内含本人放置的 Fine 子叶）-> 必须拒绝 :forbidden
    assert {:error, :forbidden} =
             World.prefab_intent(c.w, c.other, :voxel_prefab_remove_v1, %{
               instance_id: {root_swap_seq, 0},
               client_intent_seq: 1
             })

    # 本人 0x7B 拆除替换后的复合根 {root_swap_seq, 0}：一笔原子清空全树，余额 100% 守恒归还！
    assert {:ok, rem_seq} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: {root_swap_seq, 0},
               client_intent_seq: 4
             })

    assert_receive {:canonical_delta, %{transaction_seq: ^rem_seq, chunks: _}}, 5000
    assert balance(c.w) == start_bal

    st3 = :sys.get_state(c.w)
    refute Map.has_key?(st3.instances, {birth, 0})
    refute Map.has_key?(st3.instances, {root_swap_seq, 0})
    refute Map.has_key?(st3.instances, {root_swap_seq, 1})
    refute Map.has_key?(st3.instances, {root_swap_seq, 2})
  end

  test "2. 纯 Fine64 多级复合容器蓝图：真实 tool_intent 凿毁末叶及移除中间子容器均自动向上剪除空壳祖先", c do
    # 构造 3 层纯 Fine 复合树：Grandparent -> Slot0(CornerY3) + Slot1(MidContainer -> CornerY3)
    mid_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [],
        attachments: [],
        children: [%{slot: 0, definition_id: @corner_y3_id, anchor: {0, 8, 0}, orientation: 0}]
      })

    assert {:ok, _} = World.material_supply(c.w, 1001, "statue_mat", %{11 => 5_000_000, 18 => 2_000_000, 46 => 2_000_000, 47 => 2_000_000, 48 => 2_000_000, 49 => 2_000_000})
    assert {:ok, mid_id} = World.publish_prefab(c.w, c.actor, mid_bytes, "pure_fine_mid")

    statue_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [],
        attachments: [],
        children: [
          %{slot: 0, definition_id: @corner_y3_id, anchor: {0, 0, 0}, orientation: 0},
          %{slot: 1, definition_id: mid_id, anchor: {0, 0, 0}, orientation: 0}
        ]
      })

    assert {:ok, statue_id} = World.publish_prefab(c.w, c.actor, statue_bytes, "pure_fine_statue_3lvl")

    assert {:ok, birth} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: statue_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 10
             })

    # VXR5 快照区域载荷必须完整包含 3 层纯 Fine 树节点：{birth, 0}(根), {birth, 1}(中间容器), {birth, 2}/{birth, 3}(两片 Fine 叶)
    :ok = World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), :statue_snap, false)
    assert_receive {:canonical_snapshot, :statue_snap, %{regions: [{{0, 0, 0}, payload_bin}]}}, 5000
    {:ok, decoded_payload} = MmoContracts.Voxel.Payload.decode(payload_bin)
    assert Map.has_key?(decoded_payload.instances, {birth, 0})
    assert Map.has_key?(decoded_payload.instances, {birth, 1})
    assert Map.has_key?(decoded_payload.instances, {birth, 2})
    assert Map.has_key?(decoded_payload.instances, {birth, 3})

    [{leaf0_id, _}, {leaf1_id, _}] =
      decoded_payload.instances
      |> Enum.filter(fn {_k, r} -> Map.has_key?(r, :fine) end)
      |> Enum.sort_by(fn {_k, r} -> r.anchor end)

    mid_container_id = decoded_payload.instances[leaf1_id].parent_id
    assert mid_container_id != {birth, 0}
    assert decoded_payload.instances[mid_container_id].parent_id == {birth, 0}

    # 第一步：经真实公共入口 World.tool_intent 逐砖敲碎第一片子叶 leaf0_id（含 DebrisPruner 悬空修剪，全程走 Edits.apply_batch -> Log.append_log -> Payloads.drop_instances）
    mine_until_gone = fn loop_fn, step ->
      case Map.get(:sys.get_state(c.w).instances, leaf0_id) do
        nil ->
          :ok

        row ->
          [{{bx, by, bz} = micro, mat} | _] = MmoContracts.Voxel.Fine.cells(row)
          eye = {(bx + 0.5) / 8.0, (by + 0.5) / 8.0, (bz - 3 + 0.5) / 8.0}
          t_actor = Map.merge(c.actor, %{eye: eye, received_us: step * 1_500_000})
          t_actor = Map.put(t_actor, :refresh, fn _pid, _id -> {:ok, t_actor} end)

          if step == 2 do
            # 首砖敲碎后（含已损 Fine 子叶），整树 0x7C 替换根必须显式拒返 :instance_damaged！
            assert {:error, :instance_damaged} =
                     World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
                       definition_id: statue_id,
                       instance_id: {birth, 0},
                       client_intent_seq: 99
                     })
          end

          assert {:ok, _} =
                   World.tool_intent(c.w, t_actor, %{
                     request_id: 200 + step,
                     client_intent_seq: 200 + step,
                     action: 1,
                     tool_id: 1,
                     direction: {0.0, 0.0, 1.0},
                     micro: micro,
                     granularity: 1,
                     incarnation: elem(leaf0_id, 0),
                     owner: leaf0_id,
                     material: mat
                   })

          loop_fn.(loop_fn, step + 1)
      end
    end

    mine_until_gone.(mine_until_gone, 1)

    st_mid = :sys.get_state(c.w)
    refute Map.has_key?(st_mid.instances, leaf0_id)
    # 另一分支 mid_container_id -> leaf1_id 仍在世，根 {birth, 0} 必须保活
    assert Map.has_key?(st_mid.instances, leaf1_id)
    assert Map.has_key?(st_mid.instances, mid_container_id)
    assert Map.has_key?(st_mid.instances, {birth, 0})

    # 第二步：0x7B 移除中间容器 mid_container_id（深度 >= 3），根容器 {birth, 0} 失去唯一剩余分支后必须自动随 dead_instances 回收（零孤儿泄漏）！
    assert {:ok, _} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: mid_container_id,
               client_intent_seq: 120
             })

    st_after = :sys.get_state(c.w)
    refute Map.has_key?(st_after.instances, leaf1_id)
    refute Map.has_key?(st_after.instances, mid_container_id)
    refute Map.has_key?(st_after.instances, {birth, 0})
  end

  test "3. Solid Fine64 1/8 m 砖级排他：同 1 m³ 宏格内微格石桌摆实心精细件、双实心件共处与局部伤害隔离", c do
    # 宏格 {2, 1, 2} 即微格 [16..23, 8..15, 16..23]
    # 查询 corner_y3 实际占砖的局部包围盒，在同宏格 {2, 1, 2} 底部 y=8..9 放一张 12 颗微格的小石桌 (<=16 颗 -> g=2 整件血池)，
    # 再将两件 Solid Fine64 紧贴桌面 y=10 摆放在同一颗 1 m³ 宏格 {2, 1, 2} 内不重叠的砖位上！
    corner_fine = :sys.get_state(c.w).prefabs[@corner_y3_id].summary.fine
    corner_bricks = MmoContracts.Voxel.Fine.bricks(corner_fine.mask)
    min_bx = corner_bricks |> Enum.map(&elem(&1, 0)) |> Enum.min()
    max_bx = corner_bricks |> Enum.map(&elem(&1, 0)) |> Enum.max()
    min_by = corner_bricks |> Enum.map(&elem(&1, 1)) |> Enum.min()

    # 石桌占局部 y∈0..1 (世界 y=8..9), x∈2..5, z∈2..4 -> 4*2*3 = 24? 取 3*2*2 = 12 颗 (<= 16 颗 -> g=2 整件血池)
    table_cells = for dx <- 2..4, dy <- 0..1, dz <- 2..3, do: {{dx, dy, dz}, 11}
    table_bytes = Prefab.encode(%{cells: table_cells, macro_cells: [], children: [], attachments: []})
    assert {:ok, table_id} = World.publish_prefab(c.w, c.actor, table_bytes, "micro_table")
    assert {:ok, table_birth} = World.place_prefab(c.w, table_id, {16, 8, 16}, 0)

    :ok = World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), :coexist_sub, false)
    assert_receive {:canonical_snapshot, :coexist_sub, _}, 5000

    # 2) 在同一颗 1 m³ 宏格 {2, 1, 2} 桌面之上 (世界 y = 10 - min_by，使最低活砖落在 y=10，与 y=8..9 石桌同处宏格 {2,1,2} 且零砖重叠！)
    anchor_a = {16 - min_bx, 10 - min_by, 16}
    width_x = max_bx - min_bx + 1
    anchor_b = {16 - min_bx + width_x, 10 - min_by, 16}

    assert {:ok, fine_a} = World.place_prefab(c.w, @corner_y3_id, anchor_a, 0)
    assert_receive {:canonical_delta, %{transaction_seq: ^fine_a, chunks: [chunk_a]}}, 5000
    assert chunk_a.n == 128

    # 3) 在同一颗 1 m³ 宏格 {2, 1, 2} 东侧桌面之上放入第二件 Solid Fine64！
    assert {:ok, fine_b} = World.place_prefab(c.w, @corner_y3_id, anchor_b, 0)
    assert_receive {:canonical_delta, %{transaction_seq: ^fine_b, chunks: [chunk_b]}}, 5000

    # 4) 砖级冲突负例：往已被 fine_a 占用的 anchor_a 再放仍须显式拒绝 :occupied！
    assert {:error, :occupied} = World.place_prefab(c.w, @corner_y3_id, anchor_a, 0)

    # 5) 128³ 碰撞 chunk 与 material_snapshot 必须同时包含普通微格石桌 (18,8,18) + fine_a + fine_b 三方槽位，且全部位于宏格 {2, 1, 2}！
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk_b, {18, 8, 18}) > 0
    bricks_a_in_macro =
      MmoContracts.Voxel.Fine.cells(:sys.get_state(c.w).instances[{fine_a, 0}])
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&(elem(Prefab.macro_slot(&1), 0) == {2, 1, 2}))

    bricks_b_in_macro =
      MmoContracts.Voxel.Fine.cells(:sys.get_state(c.w).instances[{fine_b, 0}])
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&(elem(Prefab.macro_slot(&1), 0) == {2, 1, 2}))

    assert bricks_a_in_macro != []
    assert bricks_b_in_macro != []
    [first_brick_a | _] = Enum.sort_by(bricks_a_in_macro, fn {x, y, z} -> {z, x, y} end)
    [first_brick_b | _] = bricks_b_in_macro
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk_b, first_brick_a) > 0
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk_b, first_brick_b) > 0

    %{probe_occupancy: [occ_row]} = World.material_snapshot(c.w, [], [{2, 1, 2}], :micro)
    owners_in_macro = occ_row.micro_cells |> Enum.map(& &1.instance) |> MapSet.new()
    assert MapSet.member?(owners_in_macro, {table_birth, 0})
    assert MapSet.member?(owners_in_macro, {fine_a, 0})
    assert MapSet.member?(owners_in_macro, {fine_b, 0})

    # 6) 局部工具凿击同宏格内的 fine_a 活砖：只损伤 fine_a，同宏格内的 g=2 石桌微格必须毫发无损！
    {bx, by, bz} = first_brick_a
    {_, mat_a} = List.keyfind!(MmoContracts.Voxel.Fine.cells(:sys.get_state(c.w).instances[{fine_a, 0}]), first_brick_a, 0)
    mine_eye = {(bx + 0.5) / 8.0, (by + 0.5) / 8.0, (bz - 4 + 0.5) / 8.0}
    mine_actor = Map.merge(c.actor, %{eye: mine_eye, received_us: 3_000_000})
    mine_actor = Map.put(mine_actor, :refresh, fn _pid, _id -> {:ok, mine_actor} end)

    assert {:ok, _} =
             World.tool_intent(c.w, mine_actor, %{
               request_id: 77,
               client_intent_seq: 77,
               action: 1,
               tool_id: 1,
               direction: {0.0, 0.0, 1.0},
               micro: first_brick_a,
               granularity: 1,
               incarnation: fine_a,
               owner: {fine_a, 0},
               material: mat_a
             })

    assert Map.has_key?(:sys.get_state(c.w).instances, {table_birth, 0})
  end

  test "4. 单一目录 SSOT（manifest 派生官方集合与完整下发）及复合 DAG 在线 >32,768 微格复用预算", c do
    manifest_rows = Jason.decode!(File.read!(Path.join(@path, "prefabs/manifest.json")))
    published = World.published_prefabs(c.w)
    assert length(published) == length(manifest_rows)

    # 在线发布一个 2048 颗微格的原子柱模块（<= 32768 单叶限制），再在线发布一个复用它 20 次（总展开 40,960 > 32,768 微格！）的复合回廊
    pillar_cells = for x <- 0..7, y <- 0..31, z <- 0..7, do: {{x, y, z}, 11}
    2048 = length(pillar_cells)
    pillar_bytes = Prefab.encode(%{cells: pillar_cells, macro_cells: [], children: [], attachments: []})
    assert {:ok, pillar_id} = World.publish_prefab(c.w, c.actor, pillar_bytes, "dense_pillar")

    colonnade_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [],
        attachments: [],
        children:
          for i <- 0..19 do
            %{slot: i, definition_id: pillar_id, anchor: {i * 16, 0, 0}, orientation: 0}
          end
      })

    assert {:ok, _colonnade_id} = World.publish_prefab(c.w, c.actor, colonnade_bytes, "grand_colonnade_40k")

    # 统一 4 双边负反例：单节点 > 32,768 直接微格仍被拒绝；复合展开 > 262,144 微格仍被拒绝
    over_single_cells =
      for x <- 0..31, y <- 0..31, z <- 0..31, do: {{x, y, z}, 11}

    over_single_bytes =
      Prefab.encode(%{
        cells: [{{32, 0, 0}, 11} | over_single_cells],
        macro_cells: [],
        children: [],
        attachments: []
      })

    assert {:error, :micro_cell_limit} = World.publish_prefab(c.w, c.actor, over_single_bytes, "over_single_32k")

    slab_16k_cells = for x <- 0..15, y <- 0..31, z <- 0..31, do: {{x, y, z}, 11}
    16_384 = length(slab_16k_cells)
    slab_16k_bytes = Prefab.encode(%{cells: slab_16k_cells, macro_cells: [], children: [], attachments: []})
    assert {:ok, slab_16k_id} = World.publish_prefab(c.w, c.actor, slab_16k_bytes, "slab_16k")

    # 1 + 17 = 18 个节点 (<= 128)，但累计展开 17 * 16,384 = 278,528 > 262,144 微格 -> 显式拒绝 :micro_cell_limit
    over_tree_bytes =
      Prefab.encode(%{
        cells: [],
        macro_cells: [],
        attachments: [],
        children:
          for i <- 0..16 do
            %{slot: i, definition_id: slab_16k_id, anchor: {i * 24, 0, 0}, orientation: 0}
          end
      })

    assert {:error, :micro_cell_limit} = World.publish_prefab(c.w, c.actor, over_tree_bytes, "over_tree_262k")

    # 公开目录 material_counts.fine 完整汇总复合 Fine 子叶材料
    catalog = World.prefab_catalog(c.w)
    {0, _, desk_bytes} = Enum.find(published, fn {_, name, _} -> name == "行会学者雕花书案与星晶沙漏组" end)
    {0, _, griffin_bytes} = Enum.find(published, fn {_, name, _} -> name == "皇家狮鹫纹章守卫整像" end)
    desk_id = :crypto.hash(:sha256, desk_bytes)
    griffin_id = :crypto.hash(:sha256, griffin_bytes)
    assert map_size(catalog[desk_id].material_counts.fine) > 0
    assert map_size(catalog[desk_id].material_counts.micro) > 0
    assert map_size(catalog[griffin_id].material_counts.fine) > 0
    assert catalog[griffin_id].material_counts.micro == %{}

    # 5. Parcel 导出 + ParcelCodec VXPL 编解码 + 覆盖已有地形安装（含同宏格混合 DAG、旋转朝向 orientation=1 与纯 Fine 复合雕像）
    assert {:ok, _} = World.place_prefab(c.w, desk_id, {24, 8, 24}, 0)
    assert {:ok, _} = World.place_prefab(c.w, desk_id, {40, 8, 24}, 1)
    assert {:ok, _} = World.place_prefab(c.w, griffin_id, {24, 8, 40}, 0)

    assert {:ok, exported} = World.parcel_export(c.w, {{2, 1, 2}, {7, 5, 7}})
    assert exported.format == 2
    assert {:ok, vxpl_bytes} = VoxelRegion.ParcelCodec.encode(exported)
    assert {:ok, decoded_parcel} = VoxelRegion.ParcelCodec.decode(vxpl_bytes)

    # 目标盒预先填充整格石头（验证 Fine.admit 在清空旧地形之后、基于迁入后新状态裁决）
    assert {:ok, _} = World.gm(c.w, "pre_stone_target", :fill, %{box: {{10, 1, 10}, {15, 3, 15}}, material: 11})
    assert {:ok, receipt} = World.parcel_install(c.w, "unify_parcel_v1", decoded_parcel, {8, 0, 8})
    assert receipt.instances == map_size(exported.instances)

    st_installed = :sys.get_state(c.w)
    installed_fines =
      for {{b, _} = id, %{fine: _} = r} <- st_installed.instances, b == receipt.seq, do: {id, r}

    assert length(installed_fines) == 4
    assert Enum.all?(installed_fines, fn {_id, r} ->
             r.parent_id != {0, 0} and elem(r.parent_id, 0) == receipt.seq and
               Map.has_key?(st_installed.instances, r.parent_id)
           end)
  end
end
