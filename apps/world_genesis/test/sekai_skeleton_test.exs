defmodule WorldGenesis.SekaiSkeletonTest do
  use ExUnit.Case, async: false

  alias VoxelRegion.{SekaiAtlas, SekaiBridges}
  alias WorldGenesis.SekaiSkeleton

  @moduletag :tmp_dir

  test "从 Sekai .vxatlas 自动生成创世骨架并绑定桥梁地块，通过同源 Preflight 且拒绝篡改指纹", %{tmp_dir: tmp_dir} do
    atlas_dir = build_demo_atlas(tmp_dir)
    genesis_dir = Path.join(tmp_dir, "genesis")
    bridges_dir = Path.join(genesis_dir, "bridges")

    {:ok, %{parcels: bridge_parcels}} =
      SekaiBridges.generate_bridge_parcels(atlas_dir, bridges_dir, relative_prefix: "bridges")

    genesis_path = Path.join(genesis_dir, "genesis.json")

    assert {:ok, skeleton} =
             SekaiSkeleton.generate_file(atlas_dir, genesis_path,
               world_pack: "sekai_demo_pack",
               parcels: bridge_parcels
             )

    assert skeleton["world_pack"] == "sekai_demo_pack"
    assert length(skeleton["orgs"]) == 1
    assert skeleton["world_features"]["beacons"] == []

    beacons = [
      %{
        "key" => "installed",
        "id" => "installed",
        "name" => "灯塔",
        "core" => [96, 584, 96],
        "landing" => [14.5, 73.0, 12.5]
      }
    ]

    assert {:ok, %{"world_features" => %{"beacons" => ^beacons}}} =
             SekaiSkeleton.generate(atlas_dir, beacons: beacons)

    assert length(skeleton["world_features"]["protection_regions"]) == 1
    assert length(skeleton["world_features"]["parcels"]) == 1

    # 同源 Preflight 必须通过
    assert {:ok, summary} = WorldGenesis.preflight(genesis_path, sekai_atlas_dir: atlas_dir)
    assert summary.world_pack == "sekai_demo_pack"
    assert summary.orgs == 1

    # 篡改 sekai_source 指纹必须被 Preflight 显式拒绝
    tampered =
      put_in(skeleton, ["sekai_source", "source_fingerprint_hex"], String.duplicate("99", 32))

    tampered_path = Path.join(genesis_dir, "tampered.json")
    File.write!(tampered_path, Jason.encode!(tampered))

    assert {:error, issues} = WorldGenesis.preflight(tampered_path, sekai_atlas_dir: atlas_dir)
    assert Enum.any?(issues, &(&1.code == :source_fingerprint_mismatch))
  end

  test "第二份主权文件也须同源，缺失源指纹禁止生成", %{tmp_dir: tmp_dir} do
    dir = build_demo_atlas(tmp_dir)

    for {file, id} <- [{"a.json", "sekai-skeleton-test"}, {"b.json", "other"}] do
      File.write!(
        Path.join(tmp_dir, file),
        Jason.encode!(%{
          schema_version: 1,
          unit_size_m: 32,
          atlas_id: id,
          coordinate_frame: "+x_east_+z_south",
          levels: %{territory: []}
        })
      )
    end

    {:ok, raw} = SekaiSkeleton.generate(dir)

    assert {:error, [%{code: :missing_sekai_source}]} =
             WorldGenesis.preflight(Map.delete(raw, "sekai_source"), sekai_atlas_dir: dir)

    links =
      for name <- ~w(a b),
          do: %{"world_id" => name, "file" => name <> ".json", "level" => "territory"}

    assert {:error, [%{code: :atlas_id_mismatch}]} =
             WorldGenesis.preflight(Map.put(raw, "sovereignty_hierarchies", links),
               base_dir: tmp_dir,
               sekai_atlas_dir: dir
             )

    path = Path.join(dir, "manifest.json")

    File.write!(
      path,
      File.read!(path)
      |> Jason.decode!()
      |> Map.delete("source_fingerprint_hex")
      |> Jason.encode!()
    )

    assert {:error, :missing_source_fingerprint} = SekaiSkeleton.generate(dir)
  end

  defp build_demo_atlas(tmp_dir) do
    raw_dir = Path.join(tmp_dir, "raw")
    atlas_dir = Path.join(tmp_dir, "atlas")
    File.mkdir_p!(Path.join(raw_dir, "tiles"))
    File.mkdir_p!(Path.join(raw_dir, "vectors"))
    File.mkdir_p!(Path.join(raw_dir, "placements"))

    side = 17
    n = side * side

    h =
      for _ <- 1..side,
          i <- 0..(side - 1),
          into: <<>>,
          do: <<if(i == 4, do: 66 * 16, else: 72 * 16)::16-little-signed>>

    w =
      for _ <- 1..side,
          i <- 0..(side - 1),
          into: <<>>,
          do: <<if(i == 4, do: 70 * 16, else: -32768)::16-little-signed>>

    z1 = :binary.copy(<<0>>, n)
    b = :binary.copy(<<7>>, n)
    r = :binary.copy(<<11>>, n)

    raw_tile = IO.iodata_to_binary([h, w, b, r, z1, z1, z1, :binary.copy(<<16>>, n), z1, z1])
    File.write!(Path.join([raw_dir, "tiles", "t_0_0.vxatraw"]), raw_tile)

    meta = %{
      "schema" => "voxim-sekai-raw-export-v2",
      "tile_version" => 2,
      "bytes_per_sample" => 12,
      "coordinate_frame" => "+x_east_+z_south",
      "atlas_id" => "sekai-skeleton-test",
      "source_fingerprint_hex" => String.duplicate("cd", 32),
      "anchor_lat_deg" => -36.5,
      "anchor_lon_deg" => -176.25,
      "heading_deg" => 15.0,
      "horizontal_scale" => 16.0,
      "vertical_scale" => 0.65,
      "sea_level_m" => 64,
      "tile_size_m" => 128,
      "grid_step_m" => 8,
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
          "width_m" => 10.0,
          "points" => [[32.0, 70.0, 0.0], [32.0, 70.0, 64.0]]
        }
      ],
      "roads" => [
        %{
          "id" => 88,
          "tier" => "trunk",
          "width_m" => 12.0,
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
          "polity_zh" => "青澜国",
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
