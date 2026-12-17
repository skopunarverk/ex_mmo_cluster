defmodule WorldGenesis.SekaiWorldBuilderTest do
  @moduledoc """
  离线真实模块集成。每例独占临时目录，通过 v2 单瓦片、v4 气候和非零世界锚点验证
  部署包、重复装配及同源拒绝。运行 mix test --no-start test/sekai_world_builder_test.exs，
  不启动数据库、联网服务或开服安装。
  """
  use ExUnit.Case, async: false
  @moduletag capture_log: true

  alias WorldGenesis.SekaiWorldBuilder
  alias VoxelRegion.{World, SekaiStore}
  alias VoxelRegion.AuthorCli.CatalogPaths

  @fp String.duplicate("ab", 32)
  @schema "voxim-sekai-world-bundle-v1"
  @origin [12, 72, 16]

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "sekai-builder-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    raw = Path.join(root, "raw")
    File.mkdir!(raw)
    %{raw: raw, out: Path.join(root, "deploy")}
  end

  test "输出与输入重叠时拒绝清理，含递归符号链接和未创建子目录", %{raw: raw, out: out} do
    bundle(raw)
    File.write!(Path.join(raw, "sovereignty_hierarchy.json"), "保留输入")
    File.ln_s!(raw, out <> ".alias")
    File.ln_s!(out <> ".alias", out)

    for dest <- [raw, out, Path.dirname(raw), Path.join(raw, "inside"), Path.join(out, "missing")] do
      assert {:error, :output_overlaps_input} = SekaiWorldBuilder.build(raw, dest)
      assert File.read!(Path.join(raw, "sovereignty_hierarchy.json")) == "保留输入"
    end

    refute File.exists?(Path.join(raw, "inside"))
  end

  test "城内桥深于原始表土时仍完整挖出净空", %{raw: raw, out: out} do
    bundle(raw)

    nodes =
      for {id, x} <- [{"a", 11}, {"b", 14}],
          do: %{id: id, kind: "bridgehead", pos_xz: [x, 16], y_override: 67}

    edge = %{
      id: "bridge",
      kind: "bridge",
      from_node_id: "a",
      to_node_id: "b",
      control_points: [[11, 16], [14, 16]],
      width_m: 2,
      paving_material: 79,
      stair_slope_deg: 12,
      phase_id: "p"
    }

    # 真实导出先列城内桥，再列经过桥头上方原始坡面的主干路。
    road = %{edge | id: "road", kind: "major_arterial", paving_material: 14}

    plan =
      read(raw, "city.json")
      |> Map.put("networks", %{nodes: nodes, road_edges: [edge, road]})
      |> Map.put("bounds_macro_xyz", [[10, 65, 14], [15, 76, 19]])
      |> put_in(["geo_anchor", "elevation_datum"], "fixed_y")

    write(raw, "city.json", plan)
    assert {:ok, _} = SekaiWorldBuilder.build(raw, out, skip_bridges: true, skip_weather: true)
    {:ok, p} = VoxelRegion.ParcelCodec.read_file(Path.join(out, "parcels/city_7.vxparcel"))
    assert {79, _} = p.cells[{12, 67, 16}]
    for y <- 68..71, do: assert(match?({0, _}, p.cells[{12, y, 16}]))
  end

  test "拒绝缺失、损坏或版本错误的清单", %{raw: raw, out: out} do
    assert {:error, _} = SekaiWorldBuilder.build(raw, out)
    File.write!(Path.join(raw, "world_bundle.json"), "{")
    assert {:error, _} = SekaiWorldBuilder.build(raw, out)
    write(raw, "world_bundle.json", %{schema: "v0", artifacts: %{}})
    assert {:error, {:invalid_bundle_schema, "v0"}} = SekaiWorldBuilder.build(raw, out)
    refute File.exists?(out)
  end

  test "打包任务缺失瓦片时向调用方返回失败", %{raw: raw, out: out} do
    bundle(raw)
    File.rm!(Path.join(raw, "tiles/t_0_0.vxatraw"))
    assert {:error, {:atlas_pack, _}} = SekaiWorldBuilder.build(raw, out)
    refute File.exists?(Path.join(out, "build_report.json"))
  end

  test "装配城市、桥梁、空间气候、主权和地图，重复执行保持同一清单", %{raw: raw, out: out} do
    bundle(raw)
    opts = [weather_years: 1, world_pack: "test_pack"]
    assert {:ok, report} = SekaiWorldBuilder.build(raw, out, opts)
    assert report == read(out, "build_report.json")

    assert %{
             "city_count" => 1,
             "bridge_count" => 1,
             "sovereignty_zones" => 1,
             "source_fingerprint_hex" => @fp
           } = report

    assert report["landmark_count"] == length(read(out, "map_overlay.json")["landmarks"])

    assert %{"spatial" => %{"enabled" => true, "grid" => %{"nx" => 2}}} =
             read(out, "weather-climate.json")

    {:ok, cfg} = MmoContracts.Weather.load_file(Path.join(out, "weather-climate.json"))
    assert cfg.spatial.world_reference_y_m == 100.0
    assert cfg.spatial.vertical_scale == 2.0
    {_, a, _} = MmoContracts.Weather.evaluate_at(cfg, [], cfg.clock.epoch_us, {12, 100, 16})
    {_, b, _} = MmoContracts.Weather.evaluate_at(cfg, [], cfg.clock.epoch_us, {12, 150, 16})

    assert_in_delta a.air_temperature_c - b.air_temperature_c,
                    100 * cfg.spatial.lapse_rate_c_per_m,
                    0.001

    genesis = read(out, "genesis.json")

    assert [%{"key" => "sekai_city_7", "delta_m" => [0, 0, 0], "path" => path}, bridge] =
             genesis["world_features"]["parcels"]

    assert {:ok, parcel} = VoxelRegion.ParcelCodec.read_file(Path.join(out, path))
    assert parcel.box == {{10, 72, 15}, {15, 73, 17}}
    assert {19, _} = parcel.cells[{12, 72, 16}]
    assert {:ok, _} = VoxelRegion.ParcelCodec.read_file(Path.join(out, bridge["path"]))

    assert {:ok, %{world_pack: "test_pack", sovereignty_zones: 1}} =
             WorldGenesis.preflight(Path.join(out, "genesis.json"),
               sekai_atlas_dir: Path.join(out, "atlas")
             )

    assert {:ok, _} = SekaiWorldBuilder.build(raw, out, opts)
    assert read(out, "genesis.json") == genesis
    File.write!(Path.join(out, "atlas/placements/p_99_99.vxp"), "stale")

    assert {:ok, _} =
             SekaiWorldBuilder.build(raw, out,
               skip_bridges: true,
               skip_cities: true,
               skip_weather: true
             )

    refute File.exists?(Path.join(out, "atlas/placements/p_99_99.vxp"))
    refute File.exists?(Path.join(out, "weather-climate.json"))
    assert Path.wildcard(Path.join(out, "parcels/*")) == []
    assert read(out, "map_overlay.json")["bridges"] == []

    refute Enum.any?(
             read(out, "map_overlay.json")["landmarks"],
             &String.starts_with?(&1["id"], "sekai_bridge")
           )
  end

  test "导出器叠加源海拔时仅平移 Y，码头落在台地上方第一格", %{raw: raw, out: out} do
    bundle(raw)
    plan = Map.put(read(raw, "city.json"), "bounds_macro_xyz", [[10, 2020, 14], [15, 2115, 19]])
    write(raw, "city.json", plan)

    assert {:ok, %{"weather_k" => nil, "bridge_count" => 0}} =
             SekaiWorldBuilder.build(raw, out, skip_weather: true, skip_bridges: true)

    assert [%{"delta_m" => [0, dy, 0], "path" => path}] =
             read(out, "genesis.json")["world_features"]["parcels"]

    assert {:ok, parcel} = VoxelRegion.ParcelCodec.read_file(Path.join(out, path))
    assert {19, _} = parcel.cells[{12, 72 - dy, 16}]
    refute File.exists?(Path.join(out, "weather-climate.json"))
  end

  test "拒绝不同世界的 v4 站点气候，不发布成功报告", %{raw: raw, out: out} do
    bundle(raw)

    write(
      raw,
      "climate.json",
      put_in(
        read(raw, "climate.json"),
        ["source", "build_result_hash"],
        String.duplicate("ff", 32)
      )
    )

    assert {:error, [%{artifact: :weather, code: :source_fingerprint_mismatch}]} =
             SekaiWorldBuilder.build(raw, out,
               weather_years: 1,
               skip_cities: true,
               skip_bridges: true
             )

    refute File.exists?(Path.join(out, "build_report.json"))
  end

  test "真实创世物理域安装桥和城市，保留未编辑地形", %{raw: raw, out: out} do
    bundle(raw)
    assert {:ok, _} = SekaiWorldBuilder.build(raw, out, weather_years: 1)
    {:ok, manifest} = WorldGenesis.Manifest.load_file(Path.join(out, "genesis.json"))

    opts = [
      source: SekaiStore,
      root: Path.join(raw, "world"),
      atlas_dir: Path.join(out, "atlas"),
      bake_min_level: 5,
      log: VoxelRegion.OverlayLog.Ephemeral,
      name: nil,
      property_catalog_path: CatalogPaths.properties(),
      thermal_environment_path: CatalogPaths.thermal()
    ]

    {:ok, store} = SekaiStore.open(opts)
    {:ok, _, _} = SekaiStore.bake(store)
    world = start_supervised!({World, opts})
    [_, bridge] = manifest.world_features.parcels
    {:ok, p} = VoxelRegion.ParcelCodec.read_file(Path.join(out, bridge.path))
    {pier, _} = Enum.find(p.cells, fn {_, {m, _}} -> m == 12 end)
    {deck, _} = Enum.find(p.cells, fn {{x, _, z}, {m, _}} -> x == 32 and z == 32 and m == 79 end)

    probe = fn ->
      World.material_snapshot(world, [], [
        deck,
        pier,
        {32, 69, 32},
        {12, 72, 16},
        {12, 71, 16},
        {21, 71, 26}
      ]).probe_occupancy
      |> Enum.map(& &1.material)
    end

    [_, _, 21, 0, 79, bank] = probe.()

    assert %{applied: true, parcels: 2, beacons: 0} =
             WorldGenesis.Domains.WorldFeatures.converge(manifest.world_features, %{}, out,
               world: world
             )

    assert [79, 12, 21, 19, 79, ^bank] = probe.()
  end

  test "拒绝清单与图集不一致", %{raw: raw, out: out} do
    bundle(raw)
    doc = read(raw, "world_bundle.json")

    for invalid <- [
          Map.put(doc, "atlas_id", "other"),
          Map.put(doc, "source_fingerprint_hex", ""),
          put_in(doc, ["geo_registration", "vertical_scale"], 0.7)
        ] do
      write(raw, "world_bundle.json", invalid)

      assert {:error, _} =
               SekaiWorldBuilder.build(raw, out,
                 skip_weather: true,
                 skip_cities: true,
                 skip_bridges: true
               )
    end
  end

  defp bundle(raw) do
    for dir <- ~w(tiles placements vectors), do: File.mkdir!(Path.join(raw, dir))

    write(raw, "world_bundle.json", %{
      schema: @schema,
      atlas_id: "demo",
      source_fingerprint_hex: @fp,
      geo_registration: %{
        anchor_lat_deg: 0.0,
        anchor_lon_deg: 0.0,
        heading_deg: 0.0,
        horizontal_scale: 1.0,
        vertical_scale: 0.5,
        sea_level_m: 64,
        coordinate_frame: "+x_east_+z_south"
      },
      artifacts: %{
        site_climatology: "climate.json",
        sovereignty_hierarchy: "zones.json",
        city_plans: [%{settlement_id: 7, file: "city.json", origin_macro: @origin}]
      }
    })

    write(raw, "export_meta.json", %{
      schema: "voxim-sekai-raw-export-v2",
      atlas_id: "demo",
      source_fingerprint_hex: @fp,
      tile_size_m: 64,
      grid_step_m: 8,
      samples_per_side: 9,
      vertical_scale: 0.5,
      sea_level_m: 64,
      tile_grid: [0, 0, 0, 0],
      anchor_lat_deg: 0.0,
      anchor_lon_deg: 0.0
    })

    File.write!(Path.join(raw, "tiles/t_0_0.vxatraw"), [
      for(_ <- 1..9, i <- 0..8, into: <<>>, do: <<if(i == 4, do: 1056, else: 1152)::little-16>>),
      for(
        _ <- 1..9,
        i <- 0..8,
        into: <<>>,
        do: <<if(i == 4, do: 1120, else: -32768)::little-signed-16>>
      ),
      :binary.copy(<<0>>, 81 * 5),
      # 台地官道路面，地表上界为 72，最后一个实心格为 71。
      :binary.copy(<<0x50>>, 81),
      :binary.copy(<<0>>, 81 * 2)
    ])

    write(raw, "placements/p_0_0.json", %{
      settlements: [%{id: 7, x: 12.0, z: 16.0, surface_y_m: 72.0, name_zh: "星港"}]
    })

    write(raw, "vectors/v_0_0.json", %{
      roads: [%{id: 5, tier: "trunk", width_m: 9.0, points: [[0.0, 32.0], [64.0, 32.0]]}],
      rivers: [
        %{
          name_zh: "清江",
          strahler_order: 2,
          width_m: 12.0,
          points: [[32.0, 70.0, 0.0], [32.0, 70.0, 64.0]]
        }
      ]
    })

    write(raw, "zones.json", %{
      schema_version: 1,
      unit_size_m: 32,
      coordinate_frame: "+x_east_+z_south",
      atlas_id: "demo",
      levels: %{territory: [%{zone_id: 1, name: "星港", units: [[0, 0]]}]}
    })

    write(raw, "city.json", %{
      schema_version: 1,
      plan_id: "city",
      display_name: "星港",
      phases: [%{id: "p", label: "码头", order: 1}],
      networks: %{
        linear_chains: [
          %{
            id: "pier",
            kind: "pier",
            points: [[11, 16], [14, 16]],
            closed: false,
            spacing_m: 8,
            phase_id: "p"
          }
        ]
      },
      bounds_macro_xyz: [[10, 71, 14], [15, 76, 19]],
      geo_anchor: %{
        sekai_settlement_id: 7,
        sekai_world_fingerprint_hex: @fp,
        source_window_m: [5.0, 5.0],
        target_world_key: "main",
        target_frame: "world",
        voxim_content_version_hex: "abababababababab",
        origin_macro: @origin,
        basis_2x2: [[1, 0], [0, 1]],
        elevation_datum: "world_surface",
        elevation_offset_m: 0
      }
    })

    months =
      for i <- 1..12,
          do: %{
            month: i,
            air_temperature_c: 15.0,
            precipitation_mm_day: 2.0,
            near_surface_wind_en_m_s: [2.0, 1.0],
            steering_flow_toward_bearing_deg: 30.0
          }

    write(raw, "climate.json", %{
      schema_version: 4,
      source: %{build_result_hash: @fp},
      capabilities: [],
      months: months,
      region: %{
        anchor_lat_deg: 0.0,
        anchor_lon_deg: 0.0,
        scale: 1.0,
        heading_deg: 0.0,
        elevation_m: %{mean: 72.0}
      },
      spatial_grid: %{
        nx: 2,
        nz: 2,
        min_x_m: 0,
        max_x_m: 64,
        min_z_m: 0,
        max_z_m: 64,
        nodes: List.duplicate(%{elevation_m: 72.0, months: months}, 4)
      }
    })
  end

  defp read(dir, name), do: Path.join(dir, name) |> File.read!() |> Jason.decode!()
  defp write(dir, name, value), do: File.write!(Path.join(dir, name), Jason.encode!(value))
end
