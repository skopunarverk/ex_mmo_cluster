defmodule VoxelRegion.WindowSnapshotTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.World.{Cache, Pages, Payloads, Thermal, WindowSnapshot}
  alias VoxelRegion.{Damage, ThermalDomain}

  @box {{0, 0, 0}, {1, 1, 1}}

  # 只测试：冻结/运输不能遍历不相交属性；索引只定位键，属性值来自冻结时的 canonical damage。
  test "固定窗口的完整运输回合数不随远处属性行增长" do
    row = damage_row({0, 0, 0})
    key = Damage.key(row)
    base = %{empty() | damage: %{key => row}, pages: %{unit_damage: %{{:chunk, :damage, {0, 0, 0}} => MapSet.new([key])}}}
    far = Enum.reduce(1..59_200, base, fn n, state ->
      row = damage_row({n * 128, -128, 256})
      key = Damage.key(row)
      %{state | damage: Map.put(state.damage, key, row),
        pages: %{unit_damage: Map.put(state.pages.unit_damage, {:chunk, :damage, {n, -1, 2}}, MapSet.new([key]))}}
    end)
    assert elem(transfer(WindowSnapshot.freeze(far, @box)), 0) == elem(transfer(WindowSnapshot.freeze(base, @box)), 0)
    assert pulls(WindowSnapshot.freeze(far, @box)) == pulls(WindowSnapshot.freeze(base, @box))
    small = reductions(fn -> WindowSnapshot.freeze(base, @box) end)
    large = reductions(fn -> WindowSnapshot.freeze(far, @box) end)
    assert large < small * 2 + 2_000
  end

  test "负 XYZ 子块精确投影，并保留命中整件与附件的跨窗属性" do
    owner = {1, 1}
    rows = [damage_row({-128, -128, -128}), damage_row({-513, -128, -128}),
      %{damage_row({8192, 0, 0}) | granularity: 2, owner: owner},
      %{damage_row({8192, 0, 0}) | granularity: 3, owner: {7, 0}, incarnation: 7}]
    [inside, outside, component, attachment] = rows
    state = %{empty() | refined: %{{-16, -16, -16} => %{0 => {11, owner}}},
      instances: %{owner => %{definition_id: 1}}, prefabs: %{1 => %{presentation_bindings: %{}}},
      attachments: %{{0, 0, {-128, -128, -128}} => {7, 11}},
      damage: Map.new(rows, &{Damage.key(&1), &1}),
      pages: %{unit_damage: %{{:chunk, :damage, {-1, -1, -1}} => MapSet.new([Damage.key(inside)]),
        {:chunk, :damage, {-5, -1, -1}} => MapSet.new([Damage.key(outside)])}}}
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Canonical.index_attachments()
    {view, _} = transfer(WindowSnapshot.freeze(state, {{-1, -1, -1}, {0, 0, 0}}))
    assert view.damage == Map.new([inside, component, attachment], &{Damage.key(&1), &1})
  end

  test "原生热域首次写回的属性在日志提交前进入窗口索引，温度来自当前值" do
    row = damage_row({0, 0, 0})
    key = Damage.key(row)
    node = %{contacts: [], cell: {0, 0, 0}, cells: [{0, 0, 0}], damage_key: key, default: row}
    load = fn _ -> {{1.0, 1.0, 1000.0, 6.0, 293.15, nil, false, true, nil},
      {293.15, 1.0, 1.0, nil, 0.0, false, nil, nil}} end
    domain = ThermalDomain.sync(ThermalDomain.new(), %{hot: node}, :full, [], :test, nil, &{&1, false}, load)
    {domain, _} = ThermalDomain.index(domain, 0.0)
    domain = ThermalDomain.put_hot(domain, MapSet.new())
    {domain, _} = ThermalDomain.step(domain, 0.1, 0.0, 0.001, [], %{hot: 100.0}, [], [], [], {[], []}, [])
    state = empty() |> Map.put(:pages, Pages.new()) |> Map.put(:page_dirty, MapSet.new())
      |> Map.put(:liquid_units, %{}) |> Map.put(:thermal_work, %{domain: domain, extinguished: MapSet.new()})
    flushed = Thermal.flush(state, :window_test)
    assert flushed.pages.unit_damage[{:chunk, :damage, {0, 0, 0}}] == MapSet.new([key])
    assert flushed.page_dirty == MapSet.new()
    assert flushed.seq == state.seq
    {view, _} = transfer(WindowSnapshot.freeze(flushed, @box))
    assert_in_delta view.damage[key].temperature_kelvin, 303.15, 1.0e-8
  end

  test "待提交逐格索引只定位键，后续值替换与正式删除沿同一页生命周期" do
    for granularity <- [0, 1, 4] do
      row = %{damage_row({-1, 128, -129}) | granularity: granularity}
      key = Damage.key(row)
      unit = {:chunk, :damage, {-1, 1, -2}}
      state = %{empty() | pages: Pages.new(), damage: %{key => row}}
        |> Map.merge(%{attachment_owners: %{}, liquid_active: MapSet.new(), page_dirty: MapSet.new()})
        |> Pages.index_live_damage([key])
      assert state.pages.unit_damage[unit] == MapSet.new([key])
      assert state.page_dirty == MapSet.new()
      newer = %{row | hp: 0.5}
      {view, _} = transfer(WindowSnapshot.freeze(%{state | damage: %{key => newer}}, {{-1, 0, -1}, {0, 1, 0}}))
      assert view.damage == %{key => newer}
      deleted = Pages.remember(%{state | damage: %{}}, %{property_states: [row]})
      refute Map.has_key?(deleted.pages.damage_home, key)
      refute Map.has_key?(deleted.pages.unit_damage, unit)
      assert MapSet.member?(deleted.page_dirty, unit)
    end
  end

  defp damage_row(micro), do: %{granularity: 0, micro: micro, incarnation: 0,
    owner: {0, 0}, material: 11, seq: 0, hp: 1.0, max_hp: 1.0}

  defp pulls(cursor, n \\ 0) do
    case WindowSnapshot.next(cursor) do
      :done -> n
      {_, next} -> pulls(next, n + 1)
    end
  end

  test "L0 窗口只运输实际读取列，不携带世界其余层级的生成索引" do
    local = for x <- -1..1, z <- -1..1, into: %{}, do: {{0, x, z}, {1, 2, 3, 4}}
    remote = for x <- 1..21_824, into: %{}, do: {{1, x, 0}, {5, 6, 7, 8}}
    source = %{index: %{extent: 8192, bounds: Map.merge(local, remote)}}
    {view, _} = transfer(WindowSnapshot.freeze(%{empty() | source_state: source}, @box))
    assert view.source_state.index == %{extent: 8192, bounds: local}
    assert source.index.bounds[{1, 21_824, 0}] == {5, 6, 7, 8}
  end

  # 只测试：纯输入抽取／运输算法，不启动 World、数据库或生成器。所有远处记录均在窗口及 ring 之外。
  test "固定窗口的冻结成本不随远处互不相交的叶子数增长" do
    base = empty()

    far =
      Enum.reduce(1..2_000, base, fn n, s ->
        cell = {n * 128, 0, 0}
        owner = {1, n}
        slots = %{0 => {11, owner}}

        %{
          s
          | refined: Map.put(s.refined, cell, slots),
            refined_regions: Map.put(s.refined_regions, {n * 2, 0, 0}, %{cell => slots}),
            refined_region_owners: Map.put(s.refined_region_owners, {n * 2, 0, 0}, %{owner => 1}),
            refined_owners: Map.put(s.refined_owners, owner, MapSet.new([cell])),
            instances: Map.put(s.instances, owner, %{parent: nil, definition_id: 1})
        }
      end)

    WindowSnapshot.freeze(base, @box)
    small = reductions(fn -> WindowSnapshot.freeze(base, @box) end)
    large = reductions(fn -> WindowSnapshot.freeze(far, @box) end)
    assert large < small * 2 + 2_000

    assert transfer(WindowSnapshot.freeze(far, @box)) ==
             transfer(WindowSnapshot.freeze(base, @box))
  end

  test "保护区按自然记录运输，不复制无消费方的查询索引或整张嵌套表" do
    regions = Map.new(1..1_000, fn n -> {n, %{holder: n, rect: {n, n, n + 1, n + 1}}} end)
    state = %{empty() | protection: %{regions: regions, index: %{unused: regions}}}
    {view, max_words} = transfer(WindowSnapshot.freeze(state, @box))
    assert view.protection == %{regions: regions}
    assert max_words < div(:erts_debug.flat_size(regions), 2)
  end

  test "冻结只定位整件，不因相同宏格内微格变稠密而重复展开槽" do
    make = fn count ->
      owner = {1, 1}
      slots = Map.new(0..(count - 1), &{&1, {11, owner}})

      state = %{
        empty()
        | refined: Map.new(0..63, &{{&1, 0, 0}, slots}),
          instances: %{owner => %{definition_id: 1}},
          prefabs: %{1 => %{definition: %{}}}
      }

      VoxelRegion.World.Canonical.index_refined(state)
    end

    sparse = make.(1)
    dense = make.(512)
    WindowSnapshot.freeze(sparse, @box)
    small = reductions(fn -> WindowSnapshot.freeze(sparse, @box) end)
    large = reductions(fn -> WindowSnapshot.freeze(dense, @box) end)
    assert large < small * 2 + 2_000
  end

  defp reductions(fun) do
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    for _ <- 1..10, do: fun.()
    {:reductions, after_count} = Process.info(self(), :reductions)
    div(after_count - before, 10)
  end

  test "GeneratedStore 的窗口列保留原值、extent 与未建索引的 nil" do
    bounds = %{{0, -1, 1} => {1, 2, 3, 4}, {0, 1, -1} => {5, 6, 7, 8}}
    source = %{index: %{extent: 64, bounds: bounds}}
    {view, _} = transfer(WindowSnapshot.freeze(%{empty() | source_state: source}, @box))
    assert view.source_state == source
    {view, _} = transfer(WindowSnapshot.freeze(%{empty() | source_state: %{index: nil}}, @box))
    assert view.source_state == %{index: nil}
  end

  test "窗口树冠保留呈现绑定，但不携带无消费方的模板几何" do
    owner = {1, 1}
    cell = {0, 0, 0}

    state = %{
      empty()
      | macro_owner_regions: %{{0, 0, 0} => %{cell => owner}},
        instances: %{owner => %{definition_id: 7}},
        prefabs: %{
          # 生产 prefabs 条目是 Prefab.Catalog.Descriptor：呈现绑定在顶层，summary 等无窗口消费方。
          7 => %{
            presentation_bindings: %{58 => 2},
            summary: %{geometry: List.duplicate({cell, 58}, 1_000)}
          }
        },
        overlay: %{{0, cell} => {58, MmoContracts.Voxel.Skins.uniform(58)}},
        overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([cell])}
    }

    {view, _} = transfer(WindowSnapshot.freeze(state, @box))
    assert :erts_debug.flat_size(view.prefabs) < 100
    view = VoxelRegion.World.Canonical.index_macro_owners(view)
    {anchors, _, _, _, _} = VoxelRegion.World.Canopy.project(view, 0, {0, 0, 0})
    assert anchors == %{cell => {58, owner, 2}}
  end

  test "完整载荷与整件几何均命中时不搬微格，几何或目录改变后重新取完整输入" do
    owner = {1, 1}
    cell = {0, 0, 0}
    properties = %{digest: <<1::256>>, materials: %{11 => %{"max_hp_per_macro" => 512.0}}}

    {:ok, bytes, header} =
      VoxelRegion.TestSupport.Source.read(%{observer: self(), root: "unused"}, 0, {0, 0, 0})

    state =
      %{
        empty()
        | properties: properties,
          refined: %{cell => %{0 => {11, owner}}},
          instances: %{owner => %{definition_id: 7}},
          prefabs: %{7 => %{presentation_bindings: %{}}}
      }
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes, header)
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Observation.prepare_component_cache(@box)

    {warm, _} = transfer(WindowSnapshot.freeze(state, @box))
    assert warm.refined == %{}
    assert elem(warm.snapshot_geometry[owner], 0) == 1.0

    changed =
      VoxelRegion.World.Canonical.put_refined(state, cell, %{0 => {11, owner}, 1 => {11, owner}})

    {edited, _} = transfer(WindowSnapshot.freeze(Payloads.cache_delete(changed, {0, {0, 0, 0}}), @box))
    assert edited.refined == changed.refined
    assert edited.snapshot_geometry == %{}

    {catalog_changed, _} =
      transfer(
        WindowSnapshot.freeze(%{state | properties: %{properties | digest: <<2::256>>}}, @box)
      )

    assert catalog_changed.refined == state.refined
    assert catalog_changed.snapshot_geometry == %{}
  end

  test "异步整件几何只按自身输入接纳，无关 seq 前进仍命中，相关编辑拒绝旧结果" do
    alias VoxelRegion.World.{Canonical, Observation}
    owner = {1, 1}
    cell = {0, 0, 0}
    state = %{empty() | properties: %{digest: <<1::256>>, materials: %{11 => %{"max_hp_per_macro" => 512.0}}},
      refined: %{cell => %{0 => {11, owner}}}}
      |> Canonical.index_refined()
    dependencies = WindowSnapshot.geometry_inputs(state, @box)
    geometry = Observation.snapshot_component_geometry(state, @box, MapSet.new([owner]))
    accepted = WindowSnapshot.accept_geometry(%{state | seq: state.seq + 1}, dependencies, Map.to_list(geometry))
    assert Observation.cached_component_geometry(accepted, [owner]) == geometry
    changed = Canonical.put_refined(state, cell, %{0 => {11, owner}, 1 => {11, owner}})
    rejected = WindowSnapshot.accept_geometry(changed, dependencies, Map.to_list(geometry))
    assert Observation.cached_component_geometry(rejected, [owner]) == %{}
    catalog_changed = %{state | properties: %{state.properties | digest: <<2::256>>}}
    rejected = WindowSnapshot.accept_geometry(catalog_changed, dependencies, Map.to_list(geometry))
    assert Observation.cached_component_geometry(rejected, [owner]) == %{}
  end

  test "组装的临时 LRU 淘汰不能丢掉已经冻结的完整区域字节" do
    alias MmoContracts.Voxel.{Payload, Codec}
    source = %{observer: self(), root: "unused"}
    owner = {1, 0}
    definition = <<7::256>>

    record = %{
      definition_id: definition,
      anchor: {1536, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0
    }

    slots = %{0 => {11, owner}}
    {:ok, bytes, header} = VoxelRegion.TestSupport.Source.read(source, 0, {3, 0, 0})
    {:ok, base} = Payload.decode(bytes)

    payload = %{
      base
      | refined: %{Payload.cell_index({1, 1, 1}) => slots},
        instances: %{owner => record},
        format_version: 5
    }

    frozen = Payload.encode(payload, %{}, 0, header.content_version)
    {:ok, frozen_header} = Codec.decode_payload_header(frozen)

    cached =
      Map.new([1, 2], fn x ->
        {:ok, bytes, h} = VoxelRegion.TestSupport.Source.read(source, 0, {x, 0, 0})
        {{0, {x, 0, 0}}, {bytes, h}}
      end)
      |> Map.put({0, {3, 0, 0}}, {frozen, frozen_header})

    put_all = fn state ->
      Enum.reduce(cached, state, fn {key, {bytes, h}}, acc -> Payloads.cache_put(acc, key, bytes, h) end)
    end

    # 预算恰好容纳三条已缓存载荷（含 Cache 元信息权重）；组装端再生成区域 0 必然触发 LRU 淘汰。
    limit = Cache.stats(put_all.(%{empty() | cache: Cache.new(1_073_741_824)}).cache).bytes

    state =
      %{
        empty()
        | source: VoxelRegion.TestSupport.Source,
          source_state: source,
          cv: header.content_version,
          cache: Cache.new(limit),
          refined: %{{192, 0, 0} => slots},
          instances: %{owner => record},
          prefabs: %{definition => %{presentation_bindings: %{}}},
          snapshots: MapSet.new([{0, {3, 0, 0}}])
      }
      |> put_all.()
      |> VoxelRegion.World.Canonical.index_refined()

    assert Enum.sort(Payloads.cached_keys(state)) == Enum.sort(Map.keys(cached))
    box = {{0, 0, 0}, {4, 1, 1}}
    {view, _} = transfer(WindowSnapshot.freeze(state, box))
    assert view.refined == %{}
    assert {:ok, snapshot, _} = WindowSnapshot.build(view, box)
    assert Map.new(snapshot.regions)[{3, 0, 0}] == frozen
  end

  test "World 异步几何接纳保留无关提交结果，拒绝旧目录" do
    # 只测试：纯 World 回调的缓存接纳边界，不启动服务，不给运行中的 authority 注入状态。
    owner = {1, 0}
    old = %{digest: <<1::256>>, materials: %{}}
    token = make_ref()

    state =
      %{empty() | properties: old, seq: 1, refined: %{{0, 0, 0} => %{0 => {11, owner}}}}
      |> VoxelRegion.World.Canonical.index_refined()
      |> Map.merge(%{clock: {VoxelRegion.World.Clock, nil}, input_ready: :queue.new(),
        input_scheduled: false, thermal_run: nil, thermal_due: nil, liquid_due: nil,
        page_load: VoxelRegion.World.PageLoad.new(), page_store: %{level: :ok},
        residency: VoxelRegion.World.Residency.new(), world_profile: nil})
    state = Map.put(state, :canonical_snapshots, %{token => %{feed: self(),
      geometry_inputs: WindowSnapshot.geometry_inputs(state, @box)}})

    for current <- [%{state | seq: 2}, %{state | properties: %{old | digest: <<2::256>>}}] do
      assert {:reply, :ok, next} =
               VoxelRegion.World.handle_call(
                 {:window_geometry, token, [{owner, {1.0, MapSet.new(), []}}]},
                 {self(), make_ref()},
                 current
               )

      assert Map.has_key?(Map.get(next, :component_cache, %{}), owner) == (current.properties == old)
    end
  end

  # 回归（2026-12-19 奥尔图托尔 89.6 s properties_us）：WindowSnapshot.build 缺少派生 pages.fine 索引时，
  # owned_macro_observations 每格调用 target_at -> Fine.solid_at 都会全量重扫 view.instances（O(macro_owners × instances)）。
  test "WindowSnapshot.build 一次性重建 Fine 索引，大量宏格归属与实例下不退化为二次方扫描" do
    # 构造 500 个普通实例 + 2,000 个窗口内 macro_owners 宏格（改前：2,000 × 500 = 1,000,000 次 Fine.index_put 遍历）
    instances = Map.new(1..500, fn n -> {{1, n}, %{definition_id: 1}} end)
    macro_owners =
      for i <- 0..1_999, into: %{} do
        {{rem(i, 64), rem(div(i, 64), 32), div(i, 2048)}, {1, rem(i, 500) + 1}}
      end

    cells = Map.new(macro_owners, fn {cell, _} -> {{0, cell}, {11, 0}} end)
    overlay_cells = MapSet.new(Map.keys(macro_owners))
    {:ok, bytes, header} =
      VoxelRegion.TestSupport.Source.read(%{observer: self(), root: "unused"}, 0, {0, 0, 0})

    source = %{observer: self(), root: "unused"}

    properties = %{
      digest: <<1::256>>,
      materials: %{11 => %{"max_hp_per_macro" => 100.0, "defense" => 1.0}}
    }

    state =
      %{
        empty()
        | seq: 1,
          cv: header.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          properties: properties,
          instances: instances,
          prefabs: %{1 => %{presentation_bindings: %{}}},
          overlay: cells,
          overlay_regions: %{{0, {0, 0, 0}} => overlay_cells},
          region_bases: %{{0, {0, 0, 0}} => bytes},
          pages: Pages.new()
      }
      |> Map.put(:macro_owners, macro_owners)
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes, header)
      |> VoxelRegion.World.Canonical.index_macro_owners()

    {view, _} = transfer(WindowSnapshot.freeze(state, @box))
    {elapsed_us, {:ok, snapshot, built_view}} =
      :timer.tc(fn -> WindowSnapshot.build(view, @box, compact_property_batch: true) end)

    assert Map.has_key?(built_view, :pages) and Map.has_key?(built_view.pages, :fine)
    assert snapshot.preencoded_property_batch.stats.states == 2_000
    assert elapsed_us < 250_000
  end

  # 回归（2026-12-19 浮空岛接缝 29.9 s properties_us）：CollisionStream 岛侧接缝快照只消费 regions/chunks，
  # 传 include_properties: false 时不得冻结或编码 damage / epochs / macro_owners 属性行。
  test "include_properties: false 跳过属性冻结与属性行物化，仅保留区域载荷" do
    row = damage_row({0, 0, 0})
    key = Damage.key(row)
    {:ok, bytes, header} =
      VoxelRegion.TestSupport.Source.read(%{observer: self(), root: "unused"}, 0, {0, 0, 0})

    source = %{observer: self(), root: "unused"}
    properties = %{digest: <<1::256>>, materials: %{11 => %{"max_hp_per_macro" => 100.0, "defense" => 1.0}}}

    state =
      %{
        empty()
        | seq: 1,
          cv: header.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          properties: properties,
          damage: %{key => row},
          epochs: %{{0, 0, 0} => VoxelRegion.EpochChunk.from_map({0, 0, 0}, %{{0, 0, 0} => 5})},
          instances: %{{1, 1} => %{definition_id: 1}},
          prefabs: %{1 => %{presentation_bindings: %{}}},
          overlay: %{{0, {0, 0, 0}} => {11, 0}},
          overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([{0, 0, 0}])},
          region_bases: %{{0, {0, 0, 0}} => bytes},
          pages: %{Pages.new() | unit_damage: %{{:chunk, :damage, {0, 0, 0}} => MapSet.new([key])}}
      }
      |> Map.put(:macro_owners, %{{0, 0, 0} => {1, 1}})
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes, header)
      |> VoxelRegion.World.Canonical.index_macro_owners()

    {view, _} = transfer(WindowSnapshot.freeze(state, @box, include_properties: false))
    assert view.damage == %{}
    assert view.epochs == %{}
    assert {:ok, snapshot, _} = WindowSnapshot.build(view, @box, include_properties: false)
    assert length(snapshot.regions) == 1
    assert snapshot.property_states == []
    assert snapshot.epochs == %{}
  end

  # 回归（2026-12-19 奥图托尔 27 区串行编码 6.66 s + index_macro_owners 逐格调用 put_macro_owner）：
  # canonical_regions 对未缓存 L0 区并发物化并保持确定序与缓存写入；index_macro_owners/index_liquid 纯重建索引。
  test "canonical_regions 并发物化未缓存区并保持确定序，index_macro_owners/index_liquid 纯重建不触碰脏标记" do
    box = {{0, 0, 0}, {2, 1, 2}}
    coords = VoxelRegion.CollisionSource.regions(box)
    assert length(coords) == 4

    source = %{observer: self(), root: "unused"}
    {:ok, bytes0, header0} = VoxelRegion.TestSupport.Source.read(source, 0, {0, 0, 0})

    state =
      %{
        empty()
        | seq: 7,
          cv: header0.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source
      }
      |> Map.merge(%{
        macro_owners: %{{1, 1, 1} => {1, 1}, {65, 1, 1} => {1, 2}},
        liquid_units: %{{2, 2, 2} => 500}
      })
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes0, header0)
      |> VoxelRegion.World.Canonical.index_macro_owners()
      |> VoxelRegion.World.Canonical.index_liquid()

    assert state.macro_owner_regions[{0, 0, 0}] == %{{1, 1, 1} => {1, 1}}
    assert state.macro_owner_regions[{1, 0, 0}] == %{{65, 1, 1} => {1, 2}}
    assert state.macro_region_owners[{0, 0, 0}] == %{{1, 1} => 1}
    assert state.macro_owner_cells[{1, 1}] == MapSet.new([{1, 1, 1}])
    assert state.liquid_regions[{0, 0, 0}] == %{{2, 2, 2} => 500}

    captured = %{{0, {0, 0, 0}} => {bytes0, header0}}
    assert {:ok, regions, next_state} = Payloads.canonical_regions(state, coords, captured)
    assert Enum.map(regions, &elem(&1, 0)) == coords

    for coord <- coords do
      assert Payloads.cached?(next_state, {0, coord})
    end
  end

  # 回归（2026-12-20 公网奥城 731 pulls / 1.30s prepare_view）：
  # include_properties: false 碰撞路径只冻结未缓存区域 core 与 1 格 ring 所需的微格/宏格归属/液体，
  # 不得搬运已缓存邻区的 63×64×64 内部微格，且产出区域载荷与全量冻结逐字节一致。
  test "include_properties: false 只冻结未缓存区 core 与 1 格 ring，不搬运已缓存邻区内部微格" do
    alias MmoContracts.Voxel.Payload
    source = %{observer: self(), root: "unused"}
    {:ok, bytes1, header1} = VoxelRegion.TestSupport.Source.read(source, 0, {1, 0, 0})

    border_owner = {1, 1}
    interior_owner = {1, 2}
    border_cell = {64, 20, 5}
    liquid_border_cell = {64, 21, 5}
    interior_cells = for x <- 66..115, y <- 20..29, do: {x, y, 5}
    refined =
      Map.new(interior_cells, &{&1, %{0 => {11, interior_owner}}})
      |> Map.put(border_cell, %{0 => {11, border_owner}})

    state =
      %{
        empty()
        | seq: 5,
          cv: header1.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          refined: refined,
          overlay: %{{0, liquid_border_cell} => {21, MmoContracts.Voxel.Skins.uniform(21)}},
          overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([liquid_border_cell])},
          instances: %{
            border_owner => %{definition_id: <<1::256>>, parent_id: {0, 0}, anchor: {512, 160, 40}, orientation: 0, component_slot: 0},
            interior_owner => %{definition_id: <<1::256>>, parent_id: {0, 0}, anchor: {640, 160, 40}, orientation: 0, component_slot: 0}
          },
          prefabs: %{<<1::256>> => %{presentation_bindings: %{}}}
      }
      |> Map.merge(%{
        macro_owners: %{border_cell => border_owner, {80, 20, 5} => interior_owner},
        liquid_units: %{liquid_border_cell => 500, {80, 21, 5} => 500},
        snapshots: MapSet.new([{0, {0, 0, 0}}])
      })
      |> Payloads.cache_put({0, {1, 0, 0}}, bytes1, header1)
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Canonical.index_macro_owners()
      |> VoxelRegion.World.Canonical.index_liquid()

    box = {{0, 0, 0}, {2, 1, 1}}
    {view, _} = transfer(WindowSnapshot.freeze(state, box, include_properties: false))
    assert Map.keys(view.refined) == [border_cell]
    assert Map.keys(view.macro_owners) == [border_cell]
    assert Map.keys(view.liquid_units) == [liquid_border_cell]
    assert Map.has_key?(view.instances, border_owner)
    refute Map.has_key?(view.instances, interior_owner)

    # 产出载荷须保留 {0,0,0} 的 1 格 ring 边界微格与液体以及 {1,0,0} 的缓存字节，并与全量冻结逐字节一致。
    assert {:ok, snap, _} = WindowSnapshot.build(view, box, include_properties: false)
    {full_view, _} = transfer(WindowSnapshot.freeze(state, box, include_properties: true))
    assert {:ok, full_snap, _} = WindowSnapshot.build(full_view, box, include_properties: false)
    assert snap.regions == full_snap.regions
    regions = Map.new(snap.regions)
    assert regions[{1, 0, 0}] == MmoContracts.Voxel.Codec.stamp_payload_seq(bytes1, 5)
    {:ok, decoded0} = Payload.decode(regions[{0, 0, 0}])
    assert Map.has_key?(decoded0.refined, Payload.cell_index(Payload.local({0, 0, 0}, border_cell)))
    assert decoded0.liquid_units[Payload.cell_index(Payload.local({0, 0, 0}, liquid_border_cell))] == 500
  end

  test "全窗口载荷已命中缓存时，include_properties: false 不搬运微格、液体或外圈叠加" do
    source = %{observer: self(), root: "unused"}
    {:ok, bytes0, header0} = VoxelRegion.TestSupport.Source.read(source, 0, {0, 0, 0})

    state =
      %{
        empty()
        | seq: 3,
          cv: header0.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          refined: %{{1, 1, 1} => %{0 => {11, {1, 1}}}},
          overlay: %{{0, {3, 3, 3}} => {11, 0}, {0, {-5, 3, 3}} => {11, 0}},
          overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([{3, 3, 3}]), {0, {-1, 0, 0}} => MapSet.new([{-5, 3, 3}])},
          instances: %{{1, 1} => %{definition_id: 1}}
      }
      |> Map.put(:liquid_units, %{{2, 2, 2} => 500, {-5, 2, 2} => 500})
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes0, header0)
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Canonical.index_liquid()

    {view, _} = transfer(WindowSnapshot.freeze(state, @box, include_properties: false))
    assert view.refined == %{}
    assert view.liquid_units == %{}
    assert view.overlay == %{}
    assert view.overlay_regions == %{}
    assert {:ok, snap, _} = WindowSnapshot.build(view, @box, include_properties: false)
    assert length(snap.regions) == 1
  end

  test "freeze_properties 跳过载荷与外圈邻区、保留跨边界附件与局部液体，属性输出与完整快照逐行一致" do
    owner_cached = {1, 1}
    owner_missing = {1, 2}
    cell_cached = {1, 1, 1}
    cell_missing = {2, 1, 1}
    outer_cell = {-10, 1, 1}
    # 锚点在 {1,0,0}（near \ coords）的面附件，其 -1 侧支撑落在窗口内宏格 {63,1,1}。
    boundary_slot = {0, 0, {512, 8, 8}}
    boundary_aid = 99
    boundary_damage = %{damage_row({512, 8, 8}) | granularity: 3, owner: {boundary_aid, 0}, incarnation: boundary_aid, hp: 7.5, max_hp: 10.0} |> Map.merge(%{digest: <<1::256>>, flags: 0})
    source = %{observer: self(), root: "unused"}
    {:ok, bytes0, header0} = VoxelRegion.TestSupport.Source.read(source, 0, {0, 0, 0})
    properties = %{digest: <<1::256>>, materials: %{11 => %{"max_hp_per_macro" => 512.0, "defense" => 1.0}}}

    state =
      %{
        empty()
        | seq: 4,
          cv: header0.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          properties: properties,
          refined: %{cell_cached => %{0 => {11, owner_cached}}, cell_missing => %{0 => {11, owner_missing}}},
          overlay: %{{0, {5, 1, 1}} => {11, 0}, {0, outer_cell} => {11, 0}},
          overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([{5, 1, 1}]), {0, {-1, 0, 0}} => MapSet.new([outer_cell])},
          attachments: %{boundary_slot => {boundary_aid, 11}},
          damage: %{Damage.key(boundary_damage) => boundary_damage},
          instances: %{owner_cached => %{definition_id: 1}, owner_missing => %{definition_id: 1}},
          prefabs: %{1 => %{presentation_bindings: %{}}}
      }
      |> Map.merge(%{
        macro_owners: %{{5, 1, 1} => owner_cached, outer_cell => owner_missing},
        liquid_units: %{{6, 1, 1} => 500}
      })
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes0, header0)
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Canonical.index_macro_owners()
      |> VoxelRegion.World.Canonical.index_liquid()
      |> VoxelRegion.World.Canonical.index_attachments()

    # 仅预热 owner_cached 的整件几何缓存，owner_missing 保持未命中。
    cached_geom = VoxelRegion.World.Observation.snapshot_component_geometry(state, @box, MapSet.new([owner_cached]))
    state = VoxelRegion.World.Observation.remember_component_geometry(state, Map.to_list(cached_geom))

    {cursor, missing_inputs} = WindowSnapshot.freeze_properties(state, @box, compact_property_batch: true)
    assert Map.keys(missing_inputs) == [owner_missing]
    {prop_view, _} = transfer(cursor)
    assert prop_view.payloads == %{}
    assert prop_view.liquid_units == %{}
    refute Map.has_key?(prop_view.macro_owners, outer_cell)
    refute Map.has_key?(prop_view.overlay, {0, outer_cell})
    refute Map.has_key?(prop_view.refined, cell_cached)
    assert Map.has_key?(prop_view.refined, cell_missing)
    assert Map.has_key?(prop_view.attachments, boundary_slot)

    # 非紧凑模式直接逐行核对 property_states（含跨边界附件与两枚整件），紧凑模式核对预编码包等价。
    {props_plain, new_geometry} = WindowSnapshot.build_properties(prop_view, @box, [])
    {full_view, _} = transfer(WindowSnapshot.freeze(state, @box))
    {:ok, full_snap_plain, _} = WindowSnapshot.build(full_view, @box)
    assert Map.keys(new_geometry) == [owner_missing]
    assert Enum.sort_by(props_plain.property_states, &Damage.key/1) ==
             Enum.sort_by(full_snap_plain.property_states, &Damage.key/1)
    assert Enum.any?(props_plain.property_states, &(&1.granularity == 3 and &1.incarnation == boundary_aid and &1.hp == 7.5))

    {props, _} = WindowSnapshot.build_properties(prop_view, @box, compact_property_batch: true)
    {:ok, full_snap, _} = WindowSnapshot.build(full_view, @box, compact_property_batch: true)
    assert props.preencoded_property_batch.stats == full_snap.preencoded_property_batch.stats
  end

  test "freeze_properties 仅携带宏格与灵炁所需叠加，紧凑属性快路径与完整解码结果逐条等价" do
    owner1 = {1, 1}
    owner2 = {2, 3}
    skin11 = MmoContracts.Voxel.Skins.uniform(11)
    skin12 = MmoContracts.Voxel.Skins.uniform(12)
    source = %{observer: self(), root: "unused"}
    {:ok, bytes0, header0} = VoxelRegion.TestSupport.Source.read(source, 0, {0, 0, 0})

    properties = %{
      digest: <<7::256>>,
      materials: %{
        11 => %{"max_hp_per_macro" => 512.0, "defense" => 2.5, "heat_capacity_per_macro" => 1000.0},
        12 => %{"max_hp_per_macro" => 256.0, "defense" => 1.0}
      }
    }

    # 混合场景：常态未受损归属宏格（含 epoch>0 与 epoch=0、有热容与无热容）、受损归属宏格、灵炁偏离归属宏格、
    # 以及大量无归属纯地形叠加格（freeze_properties 不得搬运无消费方的非归属叠加格）。
    clean_cell_a = {2, 3, 4}
    clean_cell_b = {5, 6, 7}
    damaged_cell = {8, 9, 10}
    anima_cell = {11, 12, 13}
    unowned_cells = for x <- 20..39, y <- 20..24, z <- 20..21, do: {x, y, z}

    overlay =
      Map.new(unowned_cells, &{{0, &1}, {11, skin11}})
      |> Map.merge(%{
        {0, clean_cell_a} => {11, skin11},
        {0, clean_cell_b} => {12, skin12},
        {0, damaged_cell} => {11, skin11},
        {0, anima_cell} => {11, skin11}
      })

    overlay_regions = %{{0, {0, 0, 0}} => MapSet.new([clean_cell_a, clean_cell_b, damaged_cell, anima_cell | unowned_cells])}

    damaged_row =
      damage_row({64, 72, 80})
      |> Map.merge(%{
        granularity: 0,
        incarnation: 9,
        owner: owner1,
        material: 11,
        hp: 123.5,
        max_hp: 512.0,
        defense: 2.5,
        digest: <<7::256>>,
        seq: 1,
        request_id: 0,
        flags: 0,
        temperature_kelvin: 340.0
      })

    epochs =
      VoxelRegion.EpochChunk.merge(%{}, %{clean_cell_a => 42, damaged_cell => 9})

    state =
      %{
        empty()
        | seq: 15,
          cv: header0.content_version,
          source: VoxelRegion.TestSupport.Source,
          source_state: source,
          properties: properties,
          overlay: overlay,
          overlay_regions: overlay_regions,
          damage: %{Damage.key(damaged_row) => damaged_row},
          pages: %{
            Pages.new()
            | unit_damage: %{
                Pages.cell_unit(:damage, damaged_cell) => MapSet.new([Damage.key(damaged_row)])
              }
          },
          epochs: epochs,
          instances: %{owner1 => %{definition_id: 1}, owner2 => %{definition_id: 1}},
          prefabs: %{1 => %{presentation_bindings: %{}}},
          thermal: %{config: %{"ambient_kelvin" => 293.15}, structures: %{}},
          magic: %{anima: %{background_j_per_m3: 80.0, half_life_s: 60.0}},
          anima: %{anima_cell => %{a_j: 12.5, at_us: 999}}
      }
      |> Map.merge(%{
        macro_owners: %{
          clean_cell_a => owner1,
          clean_cell_b => owner2,
          damaged_cell => owner1,
          anima_cell => owner1
        },
        liquid_units: %{}
      })
      |> Payloads.cache_put({0, {0, 0, 0}}, bytes0, header0)
      |> VoxelRegion.World.Canonical.index_macro_owners()

    {cursor, _} = WindowSnapshot.freeze_properties(state, @box, compact_property_batch: true)
    {prop_view, _} = transfer(cursor)

    # 非归属且非灵炁的叠加格不应随属性游标搬运。
    refute Map.has_key?(prop_view.overlay, {0, hd(unowned_cells)})
    assert Map.has_key?(prop_view.overlay, {0, clean_cell_a})

    {props_compact, _} = WindowSnapshot.build_properties(prop_view, @box, compact_property_batch: true)
    {full_view, _} = transfer(WindowSnapshot.freeze(state, @box))
    {:ok, full_plain, _} = WindowSnapshot.build(full_view, @box)
    {:ok, full_compact, _} = WindowSnapshot.build(full_view, @box, compact_property_batch: true)

    assert props_compact.preencoded_property_batch.stats.states == full_compact.preencoded_property_batch.stats.states
    assert props_compact.preencoded_property_batch.stats.epochs == full_compact.preencoded_property_batch.stats.epochs
    assert props_compact.preencoded_property_batch.stats.body_bytes == full_compact.preencoded_property_batch.stats.body_bytes

    # 经统一线协议解码核对每一条属性状态与完整明文快照逐项等价。
    decode_batch = fn batch ->
      msg = %MmoContracts.Voxel.PropertyBatch{
        identity: %{session_epoch: 1, scene_id: 2, scene_epoch: 3},
        transaction_seq: batch.transaction_seq,
        l0_min: batch.l0_min,
        l0_max_exclusive: batch.l0_max_exclusive,
        complete: batch.complete,
        hp_enabled: 0,
        digest: <<0::256>>,
        thermal_enabled: 0,
        ambient_kelvin: 0.0,
        epochs: %{},
        states: [],
        preencoded_payload: batch.payload
      }

      {:ok, wire} = MmoContracts.Voxel.Codec.encode_m1(msg)
      {:ok, decoded} = MmoContracts.Voxel.Codec.decode_m1(wire)
      Enum.sort(decoded.states)
    end

    compact_bins = decode_batch.(props_compact.preencoded_property_batch)
    full_bins = decode_batch.(full_compact.preencoded_property_batch)

    expected_bins =
      full_plain.property_states
      |> Enum.map(fn row ->
        {:ok, b} = MmoContracts.Voxel.Codec.encode({:voxel_property_state, row})
        IO.iodata_to_binary(b)
      end)
      |> Enum.sort()

    assert compact_bins == full_bins
    assert compact_bins == expected_bins
    assert Enum.any?(full_plain.property_states, &(&1.micro == {64, 72, 80} and &1.hp == 123.5))
    assert Enum.any?(full_plain.property_states, &(&1.micro == {88, 96, 104} and &1.anima_j == 12.5))
    assert Enum.any?(full_plain.property_states, &(&1.micro == {16, 24, 32} and &1.incarnation == 42 and &1.hp == 512.0))

    {props_plain, _} = WindowSnapshot.build_properties(prop_view, @box, [])
    assert Enum.sort_by(props_plain.property_states, &Damage.key/1) ==
             Enum.sort_by(full_plain.property_states, &Damage.key/1)
  end

  test "Payloads.with_refined 与 Canopy.project 走归属者索引，不随同区无绑定城建宏格数线性暴涨且保留 ring 邻区实例" do
    stone_owner = {1, 1}
    tree_owner = {2, 1}
    ring_owner = {3, 1}
    far_nb_owner = {4, 1}
    skin11 = MmoContracts.Voxel.Skins.uniform(11)
    skin58 = MmoContracts.Voxel.Skins.uniform(58)

    make_state = fn stone_count ->
      stone_cells =
        for i <- 0..(stone_count - 1),
            into: %{},
            do: {{1 + rem(i, 60), 1 + rem(div(i, 60), 60), 1 + div(i, 3600)}, stone_owner}

      macros =
        stone_cells
        |> Map.put({2, 2, 60}, tree_owner)
        |> Map.put({64, 5, 5}, ring_owner)
        |> Map.put({70, 5, 5}, far_nb_owner)

      %{
        empty()
        | seq: 7,
          cv: 1,
          instances: %{
            stone_owner => %{definition_id: 1, parent_id: {0, 0}},
            tree_owner => %{definition_id: 2, parent_id: {0, 0}},
            ring_owner => %{definition_id: 1, parent_id: {0, 0}},
            far_nb_owner => %{definition_id: 1, parent_id: {0, 0}}
          },
          prefabs: %{
            1 => %{presentation_bindings: %{}},
            2 => %{presentation_bindings: %{58 => 2}}
          },
          overlay: %{
            {0, {2, 2, 60}} => {58, skin58},
            {0, {64, 5, 5}} => {11, skin11}
          }
      }
      |> Map.put(:macro_owners, macros)
      |> VoxelRegion.World.Canonical.index_macro_owners()
    end

    sparse = make_state.(10)
    dense = make_state.(8_000)
    base_payload = %MmoContracts.Voxel.Payload{level: 0, region: {0, 0, 0}, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66), format_version: 4}

    {res_sparse, _} = Payloads.with_refined(sparse, base_payload)
    {res_dense, _} = Payloads.with_refined(dense, base_payload)

    assert Map.keys(res_dense.instances) |> Enum.sort() == [stone_owner, tree_owner, ring_owner]
    assert res_dense.instances == res_sparse.instances
    assert res_dense.canopy == %{{2, 2, 60} => {58, tree_owner, 2}}
    assert res_dense.canopy == res_sparse.canopy

    small = reductions(fn -> Payloads.with_refined(sparse, base_payload) end)
    large = reductions(fn -> Payloads.with_refined(dense, base_payload) end)
    assert large < small * 3 + 15_000, "with_refined 随无绑定城建宏格数线性暴涨: small=#{small} large=#{large}"
  end

  test "with_refined 空中心邻接正负坐标高密度邻区时输出严格等价且不随邻区内部格数线性暴涨" do
    # 回归（2026-12-20 线上奥尔图托尔空中心 {22,4,-19} 邻接高密度邻区耗时 312 ms）：
    # 仅探查 26 邻区与本区 66³ 跨度相交的 1 格边界（面/棱/角），不整表扫描邻区内部液体、宏格、细化格与附件。
    region = {22, 4, -19}
    {cx0, cy0, cz0} = {22 * 64, 4 * 64, -19 * 64}
    ring_macro = {10, 1}
    far_macro = {11, 1}
    ring_ref = {12, 1}
    far_ref = {13, 1}

    make_state = fn n ->
      # 4 类邻区内部填充（全在 {22,4,-19} 的 66³ 跨度外）
      nb_liq_interior =
        for i <- 0..(n - 1), into: %{} do
          # 分布在 -X 面邻区 {21,4,-19}、-X-Z 棱邻区 {21,4,-20}、角邻区 {21,3,-20} 与 +X 面邻区 {23,4,-19} 的内部
          {bx, by, bz} =
            case rem(i, 4) do
              0 -> {cx0 - 60, cy0 + 2, cz0 + 2}
              1 -> {cx0 - 60, cy0 + 2, cz0 - 60}
              2 -> {cx0 - 60, cy0 - 60, cz0 - 60}
              3 -> {cx0 + 68, cy0 + 2, cz0 + 2}
            end

          {{bx + rem(i, 50), by + rem(div(i, 50), 50), bz + div(i, 2500)}, 1_000}
        end

      # 精确 1 格边界液体（面、棱、角与正负边界）
      border_liq = %{
        {cx0 - 1, cy0 + 3, cz0 + 4} => 2_000,
        {cx0 - 1, cy0 + 5, cz0 - 1} => 3_000,
        {cx0 - 1, cy0 - 1, cz0 - 1} => 4_000,
        {cx0 + 64, cy0 + 63, cz0 + 64} => 5_000
      }

      nb_macro_interior =
        for i <- 0..(n - 1), into: %{} do
          # far_macro 跨多个邻区但不触及 {22,4,-19} 的 1 格边界
          {{cx0 - 60 + rem(i, 50), cy0 + 2 + rem(div(i, 50), 50), cz0 - 60 + div(i, 2500)}, far_macro}
        end

      border_macro = %{
        {cx0 - 1, cy0 + 10, cz0 - 1} => ring_macro
      }

      slot_ring = VoxelRegion.RefinedSlots.new(%{0 => {11, ring_ref}})
      slot_far = VoxelRegion.RefinedSlots.new(%{0 => {11, far_ref}})

      nb_ref_interior =
        for i <- 0..(div(n, 4)), into: %{} do
          {{cx0 - 50 + rem(i, 40), cy0 + 10 + rem(div(i, 40), 40), cz0 + 10 + div(i, 1600)}, slot_far}
        end

      border_ref = %{
        {cx0 - 1, cy0 + 12, cz0 + 12} => slot_ring,
        {cx0 + 64, cy0 - 1, cz0 + 64} => slot_ring
      }

      # 附件锚点微格：边界 [-8..519] 相对 {cx0*8, cy0*8, cz0*8}
      {ax0, ay0, az0} = {cx0 * 8, cy0 * 8, cz0 * 8}

      nb_att_interior =
        for i <- 0..199, into: %{} do
          {{0, 0, {ax0 - 400 + rem(i, 200), ay0 + 32, az0 + 32}}, {100 + i, 11}}
        end

      border_att = %{
        {0, 0, {ax0 - 8, ay0 + 16, az0 - 1}} => {1, 11},
        {0, 0, {ax0 + 519, ay0 + 519, az0 + 519}} => {2, 12}
      }

      empty()
      |> Map.merge(%{
        instances: %{
          ring_macro => %{definition_id: 1, parent_id: {0, 0}},
          far_macro => %{definition_id: 1, parent_id: {0, 0}},
          ring_ref => %{definition_id: 1, parent_id: {0, 0}},
          far_ref => %{definition_id: 1, parent_id: {0, 0}}
        },
        prefabs: %{1 => %{presentation_bindings: %{}}},
        liquid_units: Map.merge(nb_liq_interior, border_liq),
        macro_owners: Map.merge(nb_macro_interior, border_macro),
        refined: Map.merge(nb_ref_interior, border_ref),
        attachments: Map.merge(nb_att_interior, border_att)
      })
      |> VoxelRegion.World.Canonical.index_liquid()
      |> VoxelRegion.World.Canonical.index_macro_owners()
      |> VoxelRegion.World.Canonical.index_refined()
      |> VoxelRegion.World.Canonical.index_attachments()
    end

    sparse = make_state.(40)
    medium = make_state.(20_000)
    dense = make_state.(60_000)
    base_payload = %MmoContracts.Voxel.Payload{level: 0, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66), format_version: 4}

    {res_sparse, _} = Payloads.with_refined(sparse, base_payload)
    {res_dense, _} = Payloads.with_refined(dense, base_payload)

    assert res_dense.liquid_units == res_sparse.liquid_units
    assert map_size(res_dense.liquid_units) == 4
    assert res_dense.attachments == res_sparse.attachments
    assert map_size(res_dense.attachments) == 2
    assert res_dense.refined_encoding == res_sparse.refined_encoding
    assert MmoContracts.Voxel.Refined.Encoding.size(res_dense.refined_encoding) == 2
    assert Map.keys(res_dense.instances) |> Enum.sort() == [ring_macro, ring_ref]
    assert res_dense.instances == res_sparse.instances

    # 超过 1 格边界阈值（面 4096 / 棱 64 / 角 1）后，邻区内部格数扩大 3 倍时归约步数保持 O(border) 常数上界
    med_reds = reductions(fn -> Payloads.with_refined(medium, base_payload) end)
    large_reds = reductions(fn -> Payloads.with_refined(dense, base_payload) end)
    assert large_reds < div(med_reds * 3, 2) + 5_000, "with_refined 随邻区内部格数线性暴涨: medium=#{med_reds} dense=#{large_reds}"
  end

  test "R5: freeze_properties_view 不在 World 回合合并宏格或因无关 overlay 扫全窗宏格，且 compact 属性批逐字节等价" do
    alias MmoContracts.Voxel.{Codec, Payload, Skins}
    alias VoxelRegion.World.{Canonical, Edits, Observation}

    owner = {7, 0}
    props = %{
      digest: <<9::256>>,
      materials: %{11 => %{"max_hp_per_macro" => 100.0, "defense" => 2.0, "heat_capacity_per_macro" => 500.0}}
    }
    base_cells = :binary.copy(<<11::16-little>>, 66 * 66 * 66)
    base_r0 = %Payload{level: 0, region: {0, 0, 0}, cells: base_cells, format_version: 4} |> Payload.admit()
    base_r1 = %Payload{level: 0, region: {1, 0, 0}, cells: base_cells, format_version: 4} |> Payload.admit()

    make_world = fn n_per_region ->
      r0_macros = for i <- 0..(n_per_region - 1), into: %{}, do: {{rem(i, 64), div(i, 64), 0}, owner}
      r1_macros = for i <- 0..(n_per_region - 1), into: %{}, do: {{64 + rem(i, 64), div(i, 64), 0}, owner}
      epochs =
        VoxelRegion.EpochChunk.merge(%{}, %{
          {0, 0, 0} => 5,
          {64, 0, 0} => 9
        })

      %{
        empty()
        | seq: 42,
          properties: props,
          thermal: %{config: %{"ambient_kelvin" => 293.15}, structures: %{}},
          instances: %{owner => %{definition_id: <<1::256>>, anchor: {0, 0, 0}, orientation: 0, parent_id: {0, 0}}},
          prefabs: %{<<1::256>> => %{presentation_bindings: []}},
          region_bases: %{{0, {0, 0, 0}} => base_r0, {0, {1, 0, 0}} => base_r1},
          epochs: epochs
      }
      |> Map.merge(%{macro_owners: %{}, macro_region_owners: %{}, macro_owner_cells: %{}, liquid_units: %{}})
      |> Canonical.put_macro_owners_loaded({0, 0, 0}, r0_macros)
      |> Canonical.put_macro_owners_loaded({4, 0, 0}, r1_macros)
      # 远区存在无关 overlay，窗口内 overlay_regions 为空
      |> Edits.put_overlay_loaded(0, %{{9999, 0, 0} => {11, Skins.uniform(11)}})
    end

    box = {{0, 0, 0}, {2, 1, 1}}
    small = make_world.(200)
    large = make_world.(4_000)

    {view_small, _} = WindowSnapshot.freeze_properties_view(small, box)
    assert view_small.macro_owners == %{}
    assert map_size(view_small.macro_owner_regions) == 2
    assert view_small.overlay == %{}

    # 窗口内加 1 格真实 overlay 时仍精确携带并影响属性材质
    with_win_ov = Edits.put_overlay_loaded(small, 0, %{{0, 0, 0} => {11, Skins.uniform(11)}})
    {view_ov, _} = WindowSnapshot.freeze_properties_view(with_win_ov, box)
    assert Map.keys(view_ov.overlay) == [{0, {0, 0, 0}}]

    # 与完整 property_snapshot 编码逐条等价
    {built, _} = WindowSnapshot.build_properties(view_ov, box, compact_property_batch: true)
    assert built.preencoded_property_batch.stats.states == 400
    assert built.preencoded_property_batch.stats.epochs == 2

    {:ok, wire} =
      Codec.encode_m1(%MmoContracts.Voxel.PropertyBatch{
        identity: %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1},
        transaction_seq: 42,
        l0_min: {0, 0, 0},
        l0_max_exclusive: {2, 1, 1},
        complete: 1,
        hp_enabled: 1,
        digest: props.digest,
        thermal_enabled: 1,
        ambient_kelvin: 293.15,
        epochs: <<>>,
        states: [],
        preencoded_payload: built.preencoded_property_batch.payload
      })

    {:ok, decoded} = Codec.decode_m1(wire)
    expected = Observation.property_snapshot(with_win_ov, box)
    expected_states =
      expected.property_states
      |> Enum.map(fn row ->
        {:ok, b} = Codec.encode({:voxel_property_state, row})
        IO.iodata_to_binary(b)
      end)
      |> Enum.sort()

    assert Enum.sort(decoded.states) == expected_states

    # 窗口宏格数扩大 20 倍时，freeze_properties_view 在 World 内的归约步数不随宏格数线性暴涨
    small_reds = reductions(fn -> WindowSnapshot.freeze_properties_view(small, box) end)
    large_reds = reductions(fn -> WindowSnapshot.freeze_properties_view(large, box) end)
    assert large_reds < small_reds * 2 + 2_000,
           "freeze_properties_view 随宏格数线性暴涨: small=#{small_reds} large=#{large_reds}"
  end

  test "R6: freeze_view(include_properties: false) 剥离无关大表且邻区边界微格归属提取不随微格槽数线性扫描" do
    alias MmoContracts.Voxel.Payload
    alias VoxelRegion.RefinedSlots
    alias VoxelRegion.World.Canonical

    owner = {77, 0}
    base_cells = :binary.copy(<<0, 0>>, 66 * 66 * 66)
    base_r0 = %Payload{level: 0, region: {0, 0, 0}, cells: base_cells, format_version: 4} |> Payload.admit()
    base_r1 = %Payload{level: 0, region: {1, 0, 0}, cells: base_cells, format_version: 4} |> Payload.admit()

    make_world = fn slot_count ->
      slots =
        for s <- 0..(slot_count - 1), into: %{}, do: {s, {11, owner}}

      # 放在邻区 {1, 0, 0} 贴近 {0, 0, 0} 的 1 格边界 x = 64（共 40 个边界宏格）
      border_refined =
        for y <- 0..39, into: %{}, do: {{64, y, 0}, RefinedSlots.from_map(slots)}

      %{
        empty()
        | seq: 12,
          properties: %{huge_catalog: :should_not_copy},
          food_receipts: %{999 => :should_not_copy},
          instances: %{owner => %{definition_id: <<1::256>>, anchor: {512, 0, 0}, orientation: 0, parent_id: {0, 0}}},
          prefabs: %{<<1::256>> => %{presentation_bindings: []}},
          region_bases: %{{0, {0, 0, 0}} => base_r0, {0, {1, 0, 0}} => base_r1}
      }
      |> Map.merge(%{component_cache: %{}, snapshots: MapSet.new([{0, {0, 0, 0}}, {0, {1, 0, 0}}])})
      |> Canonical.put_refined_loaded(border_refined)
    end

    box = {{0, 0, 0}, {1, 1, 1}}
    w2 = make_world.(2)
    w512 = make_world.(512)

    view2 = WindowSnapshot.freeze_view(w2, box, include_properties: false)
    assert view2.properties == nil
    assert view2.food_receipts == %{}

    reds_2 = reductions(fn -> WindowSnapshot.freeze_view(w2, box, include_properties: false) end)
    reds_512 = reductions(fn -> WindowSnapshot.freeze_view(w512, box, include_properties: false) end)
    assert reds_512 < reds_2 * 3 + 2_000,
           "freeze_collision_view 邻区微格归属随槽数线性暴涨: slots2=#{reds_2} slots512=#{reds_512}"

    reds_pay_2 = reductions(fn -> Payloads.with_refined(w2, base_r0) end)
    reds_pay_512 = reductions(fn -> Payloads.with_refined(w512, base_r0) end)
    assert reds_pay_512 < reds_pay_2 * 3 + 2_000,
           "Payloads.with_refined 邻区微格归属随槽数线性暴涨: slots2=#{reds_pay_2} slots512=#{reds_pay_512}"
  end

  test "ProjectionNative.zlib_compress_iodata 配合 encode_property_batch_payload/2 无损往返且拦截超限" do
    alias MmoContracts.{Session, Voxel}

    digest = :binary.copy(<<0x5A>>, 32)

    epochs =
      for i <- 0..599, into: <<>> do
        <<60 * 64 + i::signed-32, 3 * 64 + rem(i, 4)::signed-32, div(i, 64)::signed-32, i + 1::64>>
      end

    batch = %Voxel.PropertyBatch{
      identity: %Session.Identity{session_epoch: 11, scene_id: 2, scene_epoch: 5},
      transaction_seq: 200,
      l0_min: {60, 3, 0},
      l0_max_exclusive: {63, 4, 2},
      complete: 1,
      hp_enabled: 1,
      digest: digest,
      thermal_enabled: 1,
      ambient_kelvin: 293.15,
      epochs: epochs,
      states: []
    }

    payload =
      Voxel.Codec.encode_property_batch_payload(
        batch,
        &VoxelRegion.ProjectionNative.zlib_compress_iodata/2
      )

    assert {:zlib, raw_bytes, compressed} = payload
    assert raw_bytes > 4096
    assert byte_size(compressed) + 4 < raw_bytes

    preencoded = %{batch | epochs: <<>>, states: [], preencoded_payload: payload}
    assert {:ok, wire} = Voxel.Codec.encode_m1(preencoded)
    assert {:ok, ^batch} = Voxel.Codec.decode_m1(wire)

    assert_raise ArgumentError, fn ->
      VoxelRegion.ProjectionNative.zlib_compress_iodata(["abcdef", "ghijk"], 10)
    end
  end

  defp transfer(cursor, view \\ %{}, max_words \\ 0) do
    case WindowSnapshot.next(cursor) do
      :done ->
        {view, max_words}

      {items, next} ->
        transfer(
          next,
          WindowSnapshot.accept(view, items),
          max(max_words, :erts_debug.flat_size(items))
        )
    end
  end

  defp empty do
    %{
      cv: 1,
      seq: 0,
      source: nil,
      source_state: %{},
      cache: Cache.new(1_048_576),
      material_units_per_micro: 1,
      properties: nil,
      food_receipts: %{},
      protection: %{regions: %{}},
      refined: %{},
      refined_regions: %{},
      refined_region_owners: %{},
      refined_owners: %{},
      macro_owner_regions: %{},
      instances: %{},
      prefabs: %{},
      attachment_regions: %{},
      attachments: %{},
      aid_regions: %{},
      liquid_regions: %{},
      overlay: %{},
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{},
      snapshots: MapSet.new(),
      damage: %{},
      epochs: %{},
      thermal: nil,
      magic: nil,
      anima: %{},
      pending_casts: %{},
      volleys: %{},
      pages: Pages.new()
    }
  end
end
