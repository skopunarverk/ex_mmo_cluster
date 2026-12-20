defmodule VoxelRegion.PrepareLiquidPagingTest do
  @moduledoc """
  只测试（Test-only）：验证按需分页下 `prepare` / `canonical_snapshot_and_subscribe` 的液体粗层祖页加载边界：
  - 干 L0 区域（即使落入 `liquid_bounds`）只装 L0 区域页，不得无故加载上百个 L1–L5 粗层页；
  - 含未接纳地形水源（材料 21）的湿 L0 区域在 `adopt_liquid_regions` 阶段经既有 P4 动态缺页挂闸补齐 L1–L5 祖页并正常提交液体。
  """
  use ExUnit.Case, async: false
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.TestSupport.Source

  defmodule WetSource do
    @moduledoc "只测试：在 L0 {0,0,0} 宏格 {63,1,2} 放一格未接纳地形水，其余区域与干源相同。"
    defdelegate open(opts), to: Source
    defdelegate content_version(s), to: Source
    defdelegate world_dir(s), to: Source
    defdelegate generated(s), to: Source
    defdelegate ensure(s, level, region), to: Source

    def read(s, level, region) do
      {:ok, bytes, _} = Source.read(s, level, region)
      {:ok, p} = Payload.decode(bytes)
      local = Payload.local(region, {63, 1, 2})

      overrides =
        if level == 0 and Payload.in_span?(local),
          do: %{local => {21, MmoContracts.Voxel.Skins.uniform(21)}},
          else: %{}

      bytes = Payload.encode(p, overrides, 0, 123)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  defp start_paged_world(source_mod, bounds) do
    root =
      Path.join(
        System.tmp_dir!(),
        "prepare_liquid_paging_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    catalog = Path.join(root, "catalog.json")

    data =
      Jason.decode!(File.read!(VoxelRegion.TestSupport.catalog()))
      |> Map.put("liquid", %{
        "step_seconds" => 3600,
        "gravity_units_per_step" => 524_288,
        "side_units_per_step" => 131_072,
        "side_threshold_units" => 0
      })

    File.write!(catalog, Jason.encode!(data))

    opts = [
      source: source_mod,
      root: root,
      observer: self(),
      name: nil,
      log: OverlayLog.File,
      property_catalog_path: catalog,
      prefab_catalog_path: Path.join(root, "prefabs"),
      production_materials: [19, 21],
      liquid_bounds: bounds,
      residency_idle_s: 60
    ]

    # 先按文件日志写一笔远处编辑并 compact 发布分页，再重启进入真实按需分页（resident != :all）。
    w1 = start_supervised!({World, opts}, id: :seed_world)
    assert {:ok, _} = World.apply_edit(w1, {1024, 1, 1}, 19)
    assert :ok = World.compact(w1)
    :ok = stop_supervised!(:seed_world)

    w2 = start_supervised!({World, opts}, id: :paged_world)
    assert :sys.get_state(w2).resident != :all
    w2
  end

  test "干 L0 区域即使位于 liquid_bounds 内，开窗准备也不加载 L1–L5 粗层页" do
    w = start_paged_world(Source, {{-64, -64, -64}, {128, 128, 128}})
    ref = make_ref()

    assert :ok =
             World.canonical_snapshot_and_subscribe(
               w,
               {{0, 0, 0}, {1, 1, 1}},
               self(),
               ref,
               false,
               include_properties: false
             )

    assert_receive {:canonical_snapshot, ^ref, snap}, 10_000
    assert length(snap.regions) == 1

    resident = :sys.get_state(w).resident
    coarse_loaded = Enum.filter(resident, fn {level, _} -> level > 0 end)
    assert coarse_loaded == [], "干区不应加载 L1-L5 粗层页，实际加载了 #{length(coarse_loaded)} 个粗层页"

    # 干区开窗完成后回填的载荷缓存应携带 liquid_checked=true，避免相邻滑窗重算干地形指纹；编辑后缓存失效自动复位。
    assert {:checked, _} = VoxelRegion.World.Payloads.checked_liquid(:sys.get_state(w), {0, 0, 0})
    assert {:ok, _} = World.apply_edit(w, {1, 1, 1}, 19)
    assert :unchecked = VoxelRegion.World.Payloads.checked_liquid(:sys.get_state(w), {0, 0, 0})
  end

  test "带持久化干区 overlay 编辑的 L0 区域开窗回填缓存后自动标记 liquid_checked=true" do
    w = start_paged_world(Source, {{-64, -64, -64}, {128, 128, 128}})
    # 在 {0,0,0} 写入一格非液体 overlay 编辑（使 terrain_input 走 {:terrain, cells, bases}，与奥图托尔城建区同路径）。
    assert {:ok, _} = World.apply_edit(w, {2, 2, 2}, 19)
    ref = make_ref()

    assert :ok =
             World.canonical_snapshot_and_subscribe(
               w,
               {{0, 0, 0}, {1, 1, 1}},
               self(),
               ref,
               false,
               include_properties: false
             )

    assert_receive {:canonical_snapshot, ^ref, _snap}, 10_000
    assert {:checked, _} = VoxelRegion.World.Payloads.checked_liquid(:sys.get_state(w), {0, 0, 0})
  end

  test "prepare 后到 serve_result 期间区域发生编辑失效，不得将旧干区检查误标为 liquid_checked=true" do
    w = start_paged_world(Source, {{-64, -64, -64}, {128, 128, 128}})
    assert {:ok, _} = World.apply_edit(w, {2, 2, 2}, 19)

    # 模拟 prepare 完成干区检查后、在 canonical_snapshot 消费 token 之前另一笔编辑改写该区（invalidate_payload）：
    {token, _source, _view, _missing} = VoxelRegion.World.PageLoad.call(w, {:prepare, [{0, {0, 0, 0}}]}, 30_000)

    try do
      assert MapSet.member?(VoxelRegion.World.PageLoad.prepared_liquid_checked(:sys.get_state(w), token), {0, 0, 0})
      assert {:ok, _} = World.apply_edit(w, {3, 3, 3}, 19)
      refute MapSet.member?(VoxelRegion.World.PageLoad.prepared_liquid_checked(:sys.get_state(w), token), {0, 0, 0})
    after
      GenServer.cast(w, {:release_preparation, token, self()})
    end
  end

  test "含未接纳地形水的 L0 区域动态补齐 L1–L5 粗层祖页并正确提交有限液体" do
    w = start_paged_world(WetSource, {{62, 0, 1}, {66, 4, 4}})
    ref = make_ref()

    assert :ok =
             World.canonical_snapshot_and_subscribe(
               w,
               {{0, 0, 0}, {1, 1, 1}},
               self(),
               ref,
               false,
               include_properties: false
             )

    assert_receive {:canonical_snapshot, ^ref, snap}, 10_000
    assert length(snap.regions) == 1

    # 确认 {63,1,2} 的有限水源已被接纳并写入权威状态与粗层归约，且仅在此时动态补齐了 L1–L5 粗层祖页。
    state = :sys.get_state(w)
    assert Map.get(state.liquid_units, {63, 1, 2}, 0) > 0
    assert Enum.any?(state.resident, fn {level, _} -> level > 0 end)
  end
end
