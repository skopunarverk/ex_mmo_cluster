defmodule Ortutol.Bake do
  @moduledoc "离线构建完整地形和一次性开服的微格初态。"
  alias MmoContracts.Voxel.{Payload, Skins}
  alias VoxelRegion.{FileStore, Reducer}

  @base ".demo/observe/ortutol-fine32"
  @input @base <> "/bake"
  @output @base <> "/world_data"
  @cells 66 * 66 * 66

  @doc "同值八元组共享一次标准归约，按全局字典还原每格。"
  def run do
    stats = Jason.decode!(File.read!(@input <> "/stats.json"))
    version = String.to_integer(stats["version"], 16)
    dir = Path.join(@output, stats["version"])
    materials = List.to_tuple(for m <- 0..255, do: {m, Skins.uniform(m)})

    {_, counts} =
      Enum.reduce(0..5, {materials, []}, fn level, {previous, counts} ->
        table =
          if level == 0 do
            previous
          else
            for <<octants::binary-size(32) <- File.read!("#{@input}/octants#{level}")>> do
              children = for <<i::32-little <- octants>>, do: elem(previous, i)
              Reducer.reduce_cell(children, level)
            end
            |> List.to_tuple()
          end

        File.mkdir_p!("#{dir}/L#{level}")
        size = @cells * if(level == 0, do: 2, else: 4)

        count =
          File.stream!("#{@input}/L#{level}", size + 12)
          |> Enum.count(fn <<x::signed-little-32, y::signed-little-32, z::signed-little-32,
                             data::binary-size(^size)>> ->
            p = if level == 0, do: %Payload{cells: data}, else: expand(data, table)
            region = {x, y, z}
            bytes = Payload.encode(%{p | region: region, level: level}, %{}, 0, version)
            path = FileStore.path(@output, version, level, region)
            File.write!(path, bytes)

            {:ok, %{level: ^level, region: ^region, content_version: ^version}} =
              Payload.decode(File.read!(path))

            true
          end)

        IO.inspect({level, count})
        {table, counts ++ [count]}
      end)

    seed = details(version)
    File.write!(dir <> "/initial.vxr", seed)
    main = System.fetch_env!("VOXIM_M1_CONFIG") |> File.read!() |> Jason.decode!()

    scene = %{
      "schema" => "voxim-m1-demo-v1",
      "profile" => main["profile"],
      "l0_min" => [-3, -1, -4],
      "l0_max_exclusive" => [13, 1, 12],
      "travel_min_m" => [-190, -12, -254],
      "travel_max_exclusive_m" => [830, 60, 766],
      "collision_window_radius_tiles" => 1,
      "spawn_min_y_m" => 3,
      "spawn_probes_m" => [[364, 11.2, 200], [362, 11.2, 200], [364, 11.2, 202]]
    }

    File.write!(@output <> "/scene-ortutol.json", Jason.encode!(scene, pretty: true))

    manifest =
      Map.merge(stats, %{
        regions: counts,
        initial_sha256: Base.encode16(:crypto.hash(:sha256, seed), case: :lower)
      })

    File.write!(@output <> "/bundle.json", Jason.encode!(manifest, pretty: true))
  end

  defp expand(data, table) do
    cells = for <<i::32-little <- data>>, into: <<>>, do: <<elem(elem(table, i), 0)::16-little>>

    {_, records, extent} =
      for <<i::32-little <- data>>, reduce: {0, %{}, 1} do
        {n, r, e} ->
          {m, {ext, _} = skins} = elem(table, i)

          if Skins.trivial?(skins, m) do
            {n + 1, r, e}
          else
            pos = {rem(n, 66), rem(div(n, 66), 66), div(n, 66 * 66)}
            {n + 1, Map.put(r, pos, skins), max(ext, e)}
          end
      end

    %Payload{cells: cells, records: records, map_extent: extent}
  end

  # 每个 16 m 块的静态装饰分配独立身份，避免一个窗口牵入整座城。
  defp details(version) do
    for <<x::signed-little-32, y::signed-little-32, z::signed-little-32, size::32-little,
          data::binary-size(size) <- File.read!(@input <> "/details")>>,
        into: <<>> do
      region = {x, y, z}
      {:ok, bytes, _} = FileStore.read(@output, version, 0, region)
      {:ok, p} = Payload.decode(bytes)

      {cells, instances} =
        for <<index::32-little, n::16-little, raw::binary-size(n * 4) <- data>>,
          reduce: {%{}, %{}} do
          {cells, instances} ->
            cx = x * 4 + div(rem(index, 66) - 1, 16)
            cy = y * 4 + div(rem(div(index, 66), 66) - 1, 16)
            cz = z * 4 + div(div(index, 66 * 66) - 1, 16)
            id = {1, (cx + 32) * 65536 + (cy + 32) * 256 + cz + 32}

            instance = %{
              definition_id: :crypto.hash(:sha256, <<version::64, elem(id, 1)::32>>),
              anchor: {cx * 128, cy * 128, cz * 128},
              orientation: 0
            }

            slots = for <<u::16-little, m::16-little <- raw>>, into: %{}, do: {u, {m, id}}
            {Map.put(cells, index, slots), Map.put(instances, id, instance)}
        end

      bytes = Payload.encode(%{p | refined: cells, instances: instances}, %{}, 1, version)
      {:ok, _} = Payload.decode(bytes)
      <<byte_size(bytes)::32, bytes::binary>>
    end
  end
end

Ortutol.Bake.run()
