defmodule VoxelRegion.FinePrefabWorldTest do
  @moduledoc "受控地形、角色与实际青岚目录，经 World 公共入口提交、复订和恢复。"
  use ExUnit.Case, async: false
  alias VoxelRegion.{Prefab, World}
  alias VoxelRegion.TestSupport.{Actor, Source}
  @path Path.expand("../../../deploy/gameplay/qinglan", __DIR__)
  @id Base.decode16!("5508382e9bcd9f2706e517a1606b961747b6f4180e7b5fb4925ec4a1851fdf54",
        case: :lower
      )
  @solid_id VoxelRegion.Prefab.Fine.solid_id()
  @solid_alt_id VoxelRegion.Prefab.Fine.solid_alt_id()
  @a {14, 8, 16}

  setup do
    root =
      Path.join(System.tmp_dir!(), "fine64-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: Source,
      log: VoxelRegion.TestSupport.Log,
      root: root,
      name: nil,
      observer: self(),
      property_catalog_path: Path.join(@path, "properties.json"),
      prefab_catalog_path: Path.join(@path, "prefabs"),
      gm_tools: true,
      production_materials: [11, 19, 21]
    ]

    actor = %{
      cid: 1001,
      gate: self(),
      identity: :fine,
      eye: {2.0625, 1.0625, 0.0625},
      tick_us: 16667,
      refresh: &Actor.tool_context/2
    }

    %{
      w: start_supervised!({World, opts}),
      opts: opts,
      actor: Map.put(actor, :player, start_supervised!({Actor, actor}))
    }
  end

  defp intent(c, n, anchor \\ @a),
    do:
      World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
        definition_id: @id,
        orientation: 0,
        anchor: anchor,
        client_intent_seq: n
      })

  defp remove(c, n, id),
    do:
      World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
        instance_id: id,
        client_intent_seq: n
      })

  defp balance(w), do: Enum.find(World.material_balances(w, 1001), &(&1.material == 11)).balance

  defp restart(c) do
    stop_supervised!(World)
    %{c | w: start_supervised!({World, c.opts})}
  end

  defp subscribe(w) do
    :ok = World.canonical_snapshot_and_subscribe(w, {{0, 0, 0}, {1, 1, 1}}, self(), :fine, false)
    assert_receive {:canonical_snapshot, :fine, snap}, 5000
    snap
  end

  test "规范青岚单叶与 24 向实际覆盖", c do
    bytes = File.read!(Path.join(@path, "prefabs/fine64_decor.vxpd"))
    assert :crypto.hash(:sha256, bytes) == @id
    assert {:ok, leaf} = Prefab.decode(bytes)
    assert Prefab.encode(leaf) == bytes
    assert {:error, :fine_unsupported} = World.publish_prefab(c.w, c.actor, bytes, "fine")

    assert length(World.published_prefabs(c.w)) ==
             length(:json.decode(File.read!(Path.join(@path, "prefabs/manifest.json"))))

    for o <- 0..23 do
      assert {:ok, cells} = World.prefab_cells(c.w, @id, {-16, 16, -16}, o)
      assert length(cells) == 14

      assert Enum.all?(cells, fn {{x, y, z}, 11} ->
               x in -20..-13 and y in 12..19 and z in -20..-13
             end)
    end
  end

  test "保护、无视线和非本人拆除拒绝，作者件没有提款资格", c do
    assert {:ok, n} = World.place_prefab(c.w, @id, @a, 0)
    assert {:error, :forbidden} = remove(c, 1, {n, 0})
    assert balance(c.w) == 0
    assert {:ok, _} = World.material_supply(c.w, 1001, "protected", %{11 => 20000})
    assert {:ok, _} = World.author_regions(c.w, [%{holder: :reserved, min: {3, 2}, max: {4, 2}}])
    assert {:error, :protected_region} = intent(c, 2, {24, 8, 16})
    assert {:ok, _} = World.apply_edits(c.w, for(x <- 0..3, y <- 0..2, do: {{x, y, 1}, 11}))
    assert {:error, :out_of_reach} = intent(c, 3, {8, 8, 16})
    assert balance(c.w) == 20000
  end

  test "追加明确失败时没有余额、后像或在世副作用", c do
    assert {:ok, n} = World.material_supply(c.w, 1001, "disk", %{11 => 20000})
    subscribe(c.w)
    File.write!(Path.join(c.opts[:root], "overlay.log.reject"), "")
    assert {:error, :fine_commit_failed} = intent(c, 1)
    assert World.seq(c.w) == n
    assert balance(c.w) == 20000
    assert {:error, :instance_not_found} = World.instance_cells(c.w, {n + 1, 0})
    refute_received {:canonical_delta, _}
  end

  test "官方单件同一三维块最多 256 份，竖直相邻块单独计量", c do
    for x <- 0..15, y <- 0..15 do
      assert {:ok, _} = World.place_prefab(c.w, @id, {4 * x, 4 * y, 0}, 0)
    end

    assert {:error, :density_exceeded} = World.place_prefab(c.w, @id, {0, 0, 2}, 0)
    assert {:ok, _} = World.place_prefab(c.w, @id, {0, 128, 2}, 0)
  end

  test "只读 canonical feed 安装后像，末件墓碑清空", c do
    box = {{0, 0, 0}, {1, 1, 1}}
    assert {:ok, _} = World.material_supply(c.w, 1001, "replica", %{11 => 20000})
    assert {:ok, n} = intent(c, 1)
    assert :ok = World.canonical_snapshot_and_subscribe(c.w, box, self(), :rep, false)

    assert_receive {:canonical_snapshot, :rep,
                    %{transaction_seq: ^n, regions: [{{0, 0, 0}, <<"VXRF", _::binary>>}]}},
                   5000

    assert {:ok, m} = remove(c, 2, {n, 0})
    assert_receive {:canonical_delta, %{transaction_seq: ^m, chunks: []}}, 5000
    assert :ok = World.canonical_snapshot_and_subscribe(c.w, box, self(), :clear, false)

    assert_receive {:canonical_snapshot, :clear,
                    %{regions: [{{0, 0, 0}, <<"VXR4", _::binary>>}]}},
                   5000
  end

  test "零槽事务只结算一次，静止订阅收到完整后像与末件清空", c do
    assert {:error, :insufficient_material} = intent(c, 1)
    assert {:ok, _} = World.material_supply(c.w, 1001, "fine", %{11 => 20000})
    start = balance(c.w)
    subscribe(c.w)
    assert {:ok, n} = intent(c, 3)

    assert_receive {:canonical_delta,
                    %{transaction_seq: ^n, chunks: [], solid_ops: [], transaction: tx}},
                   5000

    assert Enum.any?(tx.entries, &match?(%{payload: <<"VXRF", _::binary>>}, &1))
    assert {:ok, ^n} = intent(c, 3)
    id = {n, 0}
    assert {:ok, cells} = World.instance_cells(c.w, id)
    assert Enum.sort(cells) == [{1, 1, 2}, {2, 1, 2}]
    assert balance(c.w) == start - 16992
    assert {:error, :occupied} = intent(c, 4)
    assert {:error, :fine_unsupported} = World.remove_prefab(c.w, id)
    assert {:error, :fine_unsupported} = World.replace_prefab(c.w, id, @id)

    assert {:error, :fine_unsupported} =
             World.gm(c.w, "move", :move_instance, %{instance: id, anchor: @a, orientation: 0})

    assert {:error, :fine_unsupported} =
             World.city_unit_intent(c.w, c.actor, {"p", 1, "u"}, %{
               kind: :prefab,
               definition_id: @id,
               anchor_micro: @a,
               orientation: 0
             })

    # 跨类替换（Decor -> Solid）必须拒绝 :fine_unsupported
    assert {:error, :fine_unsupported} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @solid_id,
               instance_id: id,
               client_intent_seq: 5
             })

    assert World.seq(c.w) == n
    c = restart(c)
    assert {:ok, _} = World.instance_cells(c.w, id)
    assert [{{0, 0, 0}, <<"VXRF", _::binary>>}] = subscribe(c.w).regions
    assert {:ok, m} = remove(c, 6, id)

    assert_receive {:canonical_delta,
                    %{transaction_seq: ^m, chunks: [], solid_ops: [], transaction: tx}},
                   5000

    assert Enum.any?(tx.entries, &match?(%{payload: <<"VXR4", _::binary>>}, &1))
    assert {:ok, ^m} = remove(c, 6, id)
    assert {:error, :instance_not_found} = remove(c, 7, id)
    c = restart(c)
    assert {:error, :instance_not_found} = World.instance_cells(c.w, id)
    assert balance(c.w) == start
  end

  test "Phase 2 Solid 碰撞阻挡、同类原子替换、冲突矩阵、胶囊准入与跨区冷启", c do
    assert {:ok, _} = World.material_supply(c.w, 1001, "solid", %{11 => 2_097_152})
    start = balance(c.w)
    :ok = World.canonical_snapshot_and_subscribe(c.w, {{-1, 0, 0}, {1, 1, 1}}, self(), :p2, false)
    assert_receive {:canonical_snapshot, :p2, _}, 5000

    # 1) 胶囊压身拒绝 :occupied_by_body（不扣料、不发增量）
    body_actor =
      Map.put(c.actor, :body_capsules, [
        %{
          cid: 2002,
          position: {2.125, 1.5, 2.125},
          profile: %{radius: 0.35, half_height: 0.9, skin: 0.01}
        }
      ])

    assert {:error, :occupied_by_body} =
             World.prefab_intent(c.w, body_actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 1
             })

    assert balance(c.w) == start

    # 2) 放置官方 Solid（168 砖 -> q = 688,128），必须产出 128³ 真实碰撞 chunk，且未置位中空窗格为 0
    assert {:ok, n1} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 2
             })

    assert_receive {:canonical_delta, %{transaction_seq: ^n1, chunks: [chunk1], solid_ops: []}},
                   5000

    assert chunk1.coord == {0, 0, 0}
    assert chunk1.n == 128

    # (16,8,16) 是左下柱实心砖 -> 阻挡 > 0；(18,10,16) 是中心镂空窗格 -> 0（可通行）
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk1, {16, 8, 16}) > 0
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk1, {18, 10, 16}) == 0
    assert balance(c.w) == start - 688_128

    # 3) 反向写拦截：普通宏格写、另一 Solid 同宏格均拒绝 :occupied；Decor 同宏格允许
    assert {:error, :occupied} = World.apply_edits(c.w, [{{2, 1, 2}, 11}])

    assert {:error, :occupied} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_alt_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 3
             })

    assert {:ok, n_decor} = intent(c, 4, {16, 8, 16})
    assert_receive {:canonical_delta, %{transaction_seq: ^n_decor, chunks: []}}, 5000
    assert {:ok, _} = remove(c, 5, {n_decor, 0})
    assert_receive {:canonical_delta, %{chunks: []}}, 5000

    # 4) 跨类替换（Solid -> Decor）拒 :fine_unsupported；同类原子替换（Solid -> SolidAlt）单笔净退 327,680 并刷新碰撞
    assert {:error, :fine_unsupported} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @id,
               instance_id: {n1, 0},
               client_intent_seq: 6
             })

    assert {:ok, n2} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @solid_alt_id,
               instance_id: {n1, 0},
               client_intent_seq: 7
             })

    assert_receive {:canonical_delta, %{transaction_seq: ^n2, chunks: [chunk2]}}, 5000
    assert chunk2.n == 128
    # 旧高柱 (16,14,16) 已随替换清除为 0，新阶梯底座 (16,8,16) 仍阻挡
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk2, {16, 14, 16}) == 0
    assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk2, {16, 8, 16}) > 0
    assert balance(c.w) == start - 360_448
    assert {:error, :instance_not_found} = World.instance_cells(c.w, {n1, 0})
    assert {:ok, _} = World.instance_cells(c.w, {n2, 0})

    # 5) 拆除 SolidAlt 恢复 16³ 碰撞 chunk 并全额退料
    assert {:ok, n3} = remove(c, 8, {n2, 0})
    assert_receive {:canonical_delta, %{transaction_seq: ^n3, chunks: [chunk3]}}, 5000
    assert chunk3.n == 16
    assert balance(c.w) == start

    # 6) 跨区负轴 Solid（anchor = {-4, 8, 8} 跨越 region {-1,0,0} 与 {0,0,0}）双向发布与冷启恢复
    assert {:ok, n4} = World.place_prefab(c.w, @solid_id, {-4, 8, 8}, 0)

    assert_receive {:canonical_delta,
                    %{transaction_seq: ^n4, chunks: cross_chunks, transaction: cross_tx}},
                   5000

    assert Enum.sort(Enum.map(cross_chunks, & &1.coord)) == [{-1, 0, 0}, {0, 0, 0}]

    vxrf_regions =
      for %{payload: <<"VXRF", _::binary>> = bin} <- cross_tx.entries do
        {:ok, h} = MmoContracts.Voxel.Codec.decode_payload_header(bin)
        h.region
      end

    assert Enum.sort(vxrf_regions) == [{-1, 0, 0}, {0, 0, 0}]
    c = restart(c)
    assert {:ok, cells} = World.instance_cells(c.w, {n4, 0})
    assert {-1, 1, 1} in cells and {0, 1, 1} in cells

    # 7) 派生索引反例：日志追加失败不得污染派生索引（同位立即重试仍可放置），替换/拆除精确释放旧占位
    File.write!(Path.join(c.opts[:root], "overlay.log.reject"), "")

    assert {:error, :fine_commit_failed} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 9
             })

    File.rm!(Path.join(c.opts[:root], "overlay.log.reject"))
    # 若失败时派生索引未回滚，此处会误报 :occupied
    assert {:ok, n5} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 10
             })

    # 替换成 SolidAlt（不占高处 {2,1,2} 以外的旧宏格后，相邻可立即正常编辑），再拆完恢复可编辑
    assert {:ok, n6} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @solid_alt_id,
               instance_id: {n5, 0},
               client_intent_seq: 11
             })

    assert {:ok, _} = remove(c, 12, {n6, 0})
    # 末件拆除后派生 solid_by_cell 必须彻底清空，普通编辑立即恢复允许
    assert {:ok, _} = World.apply_edits(c.w, [{{2, 1, 2}, 11}])
  end

  test "跨保护区 Fine64 Solid 敲击本方半边砖不被邻格保护误拒", c do
    assert {:ok, n} = World.place_prefab(c.w, @solid_id, {12, 8, 16}, 0)

    assert {:ok, _} =
             World.author_regions(c.w, [%{holder: {:character, 2002}, min: {1, 2}, max: {1, 2}}])

    {:ok, cells} = World.instance_cells(c.w, {n, 0})
    assert {1, 1, 2} in cells and {2, 1, 2} in cells

    base_actor = %{
      cid: 1001,
      gate: self(),
      identity: :fine_shield,
      eye: {2.4375, 1.0625, 0.0625},
      tick_us: 16667,
      refresh: &Actor.tool_context/2
    }

    eye_actor =
      Map.merge(base_actor, %{
        player:
          Supervisor.child_spec({Actor, base_actor}, id: :fine_shield_actor)
          |> start_supervised!(),
        received_us: 2_000_000
      })

    req = %{
      request_id: 1,
      client_intent_seq: 1,
      action: 1,
      tool_id: 1,
      direction: {0.0, 0.0, 1.0},
      micro: {19, 8, 16},
      granularity: 1,
      incarnation: n,
      owner: {n, 0},
      material: 11
    }

    assert {:ok, _} = World.tool_intent(c.w, eye_actor, req)
    after_cells = MmoContracts.Voxel.Fine.cells(:sys.get_state(c.w).instances[{n, 0}])
    assert length(after_cells) < 168
    assert Enum.count(after_cells, fn {{x, _, _}, _} -> x < 16 end) == 84
    refute List.keymember?(after_cells, req.micro, 0)
  end

  test "普通蓝图内置附件邻接宏格与 Fine64 Solid 双向放置顺序无关互斥", c do
    definition = %{
      cells: [],
      macro_cells: [{{0, 0, 0}, 19}],
      children: [],
      attachments: [%{slot: 1, kind: 0, axis: 1, anchor: {0, 8, 0}, size: 8, material: 11}]
    }

    dir = Path.join(c.opts[:root], "posts")
    File.mkdir_p!(dir)
    bytes = Prefab.encode(definition)
    File.write!(Path.join(dir, "post.vxpd"), bytes)
    assert :ok = World.publish_prefabs(c.w, dir)
    post = :crypto.hash(:sha256, bytes)

    # 顺序 A：先放 Fine64 Solid（占 {2,2,2}），后放带顶面石片附件的木柱（主格 {2,1,2}，附件邻接 {2,2,2}）
    assert {:ok, _} = World.place_prefab(c.w, @solid_id, {16, 16, 16}, 0)
    assert {:error, :occupied} = World.place_prefab(c.w, post, {16, 8, 16}, 0)
    assert map_size(:sys.get_state(c.w).attachments) == 0

    # 顺序 B（独立未占坐标 {4,1,2}/{4,2,2}，零私有状态篡改）：先放带附件木柱，后放 Fine64 Solid
    assert {:ok, _} = World.place_prefab(c.w, post, {32, 8, 16}, 0)
    assert {:error, :occupied} = World.place_prefab(c.w, @solid_id, {32, 16, 16}, 0)
  end

  test "material_snapshot 包含 Fine64 Solid 活砖并保持 Decor 非阻挡语义", c do
    assert {:ok, _} = World.material_supply(c.w, 1001, "snap", %{11 => 2_097_152})

    assert {:ok, n_solid} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {-4, 8, 8},
               client_intent_seq: 1
             })

    assert {:ok, _n_decor} = World.place_prefab(c.w, @id, {24, 8, 16}, 0)

    %{probe_occupancy: [solid_row, decor_row]} =
      World.material_snapshot(c.w, [], [{0, 1, 1}, {3, 1, 2}], :micro)

    assert solid_row.refined == true

    assert [%{material: 11, instance: [^n_solid, 0], count: 84, placed_by: 1001}] =
             solid_row.slots

    assert length(solid_row.micro_cells) == 84

    assert decor_row.refined == false
    assert decor_row.slots == []
    refute Map.has_key?(decor_row, :micro_cells)
  end

  test "隔离创意沙盒（creative_supply?）空包可放置、替换与拆除 Fine64 且零余额漂移", c do
    stop_supervised!(World)

    {:ok, profile} =
      MmoContracts.WorldProfile.sandbox_default("sbx_fine_creative", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false}
      })

    assert MmoContracts.WorldProfile.creative_supply?(profile)
    w = start_supervised!({World, Keyword.put(c.opts, :world_profile, profile)})
    assert balance(w) == 0

    assert {:ok, n1} =
             World.prefab_intent(w, c.actor, :voxel_prefab_place_v1, %{
               definition_id: @solid_id,
               orientation: 0,
               anchor: {16, 8, 16},
               client_intent_seq: 1
             })

    assert balance(w) == 0

    assert {:ok, n2} =
             World.prefab_intent(w, c.actor, :voxel_prefab_replace_v1, %{
               definition_id: @solid_alt_id,
               instance_id: {n1, 0},
               client_intent_seq: 2
             })

    assert balance(w) == 0

    # 挥镐打碎创意免费放置的 Fine64 Solid 活砖，同样不得凭空铸出材料余额（防免扣可兑付）
    mine_actor = Map.put(c.actor, :received_us, 2_000_000)

    assert {:ok, _} =
             World.tool_intent(w, mine_actor, %{
               request_id: 10,
               client_intent_seq: 10,
               action: 1,
               tool_id: 1,
               direction: {0.0, 0.0, 1.0},
               micro: {16, 8, 16},
               granularity: 1,
               incarnation: n2,
               owner: {n2, 0},
               material: 11
             })

    assert balance(w) == 0

    assert {:ok, _} =
             World.prefab_intent(w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: {n2, 0},
               client_intent_seq: 3
             })

    assert balance(w) == 0
  end
end
