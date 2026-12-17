defmodule VoxelRegion.SekaiWorldBundleIntegrationTest do
  use ExUnit.Case, async: false

  alias VoxelRegion.{ParcelCodec, SekaiAtlas, SekaiBridges, SekaiGeography, SekaiProvenance}

  @moduletag :tmp_dir
  @moduletag capture_log: true
  alias VoxelRegion.{World, SekaiStore}
  alias VoxelRegion.AuthorCli.CatalogPaths
  alias VoxelRegion.SekaiGeography.Terrain

  test "SekaiProvenance 校验同源指纹与地理配准，并显式拒绝篡改或错位产物", %{tmp_dir: tmp_dir} do
    atlas_dir = build_demo_atlas(tmp_dir)
    {:ok, atlas} = SekaiAtlas.open(atlas_dir)

    good_weather = %{
      "source" => %{"build_result_hash" => atlas.source_fingerprint_hex},
      "region" => %{
        "anchor_lat_deg" => atlas.anchor_lat_deg,
        "anchor_lon_deg" => atlas.anchor_lon_deg,
        "heading_deg" => atlas.heading_deg,
        "scale" => atlas.horizontal_scale,
        "reference_elevation_m" => 100.0
      }
    }

    good_weather =
      Map.put(good_weather, "spatial", %{
        "vertical_scale" => 1.0 / atlas.vertical_scale,
        "world_reference_y_m" => 129.0
      })

    assert :ok == SekaiProvenance.verify_weather(atlas, good_weather)

    for {key, value} <- [
          {"vertical_scale", 18},
          {"world_reference_y_m", -512},
          {"vertical_scale", nil},
          {"world_reference_y_m", nil}
        ] do
      assert {:error, [%{code: :geo_registration_mismatch}]} =
               SekaiProvenance.verify_weather(
                 atlas,
                 put_in(good_weather, ["spatial", key], value)
               )
    end

    for angle <- [360.0, 359.9999, 720.0] do
      assert :ok =
               SekaiProvenance.verify_weather(
                 %{atlas | heading_deg: 0.0001},
                 put_in(good_weather, ["region", "heading_deg"], angle)
               )
    end

    assert {:error, [_]} =
             SekaiProvenance.verify_weather(
               atlas,
               put_in(good_weather, ["source", "build_result_hash"], "")
             )

    assert {:error, [_]} =
             SekaiProvenance.verify_weather(
               atlas,
               put_in(good_weather, ["region", "heading_deg"], nil)
             )

    assert {:error, [_]} =
             SekaiProvenance.verify_weather(
               %{atlas | heading_deg: 0},
               put_in(good_weather, ["region", "heading_deg"], 180)
             )

    assert {:error, [_]} =
             SekaiProvenance.verify_sovereignty(atlas, %{"atlas_id" => atlas.atlas_id})

    for key <- [
          :vertical_scale,
          :horizontal_scale,
          :sea_level_m,
          :anchor_lat_deg,
          :atlas_id,
          :source_fingerprint_hex
        ] do
      assert {:error, [_]} =
               SekaiProvenance.verify_genesis_source(atlas, Map.put(atlas, key, nil))
    end

    assert {:error, [_, _]} =
             SekaiProvenance.verify_genesis_source(atlas, %{
               atlas
               | vertical_scale: 0.9,
                 sea_level_m: 65
             })

    bad_fp_weather =
      put_in(good_weather, ["source", "build_result_hash"], String.duplicate("00", 32))

    assert {:error, [%{code: :source_fingerprint_mismatch, artifact: :weather}]} =
             SekaiProvenance.verify_weather(atlas, bad_fp_weather)

    bad_heading_weather = put_in(good_weather, ["region", "heading_deg"], 45.0)

    assert {:error, [%{code: :geo_registration_mismatch, artifact: :weather}]} =
             SekaiProvenance.verify_weather(atlas, bad_heading_weather)

    good_sov = %{"atlas_id" => atlas.atlas_id, "coordinate_frame" => "+x_east_+z_south"}
    assert :ok == SekaiProvenance.verify_sovereignty(atlas, good_sov)

    bad_sov = %{"atlas_id" => "other-world", "coordinate_frame" => "+x_east_+z_south"}

    assert {:error, [%{code: :atlas_id_mismatch, artifact: :sovereignty}]} =
             SekaiProvenance.verify_sovereignty(atlas, bad_sov)

    good_plan = %{
      "geo_anchor" => %{"sekai_world_fingerprint_hex" => atlas.source_fingerprint_hex}
    }

    assert :ok == SekaiProvenance.verify_city_plan(atlas, good_plan)

    bad_plan = %{"geo_anchor" => %{"sekai_world_fingerprint_hex" => String.duplicate("ff", 32)}}

    assert {:error, [%{code: :source_fingerprint_mismatch, artifact: :city_plan}]} =
             SekaiProvenance.verify_city_plan(atlas, bad_plan)
  end

  test "SekaiBridges 消费 .vxv 检测官道跨河点并生成可解码石拱桥 .vxparcel（拱下水体连续）", %{tmp_dir: tmp_dir} do
    atlas_dir = build_demo_atlas(tmp_dir)
    bridges_dir = Path.join(tmp_dir, "bridges")

    assert {:ok, %{crossings: [crossing], parcels: [parcel_entry]}} =
             SekaiBridges.generate_bridge_parcels(atlas_dir, bridges_dir,
               relative_prefix: "bridges"
             )

    assert crossing.road_id == 77
    assert crossing.road_tier == "trunk"
    assert_in_delta crossing.x, 32.0, 0.1
    assert_in_delta crossing.z, 32.0, 0.1
    assert_in_delta crossing.water_y, 70.0, 0.1
    assert parcel_entry["path"] == "bridges/#{crossing.id}.vxparcel"

    {:ok, decoded} = ParcelCodec.read_file(Path.join(bridges_dir, "#{crossing.id}.vxparcel"))
    assert decoded.format == 1
    {{x0, y0, z0}, {x1, y1, z1}} = decoded.box
    assert x0 < 32 and x1 > 32 and z0 < 32 and z1 > 32 and y0 < 70 and y1 > 74

    for {_, {m, skins}} <- decoded.cells, do: assert(skins == MmoContracts.Voxel.Skins.uniform(m))
    assert {21, _} = decoded.cells[{32, 69, 32}]
    assert {0, _} = decoded.cells[{32, 70, 32}]
    assert {79, _} = decoded.cells[{32, crossing.deck_y, 32}]
    assert Enum.any?(decoded.cells, fn {_, {m, _}} -> m == 12 end)

    # 断面端点必须贴合两岸，中心线相邻格的高差至多为一格。
    profile =
      for x <- x0..(x1 - 1) do
        y = Enum.find((y1 - 1)..y0//-1, fn y -> elem(decoded.cells[{x, y, 32}], 0) == 79 end)
        for dy <- 1..4, do: assert(elem(decoded.cells[{x, y + dy, 32}], 0) == 0)
        y
      end

    assert hd(profile) == crossing.left_bank_y
    assert List.last(profile) == crossing.right_bank_y
    assert Enum.all?(Enum.chunk_every(profile, 2, 1, :discard), fn [a, b] -> abs(a - b) <= 1 end)

    opts = [
      source: SekaiStore,
      root: Path.join(tmp_dir, "world"),
      atlas_dir: atlas_dir,
      bake_min_level: 5,
      log: VoxelRegion.OverlayLog.Ephemeral,
      name: nil,
      property_catalog_path: CatalogPaths.properties(),
      thermal_environment_path: CatalogPaths.thermal()
    ]

    {:ok, store} = SekaiStore.open(opts)
    {:ok, _, _} = SekaiStore.bake(store)
    world = start_supervised!({World, opts})
    bank = {x0 - 4, 71, z0}

    probe = fn coords ->
      World.material_snapshot(world, [], coords).probe_occupancy |> Enum.map(& &1.material)
    end

    [before] = probe.([bank])
    assert before != 0
    assert {:ok, _} = World.parcel_install(world, parcel_entry["key"], decoded, {0, 0, 0})
    assert [79, 21, ^before] = probe.([{32, crossing.deck_y, 32}, {32, 69, 32}, bank])
  end

  # 用同一条官道横跨高差为三分之一跨长的深谷，检查真实 L0 上的桥体，不依赖外部世界。
  test "深谷两岸平顺接坡，三格墩之间有双层石券、实心拱腋与两道下层连拱", %{tmp_dir: tmp} do
    dir = build_demo_atlas(tmp, grid: 1, river: 6..58, banks: {160, 178})
    {:ok, atlas} = SekaiAtlas.open(dir)
    assert {:ok, [c]} = SekaiBridges.planned_crossings(atlas)
    assert {c.left_bank_y, c.right_bank_y, c.deck_y} == {159, 177, 168}

    assert Enum.all?(Enum.chunk_every(c.profile, 3, 1, :discard), fn [a, b, d] ->
             a <= b and b <= d and d - a <= 1
           end)

    p = SekaiBridges.build_bridge_parcel(c)
    column = fn x, range -> for y <- range, do: elem(p.cells[{x, y, 32}], 0) end

    # 54 格均分三跨，中心跨净空 x=25..39，拱脚相对桥面比拱顶多下沉 5 格。
    assert column.(32, 165..168) == [0, 11, 11, 79]
    assert column.(25, 158..166) == [0, 11, 11, 12, 12, 12, 12, 11, 79]
    assert column.(26, 161..164) == [0, 11, 11, 12]
    for x <- 22..24, do: assert(column.(x, 80..80) == [12])
    assert column.(23, 157..159) == [12, 11, 12]

    for z <- [26, 38] do
      assert {11, _} = p.cells[{23, 167, z}]
      assert {0, _} = p.cells[{24, 167, z}]
    end

    for top <- [137, 111] do
      assert column.(32, (top - 5)..(top + 1)) == [0, 11, 11, 12, 12, 11, 0]
      assert column.(25, (top - 10)..(top - 7)) == [0, 11, 11, 12]
    end

    assert column.(32, 69..70) == [21, 0]
  end

  test "挖开高地洞顶后，桥墩连续落到桥面以下的首个实心支点", %{tmp_dir: tmp} do
    dir =
      build_demo_atlas(tmp,
        grid: 1,
        river: 6..58,
        banks: {150, 168},
        patch: fn
          x, z when x in 40..42 and z in 34..36 -> {210, -32768, 7, 0, 16, 15}
          _, _ -> nil
        end
      )

    Terrain.with_store(dir, fn t ->
      assert {209, nil, _} = Terrain.surface(t, 40, 35)
      assert Enum.all?(114..159, &(Terrain.material(t, {40, &1, 35}) == 0))

      assert MmoContracts.VoxelMaterialCatalog.blocks_movement?(
               Terrain.material(t, {40, 113, 35})
             )
    end)

    {:ok, atlas} = SekaiAtlas.open(dir)
    {:ok, [c]} = SekaiBridges.planned_crossings(atlas)
    p = SekaiBridges.build_bridge_parcel(c)
    assert {79, _} = p.cells[{40, 161, 35}]
    assert {12, _} = p.cells[{40, 113, 35}]
    for y <- 113..159, do: assert(elem(p.cells[{40, y, 35}], 0) in [11, 12])
  end

  test "冻结河面不能充当干岸，桥底保留冰盖和冰下水体", %{tmp_dir: tmp} do
    dir = build_demo_atlas(tmp, grid: 1, river: 6..58, banks: {160, 178}, temperature: -5)
    {:ok, atlas} = SekaiAtlas.open(dir)
    {:ok, [c]} = SekaiBridges.planned_crossings(atlas)
    p = SekaiBridges.build_bridge_parcel(c)
    assert {21, _} = p.cells[{28, 68, 32}]
    assert {20, _} = p.cells[{28, 69, 32}]
    assert {c.left_bank, c.right_bank} == {{5, 32}, {59, 32}}
  end

  test "林地斜跨整层舍弃受树冠阻挡的下拱，保留叶片与原有空气", %{tmp_dir: tmp} do
    dir =
      build_demo_atlas(tmp,
        grid: 1,
        river: 6..58,
        banks: {160, 178},
        patch: fn
          x, z when x in 38..58 and z >= 91 -> {106, -32768, 4, 255, 0, 0}
          _, _ -> nil
        end
      )

    len = :math.sqrt(29)

    p =
      SekaiBridges.build_bridge_parcel(%{
        atlas_dir: dir,
        x: 32.0,
        z: 86.0,
        dir_x: 5 / len,
        dir_z: 2 / len,
        road_width_m: 10.0
      })

    assert {0, _} = p.cells[{46, 112, 97}]
    assert {31, _} = p.cells[{45, 112, 97}]

    # 同跨无遮挡的中心列也不能残留半截下拱，上一层横撑仍须完整保留。
    for y <- 108..117, do: assert(elem(p.cells[{46, y, 92}], 0) == 0)
    assert {11, _} = p.cells[{46, 143, 92}]
  end

  test "SekaiGeography 联合查询 .vxv/.vxp 并导出对齐 FVoximMapLandmark 的大地图叠加层", %{tmp_dir: tmp_dir} do
    atlas_dir = build_demo_atlas(tmp_dir)
    {:ok, atlas} = SekaiAtlas.open(atlas_dir)

    assert {:ok, nearest} = SekaiGeography.nearest_place(atlas, 15.0, 15.0)
    assert nearest.kind == :settlement
    assert nearest.name_zh == "青澜城"

    assert {:ok, %{kind: :river, distance_m: +0.0, x: 32.0, y: 70.0, z: 32.0}} =
             SekaiGeography.nearest_place(atlas, 32, 32, radius_m: 1)

    assert {:ok, %{settlements: [], roads: [], rivers: []}} =
             SekaiGeography.query_region(atlas, {48, 51}, {50, 55})

    assert {:ok, %{roads: [_], rivers: [_]}} =
             SekaiGeography.query_region(atlas, {31, 33}, {31, 33})

    assert {:error, :missing_source_fingerprint} =
             SekaiGeography.export_voxim_map_overlay(%{atlas | source_fingerprint_hex: nil})

    overlay_path = Path.join(tmp_dir, "map_overlay.json")
    assert {:ok, overlay} = SekaiGeography.export_voxim_map_overlay_file(atlas_dir, overlay_path)
    assert overlay["schema"] == "voxim-map-overlay-v1"
    assert File.exists?(overlay_path)

    ids = Enum.map(overlay["landmarks"], & &1["id"])
    assert "sekai_settlement_1" in ids
    assert "sekai_river_10_11" in ids
    assert Enum.any?(overlay["bridges"], &(&1["road_id"] == 77))
  end

  test "地图导出拒绝缺少河流阶数或无效道路等级", %{tmp_dir: tmp} do
    dir = build_demo_atlas(tmp)
    raw = Path.join(tmp, "raw")
    file = Path.join(raw, "vectors/v_0_0.json")
    data = File.read!(file) |> Jason.decode!()

    for {key, field, bad} <- [
          {"rivers", "strahler_order", nil},
          {"roads", "tier", "invalid"},
          {"roads", "width_m", 0.0}
        ] do
      invalid = update_in(data, [key], fn [item] -> [Map.put(item, field, bad)] end)
      File.write!(file, Jason.encode!(invalid))
      {:ok, a} = SekaiAtlas.pack_raw_export(raw, dir)
      assert {:error, _} = SekaiGeography.export_voxim_map_overlay(a)
    end
  end

  test "跨桶溪涧去重，湖泊按导出采样点滤盒", %{tmp_dir: tmp} do
    dir = build_demo_atlas(tmp)
    raw = Path.join(tmp, "raw")
    creek = %{points: [[4090, 70, 12], [4100, 70, 12]], peak_accum: 8}

    for i <- 0..1 do
      lake = %{lake_id: i, sample_x: 4093 + i * 7, sample_z: 12}

      File.write!(
        Path.join([raw, "vectors", "v_#{i}_0.json"]),
        Jason.encode!(%{creeks: [creek], lakes: [lake]})
      )
    end

    {:ok, a} = SekaiAtlas.pack_raw_export(raw, dir)

    assert {:ok, %{lakes: [%{"lake_id" => 0}], creeks: [_]}} =
             SekaiGeography.query_region(a, {4092, 4098}, {11, 13})
  end

  test "中心线干岸旁仍有满水侧列时拒建，地图不留桥", %{tmp_dir: tmp} do
    dir = build_demo_atlas(tmp)
    raw = Path.join(tmp, "raw")
    path = Path.join([raw, "tiles", "t_0_0.vxatraw"])
    <<bed::binary-size(578), _::binary-size(578), suffix::binary>> = File.read!(path)

    water =
      for j <- 0..16,
          i <- 0..16,
          into: <<>>,
          do: <<if(j == 3 or i == 4, do: 95 * 16, else: -32768)::16-little-signed>>

    File.write!(path, [bed, water, suffix])
    {:ok, a} = SekaiAtlas.pack_raw_export(raw, dir)

    assert {:ok, %{skipped: [%{id: "sekai_bridge_77_1", reason: _}], crossings: [], parcels: []}} =
             SekaiBridges.generate_bridge_parcels(dir, Path.join(tmp, "rejected"))

    assert {:ok, %{"bridges" => [], "landmarks" => marks}} =
             SekaiGeography.export_voxim_map_overlay(a)

    refute Enum.any?(marks, &(&1["id"] == "sekai_bridge_77_1"))
  end

  defp build_demo_atlas(tmp_dir, opts \\ []) do
    raw_dir = Path.join(tmp_dir, "raw")
    atlas_dir = Path.join(tmp_dir, "atlas")
    File.mkdir_p!(Path.join(raw_dir, "tiles"))
    File.mkdir_p!(Path.join(raw_dir, "vectors"))
    File.mkdir_p!(Path.join(raw_dir, "placements"))

    grid = Keyword.get(opts, :grid, 8)
    river = Keyword.get(opts, :river, 4..4)
    {left, right} = Keyword.get(opts, :banks, {72, 72})
    side = div(128, grid) + 1
    n = side * side

    # 局部样本依次为地表米数、水面 Q4、群落、林密度、标志和地下属性。
    patch = Keyword.get(opts, :patch, fn _, _ -> nil end)
    temp = Keyword.get(opts, :temperature, 0)

    samples =
      for z <- 0..(side - 1), x <- 0..(side - 1) do
        bank = if x < river.first, do: left, else: right

        patch.(x, z) ||
          if x in river, do: {66, 70 * 16, 7, 0, 16, 0}, else: {bank, -32768, 7, 0, 16, 0}
      end

    h = for {y, _, _, _, _, _} <- samples, into: <<>>, do: <<y * 16::16-little-signed>>
    w = for {_, v, _, _, _, _} <- samples, into: <<>>, do: <<v::16-little-signed>>
    band = fn i -> for s <- samples, into: <<>>, do: <<elem(s, i)>> end

    z1 = :binary.copy(<<0>>, n)
    r = :binary.copy(<<11>>, n)

    raw_tile =
      IO.iodata_to_binary([
        h,
        w,
        band.(2),
        r,
        band.(3),
        z1,
        :binary.copy(<<temp>>, n),
        band.(4),
        z1,
        band.(5)
      ])

    File.write!(Path.join([raw_dir, "tiles", "t_0_0.vxatraw"]), raw_tile)

    meta = %{
      "schema" => "voxim-sekai-raw-export-v2",
      "tile_version" => 2,
      "bytes_per_sample" => 12,
      "coordinate_frame" => "+x_east_+z_south",
      "atlas_id" => "sekai-bundle-test",
      "source_fingerprint_hex" => String.duplicate("ab", 32),
      "anchor_lat_deg" => -36.5,
      "anchor_lon_deg" => -176.25,
      "heading_deg" => 15.0,
      "horizontal_scale" => 16.0,
      "vertical_scale" => 0.65,
      "sea_level_m" => 64,
      "tile_size_m" => 128,
      "grid_step_m" => grid,
      "samples_per_side" => side,
      "tile_grid" => [0, 0, 0, 0],
      "vector_bucket_m" => 4096
    }

    File.write!(Path.join(raw_dir, "export_meta.json"), Jason.encode!(meta))

    vec = %{
      "bucket" => [0, 0],
      "bucket_size_m" => 4096,
      "rivers" => [
        %{
          "from_cell" => 10,
          "to_cell" => 11,
          "name_zh" => "清江",
          "name_latin" => "Qing River",
          "strahler_order" => 3,
          "width_m" => 12.0,
          "points" => [[32.0, 70.0, 0.0], [32.0, 70.0, 64.0]]
        }
      ],
      "roads" => [
        %{
          "id" => 77,
          "tier" => "trunk",
          "width_m" => 12.0,
          "crosses_border" => false,
          "points" => [[0.0, 32.0], [64.0, 32.0]]
        }
      ],
      "creeks" => [],
      "lakes" => []
    }

    File.write!(Path.join([raw_dir, "vectors", "v_0_0.json"]), Jason.encode!(vec))

    place = %{
      "bucket" => [0, 0],
      "bucket_size_m" => 4096,
      "settlements" => [
        %{
          "id" => 1,
          "cell" => 100,
          "tier" => "metropolis",
          "port_kind" => "river",
          "is_capital" => true,
          "name_zh" => "青澜城",
          "name_latin" => "Qinglan",
          "polity_zh" => "青澜国",
          "culture_zh" => "青澜",
          "x" => 12.0,
          "z" => 12.0,
          "surface_y_m" => 72.0,
          "plateau_radius_m" => 48.0
        }
      ],
      "passes" => [],
      "mineral_deposits" => []
    }

    File.write!(Path.join([raw_dir, "placements", "p_0_0.json"]), Jason.encode!(place))
    {:ok, _atlas} = SekaiAtlas.pack_raw_export(raw_dir, atlas_dir)
    atlas_dir
  end
end
