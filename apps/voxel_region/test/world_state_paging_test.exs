defmodule VoxelRegion.WorldStatePagingTest do
  @moduledoc """
  只测试 World、日志与实体切点。每例独立目录，PG 使用本 VM 独占测试库。
  供料、制作、装备和发布走真实入口，按切点检查物理行和冷启动读回。
  旧格式、删除和损坏只在停服后构造持久化夹具。WSL 在本应用执行
  mix test --no-start --include database test/world_state_paging_test.exs。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{OverlayLog, TestSupport, World}
  alias VoxelRegion.World.Pages
  alias DataService.Voxel.OverlayLogStore

  @cv 123
  @slots [{"head", 11}]
  @keys [:item_balances, :equipped_items, :equipped_loadouts, :prefab_licenses]
  @catalog Path.expand(
             "../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
             __DIR__
           )

  setup c do
    root =
      Path.join(System.tmp_dir!(), "p2_#{System.pid()}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "author"))
    on_exit(fn -> File.rm_rf!(root) end)

    if c[:database] do
      MmoTest.Database.start!()
      :ok = OverlayLogStore.reset_world(@cv)
      on_exit(fn -> OverlayLogStore.reset_world(@cv) end)
    end

    catalog = Path.join(root, "catalog.json")

    data =
      @catalog
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("items", MmoContracts.Items.default_raw_items())

    File.write!(catalog, Jason.encode!(data))

    opts = [
      source: TestSupport.Source,
      root: root,
      observer: self(),
      name: nil,
      log: c.backend,
      property_catalog_path: catalog,
      prefab_catalog_path: Path.join(root, "author"),
      production_materials: [11, 19, 24]
    ]

    %{opts: opts, handle: c.backend.open(root, @cv)}
  end

  defp world(c), do: start_supervised!({World, c.opts})

  defp actor(cid) do
    base = %{
      cid: cid,
      player: self(),
      gate: self(),
      eye: {2.5, 2.5, 2.5},
      feet: {2.5, 1.0, 2.5},
      tick_us: 16667
    }

    Map.merge(base, %{
      identity: {cid, 1},
      received_us: 100_000,
      clock_node: node(),
      refresh: fn _, _ -> {:ok, base} end
    })
  end

  defp craft(w, cid) do
    assert {:ok, _} =
             World.material_supply(w, cid, "p2-#{cid}", %{
               11 => 32 * 4096,
               19 => 32 * 4096,
               24 => 4 * 4096
             })

    assert {:ok, _} = World.craft_item(w, actor(cid), %{item_id: 1, slots: @slots})
    assert {:ok, _} = World.equip_item(w, cid, :main_hand, 1, @slots)
  end

  defp license(w, cid) do
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{cid, 0, 0}, 11}], children: []})
    assert {:ok, id} = World.publish_prefab(w, actor(cid), bytes, "作品#{cid}")
    assert {:ok, _} = World.set_prefab_license(w, actor(cid), id, :licensed_royalty, 500)
    id
  end

  for backend <- [OverlayLog.File, OverlayLog.Db] do
    describe inspect(backend) do
      @describetag backend: backend
      if backend == OverlayLog.Db do
        @describetag :database
      end

      test "全局行不再含实体，角色和授权独立写入", c do
        w = world(c)
        craft(w, 1)
        id = license(w, 1)
        assert :ok = World.compact(w)
        head = c.backend.load(c.handle)
        assert head.segments == []
        assert c.backend.page_keys(c.handle) == []

        assert {Map.take(Pages.decode(head.globals), @keys),
                head.world_state
                |> Enum.map(&{&1.domain, &1.entity_key})
                |> Enum.sort()} == {%{}, [{1, <<1::64>>}, {2, id}]}
      end

      test "只写变化角色，纯体素切点不写实体", c do
        w = world(c)
        craft(w, 1)
        craft(w, 2)
        license(w, 1)
        :ok = World.compact(w)
        assert {:ok, %{slots: []}} = World.unequip_item(w, 2, :main_hand)
        :ok = World.compact(w)
        assert written(c, World.seq(w)) == [{1, <<2::64>>}]
        assert {:ok, seq} = World.apply_edit(w, {1, 2, 3}, 11)
        :ok = World.compact(w)
        assert written(c, seq) == []
      end

      test "交易清空、授权删除后保留最新墓碑，回收旧版本后两次重启不复活", c do
        w = world(c)
        craft(w, 1)
        id = license(w, 1)
        :ok = World.compact(w)
        old = World.seq(w)

        assert {:ok, seq} =
                 World.settle_trade(
                   w,
                   "transfer",
                   [%{from: 1, to: 2, asset: {:item, 1, @slots, 1}}],
                   %{}
                 )

        stop_supervised!(World)

        # 玩法只提供改价，停服后从日志边界输入删除增量，验证同一后缀的回放与判脏。
        :ok =
          c.backend.append(c.handle, %{
            seq: seq + 1,
            entries: [],
            coarse: [],
            prefab_licenses: %{id => nil}
          })

        w = world(c)
        :ok = World.compact(w)
        stop_supervised!(World)
        c.backend.collect(c.handle, seq + 1, 100)
        assert written(c, old) == []
        head = c.backend.load(c.handle)

        values =
          Map.new(head.world_state, &{{&1.domain, &1.entity_key}, Pages.decode(&1.payload)})

        assert Map.fetch!(values, {1, <<1::64>>}) == %{balances: %{}, equipped_loadouts: %{}}
        assert Map.fetch!(values, {2, id}) == nil

        for _ <- 1..2 do
          w = world(c)
          assert World.item_balances(w, 1) == []
          assert World.equipment_state(w, 1).slots == []
          assert [%{item_id: 1, count: 1}] = World.item_balances(w, 2)
          assert %{mode: :public_free} = World.prefab_license_status(w, id, 2)
          stop_supervised!(World)
        end
      end

      test "旧全局行无后缀且已达硬限，自动发布新格式后可继续编辑", c do
        w = world(c)
        craft(w, 1)
        id = license(w, 1)
        expected = truth(w, [1], [id])
        cut = legacy_cut(c, w)
        opts = Keyword.put(c.opts, :persist_backlog, %{dirty_units: {1, 2, 2}})
        w = start_supervised!({World, opts})
        assert World.seq(w) == cut + 1
        await(fn -> World.stats(w).published_seq == cut + 1 end)
        assert written(c, cut + 1) == [{1, <<1::64>>}, {2, id}]
        g = Pages.decode(c.backend.load(c.handle).globals)
        assert g.page_format == 5
        assert Map.take(g, @keys) == %{}
        assert {:ok, seq} = World.apply_edit(w, {1, 2, 3}, 11)
        :ok = World.compact(w)
        stop_supervised!(World)
        assert written(c, seq) == []
        assert truth(world(c), [1], [id]) == expected
      end

      test "旧余额归零后自动追加卸下，重制同一栈且未压实时重启不会复活", c do
        w = world(c)
        craft(w, 1)
        :ok = World.compact(w)
        cut = World.seq(w)
        stop_supervised!(World)
        # 旧版日志只持久化余额清零，缺卸下增量。
        :ok =
          c.backend.append(c.handle, %{
            seq: cut + 1,
            entries: [],
            coarse: [],
            item_balances: %{{1, {1, @slots}} => 0}
          })

        w = world(c)
        assert World.equipment_state(w, 1).slots == []
        assert {:ok, _} = World.craft_item(w, actor(1), %{item_id: 1, slots: @slots})
        stop_supervised!(World)
        assert c.backend.prefix(c.handle) == cut
        w = world(c)
        assert [%{item_id: 1, count: 1}] = World.item_balances(w, 1)
        assert World.equipment_state(w, 1).slots == []
        assert World.seq(w) == cut + 3
      end

      test "缺目录的离线粗层重建保留装备", c do
        w = world(c)
        craft(w, 1)
        expected = World.equipment_state(w, 1)
        :ok = World.compact(w)
        stop_supervised!(World)

        assert {:ok, %{canonical_equal: true}} =
                 World.rebuild_coarse(Keyword.put(c.opts, :property_catalog_path, nil))

        assert World.equipment_state(world(c), 1) == expected
      end

      test "写回者收到 begin 前冻结，后续同键变更只进后缀", c do
        w = world(c)
        :ok = World.compact(w)
        craft(w, 1)
        id = license(w, 1)
        cut = World.seq(w)
        writer = :sys.get_state(w).page_store.writer
        :ok = :sys.suspend(writer)
        compact = Task.async(fn -> World.compact(w) end)

        try do
          # 已向写回进程投递 begin，但尚未确认，World 还不能抽取首批。
          await(fn ->
            {:messages, messages} = Process.info(writer, :messages)
            Enum.any?(messages, &match?({:"$gen_cast", {:begin, _, ^cut}}, &1))
          end)

          assert {:ok, %{slots: []}} = World.unequip_item(w, 1, :main_hand)
          assert {:ok, %{count: 2}} = World.craft_item(w, actor(1), %{item_id: 1, slots: @slots})
          assert {:ok, _} = World.set_prefab_license(w, actor(1), id, :licensed_royalty, 888)
        after
          :ok = :sys.resume(writer)
        end

        assert :ok = Task.await(compact, 10000)
        stop_supervised!(World)
        assert %{prefix: ^cut, world_state: rows} = c.backend.load(c.handle)
        values = Map.new(rows, &{{&1.domain, &1.entity_key}, Pages.decode(&1.payload)})
        stack = {1, @slots}
        assert values[{1, <<1::64>>}] == %{balances: %{stack => 1}, equipped_loadouts: %{main_hand: stack}}
        assert values[{2, id}].price == 500
        w = world(c)
        assert [%{count: 2}] = World.item_balances(w, 1)
        assert World.equipment_state(w, 1).slots == []
        assert World.prefab_license_status(w, id, 2).price == 888
      end

      test "20 个角色多堆叠和 10 份授权连同未压实的交易、装备和报价精确恢复", c do
        w = world(c)

        for cid <- 1..20 do
          craft(w, cid)
          assert {:ok, _} = World.craft_item(w, actor(cid), %{item_id: 5, slots: []})
        end

        ids = Enum.map(1..10, &license(w, &1))

        for {id, owner} <- Enum.with_index(ids, 1) do
          assert {:ok, _} =
                   World.grant_prefab_license(w, id, %{
                     purchase_id: "p2-license-#{owner}",
                     buyer_cid: owner + 10,
                     owner_cid: owner,
                     expected_price: 500
                   })
        end

        :ok = World.compact(w)
        cut = World.seq(w)
        assert length(written(c, cut)) == 30

        assert {:ok, _} =
                 World.settle_trade(
                   w,
                   "suffix",
                   [%{from: 3, to: 4, asset: {:item, 5, [], 1}}],
                   %{}
                 )

        assert {:ok, %{slots: []}} = World.unequip_item(w, 2, :main_hand)
        assert {:ok, _} = World.set_prefab_license(w, actor(1), hd(ids), :licensed_royalty, 888)
        expected = truth(w, 1..20, ids)
        stop_supervised!(World)
        assert c.backend.prefix(c.handle) == cut
        assert truth(world(c), 1..20, ids) == expected
      end

      test "清残留、回收及重置按世界隔离，未发布行不可见", c do
        b = c.backend
        dir = Path.join(c.opts[:root], "other")
        File.mkdir_p!(dir)
        other = b.open(dir, 124)
        if b == OverlayLog.Db, do: OverlayLogStore.reset_world(other)
        row = Pages.row({:world_state, :prefab_license, <<1::256>>}, nil)

        for h <- [c.handle, other] do
          for cut <- [1, 2] do
            :ok =
              b.publish(
                h,
                cut,
                [row],
                Pages.globals(%{seq: cut, protection: %{regions: %{}}, thermal: nil})
              )
          end

          :ok = b.write_pages(h, 3, [%{row | payload: World.PageCodec.encode_term(%{})}])
          assert [%{payload: p}] = b.load_head(h, Pages.activity_code()).world_state
          assert Pages.decode(p) == nil
        end

        assert b.collect(c.handle, 2, 100) == 2
        assert written(c, 1) == []
        assert written(c, 3) != []
        :ok = b.clear_unpublished(c.handle, 2)
        assert written(c, 3) == []
        assert written(c, 2) != []

        if b == OverlayLog.Db do
          :ok = OverlayLogStore.reset_world(c.handle)
          assert written(c, 2) == []
        end

        for cut <- 1..3, do: assert(written(%{c | handle: other}, cut) == [{2, <<1::256>>}])
      end
    end
  end

  @tag backend: OverlayLog.Db, database: true
  test "S6 冷空间页归档删除不影响角色实体与授权", c do
    w = world(c)
    craft(w, 1)
    id = license(w, 1)
    assert {:ok, cut} = World.apply_edit(w, {1, 2, 3}, 11)
    :ok = World.compact(w)
    expected = truth(w, [1], [id])
    stop_supervised!(World)
    rows = c.backend.load(c.handle).world_state
    path = Path.join(c.opts[:root], "cold.vxarchive")
    assert {:ok, stats} = VoxelRegion.PageArchive.archive_cold_pages(@cv, cut, path)
    assert stats.deleted_rows > 0
    assert %{segments: [], world_state: ^rows} = c.backend.load(c.handle)
    assert truth(world(c), [1], [id]) == expected
  end

  @tag backend: OverlayLog.Db, database: true
  test "PG 角色实体八槽整行往返，旧单槽切点自动迁为主手", c do
    # 只隔离胸甲的温度前置，全部库存走制作入口。
    path = c.opts[:property_catalog_path]
    data = path |> File.read!() |> Jason.decode!()
    rows = for row <- data["items"], do: if(row["item_id"] == 9, do: Map.delete(row, "station"), else: row)
    File.write!(path, Jason.encode!(Map.put(data, "items", rows)))
    w = world(c)
    craft(w, 1)

    slots = %{
      main_hand: {1, @slots}, off_hand: {7, [{"frame", 19}]}, head: {8, [{"lining", 19}]},
      chest: {9, [{"plate", 24}]}, hands: {10, [{"lining", 19}]}, legs: {11, [{"plate", 24}]},
      feet: {12, [{"sole", 19}]}, accessory: {13, [{"core", 11}]}
    }

    for {slot, {id, mats}} <- Map.delete(slots, :main_hand) do
      assert {:ok, _} = World.craft_item(w, actor(1), %{item_id: id, slots: mats})
      assert {:ok, _} = World.equip_item(w, 1, slot, id, mats)
    end

    sheet = World.equipment_state(w, 1)
    assert length(sheet.slots) == 8
    :ok = World.compact(w)
    stop_supervised!(World)
    head = c.backend.load(c.handle)
    assert [%{domain: 1, entity_key: <<1::64>>, payload: payload}] = head.world_state
    # 复用当前构建的模块路径。子进程不预热目录，也不能从测试代码预先获得槽位原子。
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    code = "System.argv() |> hd() |> Base.decode64!() |> VoxelRegion.World.Pages.decode() |> Map.fetch!(:equipped_loadouts) |> map_size() |> IO.write()"
    assert {"8", 0} = System.cmd("elixir", paths ++ ["-e", code, "--", Base.encode64(payload)], stderr_to_stdout: true)
    assert %{balances: balances, equipped_loadouts: ^slots} = Pages.decode(payload)
    assert Map.take(Pages.decode(head.globals), @keys) == %{}
    assert World.equipment_state(world(c), 1) == sheet
    stop_supervised!(World)

    legacy = World.PageCodec.encode_term(%{balances: balances, equipped: slots.main_hand})
    sql("UPDATE voxel_world_state SET payload=$3 WHERE content_version=$1 AND cut_seq=$2 AND domain=1", [@cv, head.prefix, legacy])
    globals = head.globals |> Pages.decode() |> Map.put(:page_format, 4) |> World.PageCodec.encode_term()
    sql("UPDATE voxel_world_globals SET payload=$3 WHERE content_version=$1 AND cut_seq=$2", [@cv, head.prefix, globals])
    w = world(c)
    assert [%{slot: 1, item_id: 1}] = World.equipment_state(w, 1).slots
    await(fn -> World.stats(w).published_seq == head.prefix + 1 end)
    assert [%{payload: migrated}] = c.backend.load(c.handle).world_state
    assert Pages.decode(migrated) == %{balances: balances, equipped_loadouts: %{main_hand: slots.main_hand}}
  end

  @bad_cid 18_446_744_073_709_551_617

  @tag backend: OverlayLog.File
  test "超宽角色不能供料、制作或改装备，合法角色仍能压实和恢复", c do
    w = world(c)
    craft(w, 1)
    :ok = World.compact(w)
    before = c.backend.load(c.handle)
    items = truth(w, [1], [])
    materials = World.material_balances(w, @bad_cid)

    results = [
      World.material_supply(w, @bad_cid, "overflow", %{11 => 131_072, 19 => 131_072}),
      World.craft_item(w, actor(@bad_cid), %{item_id: 1, slots: @slots}),
      World.equip_item(w, @bad_cid, :main_hand, 1, @slots),
      World.unequip_item(w, @bad_cid, :main_hand)
    ]

    assert results == List.duplicate({:error, :invalid_character_id}, 4)
    assert World.seq(w) == before.prefix
    assert World.material_balances(w, @bad_cid) == materials
    assert c.backend.load(c.handle) == before
    assert {:ok, _} = World.apply_edit(w, {1, 2, 3}, 11)
    :ok = World.compact(w)
    stop_supervised!(World)
    assert truth(world(c), [1], []) == items
  end

  @tag backend: OverlayLog.File
  test "超宽角色不能发布、设价或领取授权，拒绝时没有定义和发布文件", c do
    w = world(c)
    id = license(w, 1)
    :ok = World.compact(w)
    before = c.backend.load(c.handle)
    published = World.published_prefabs(w)
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{2, 0, 0}, 11}], children: []})
    key = :crypto.hash(:sha256, bytes)
    stem = Path.join([c.opts[:root], "prefabs", Base.encode16(key, case: :lower)])
    buyer = %{purchase_id: "overflow", buyer_cid: @bad_cid, owner_cid: 1, expected_price: 500}

    results = [
      World.publish_prefab(w, actor(@bad_cid), bytes, "越界发布"),
      World.set_prefab_license(w, actor(@bad_cid), key, :licensed_royalty, 500),
      World.grant_prefab_license(w, id, buyer),
      World.grant_prefab_license(w, id, %{buyer | buyer_cid: 2, owner_cid: @bad_cid})
    ]

    assert results == List.duplicate({:error, :invalid_character_id}, 4)
    refute File.exists?(stem <> ".pub")
    refute File.exists?(stem <> ".vxpd")
    assert World.seq(w) == before.prefix
    assert c.backend.load(c.handle) == before
    assert {:ok, _} = World.set_prefab_license(w, actor(1), id, :licensed_royalty, 600)
    :ok = World.compact(w)
    stop_supervised!(World)
    w = world(c)
    assert World.published_prefabs(w) == published
    assert %{owner: 1, price: 600} = World.prefab_license_status(w, id, 2)
  end

  # 停服后只改一项持久输入，测试实际启动拒绝，不能把异步写回者崩溃算作拒绝。
  for source <- [:globals, :suffix],
      field <- [:item_balances, :equipped_items, :prefab_licenses] do
    @tag backend: OverlayLog.File
    test "#{source} 中的 #{field} 含超宽角色键时拒绝启动", c do
      w = world(c)
      craft(w, 1)
      id = license(w, 1)
      stack = {1, @slots}

      bad =
        case unquote(field) do
          :item_balances ->
            %{item_balances: %{{@bad_cid, stack} => 1}}

          :equipped_items ->
            %{equipped_items: %{@bad_cid => stack}}

          :prefab_licenses ->
            %{
              prefab_licenses: %{
                id => %{owner: @bad_cid, mode: :public_free, price: 0, holders: MapSet.new()}
              }
            }
        end

      case unquote(source) do
        :globals ->
          legacy_cut(c, w, &Map.merge(&1, bad))

        :suffix ->
          :ok = World.compact(w)
          stop_supervised!(World)
          txn = Map.merge(%{seq: c.backend.prefix(c.handle) + 1, entries: [], coarse: []}, bad)
          :ok = c.backend.append(c.handle, txn)
      end

      assert {:error, {{%ArgumentError{}, _}, _}} = start_supervised({World, c.opts})
    end
  end

  @tag backend: OverlayLog.File
  test "迁移与失效装备只合并一笔维护提交，写失败时禁止带病启动", c do
    w = world(c)
    craft(w, 1)
    cut = legacy_cut(c, w, &Map.put(&1, :item_balances, %{}))
    File.write!(Path.join(c.opts[:root], "overlay.log.reject"), "")

    assert {:error, {{{:badmatch, {:error, :test_disk_failure}}, _}, _}} =
             start_supervised({World, Keyword.put(c.opts, :log, TestSupport.Log)})

    assert c.backend.prefix(c.handle) == cut
    w = world(c)
    :ok = World.compact(w)
    assert World.seq(w) == cut + 1
    assert [%{payload: payload}] = c.backend.load(c.handle).world_state
    assert Pages.decode(payload) == %{balances: %{}, equipped_loadouts: %{}}
  end

  @tag backend: OverlayLog.File
  test "旧全局行已有后缀时直接发布该序号", c do
    w = world(c)
    craft(w, 1)
    cut = legacy_cut(c, w)

    :ok =
      c.backend.append(c.handle, %{
        seq: cut + 1,
        entries: [],
        coarse: [],
        equipped_items: %{1 => nil}
      })

    w = world(c)
    await(fn -> World.stats(w).published_seq == cut + 1 end)
    assert World.seq(w) == cut + 1
    assert World.equipment_state(w, 1).slots == []
  end

  defp await(predicate) do
    assert Enum.any?(1..500, fn _ ->
             predicate.() or
               (
                 Process.sleep(10)
                 false
               )
           end)
  end

  defp legacy_cut(c, w, transform \\ &Function.identity/1) do
    :ok = World.compact(w)
    old = w |> TestSupport.LegacySave.checkpoint() |> Map.take(@keys)
    {slots, old} = Map.pop!(old, :equipped_loadouts)
    equipped = Map.new(slots, fn {cid, loadout} -> {cid, loadout.main_hand} end)
    old = old |> Map.put(:equipped_items, equipped) |> transform.()
    stop_supervised!(World)
    head = c.backend.load(c.handle)

    legacy =
      head.globals
      |> Pages.decode()
      |> Map.merge(old)
      |> Map.put(:page_format, 3)
      |> World.PageCodec.encode_term()

    replace_legacy(c, head.prefix, legacy)
    assert c.backend.load(c.handle).world_state == []
    head.prefix
  end

  defp truth(w, cids, ids) do
    {Map.new(cids, &{&1, {World.item_balances(w, &1), World.equipment_state(w, &1)}}),
     for(
       id <- ids,
       cid <- cids,
       into: %{},
       do: {{id, cid}, World.prefab_license_status(w, id, cid)}
     )}
  end

  defp sql(query, args), do: Ecto.Adapters.SQL.query!(DataService.Repo, query, args).rows
  defp file(path), do: Path.join(Path.dirname(path), "pages.etf")
  defp pages(path), do: path |> file() |> File.read!() |> :erlang.binary_to_term()

  defp written(%{backend: OverlayLog.Db, handle: cv}, cut) do
    for [d, k] <-
          sql(
            "SELECT domain, entity_key FROM voxel_world_state WHERE content_version=$1 AND cut_seq=$2 ORDER BY domain, entity_key",
            [cv, cut]
          ),
        do: {d, k}
  end

  defp written(%{backend: OverlayLog.File, handle: path}, cut) do
    Enum.sort(for {key, vs} <- pages(path).world_state, Map.has_key?(vs, cut), do: key)
  end

  defp replace_legacy(%{backend: OverlayLog.Db, handle: cv}, cut, payload) do
    sql("DELETE FROM voxel_world_state WHERE content_version=$1", [cv])

    sql("UPDATE voxel_world_globals SET payload=$3 WHERE content_version=$1 AND cut_seq=$2", [
      cv,
      cut,
      payload
    ])
  end

  defp replace_legacy(%{backend: OverlayLog.File, handle: path}, cut, payload) do
    legacy = pages(path) |> Map.delete(:world_state) |> put_in([:globals, cut], payload)
    File.write!(file(path), :erlang.term_to_binary(legacy))
  end
end

defmodule VoxelRegion.WorldStateAdmissionTest do
  @moduledoc "只测试实体存储键与持久化载荷接纳，不启动 World 和数据库。"
  use ExUnit.Case, async: true
  alias VoxelRegion.World.{Pages, PageCodec}
  @max 0xFFFF_FFFF_FFFF_FFFF
  @stack {1, [{"head", 11}]}
  @license %{owner: 1, mode: :licensed_royalty, price: 500, holders: MapSet.new([2])}

  defp install(d, k, v) do
    state = %{pages: Pages.new(), item_balances: %{}, equipped_loadouts: %{}, prefab_licenses: %{}}

    Pages.install_world_state(state, [
      %{domain: d, entity_key: k, payload: PageCodec.encode_term(v)}
    ])
  end

  test "角色实体键不截断" do
    value = %{balances: %{@stack => 1}, equipped: @stack}

    assert %{world_state: {1, <<@max::64>>}} =
             Pages.row({:world_state, :character_items, @max}, value)

    assert install(1, <<@max::64>>, value).equipped_loadouts == %{@max => %{main_hand: @stack}}

    for cid <- [@max + 1, @max + 2, 0] do
      assert_raise ArgumentError, fn ->
        Pages.row({:world_state, :character_items, cid}, value)
      end
    end
  end

  test "拒绝非法域、实体键、装备和非正数整行堆叠" do
    for {d, k, v} <- [
          {3, <<1::64>>, nil},
          {1, <<0::64>>, nil},
          {1, <<1>>, nil},
          {2, <<2>>, nil},
          {1, <<1::64>>, %{balances: %{}, equipped_loadouts: %{invalid: @stack}}},
          {1, <<1::64>>, %{balances: [], equipped: nil}},
          {1, <<1::64>>, %{balances: %{}, equipped: :invalid}},
          {1, <<1::64>>, %{balances: %{@stack => 0}, equipped: nil}},
          {1, <<1::64>>, %{balances: %{{1, [:bad]} => 1}, equipped: nil}}
        ] do
      assert_raise ArgumentError, fn -> install(d, k, v) end
    end
  end

  test "授权必须符合作者、报价、持有人契约，错误定位到域和作品" do
    id = <<1::256>>

    for bad <- [
          %{},
          42,
          %{@license | holders: []},
          %{@license | holders: MapSet.new([0])},
          %{@license | holders: MapSet.new([@max + 1])},
          %{@license | owner: @max + 1},
          %{@license | mode: :invalid},
          %{@license | price: 0},
          %{@license | mode: :public_free}
        ] do
      error = assert_raise ArgumentError, fn -> install(2, id, bad) end
      assert error.message =~ "domain=2"
      assert error.message =~ Base.encode16(id)
    end

    free = %{@license | mode: :public_free, price: 0}
    assert install(2, id, free).prefab_licenses == %{id => free}
  end
end
