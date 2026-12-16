# 将 Sekai `export_vxatlas` 产出的原始平面目录打包为 `.vxatlas`（8x8 分片 + zstd + SHA-256）。
#   mix run --no-start apps/voxel_region/bench/pack_sekai_atlas.exs <raw_export_dir> <out_atlas_dir> [compression_level]
{raw_dir, out_dir, level} =
  case System.argv() do
    [raw_dir, out_dir] ->
      {raw_dir, out_dir, 6}

    [raw_dir, out_dir, lvl] ->
      {raw_dir, out_dir, String.to_integer(lvl)}

    _ ->
      raise "usage: mix run --no-start apps/voxel_region/bench/pack_sekai_atlas.exs <raw_dir> <out_dir> [level]"
  end

started = System.monotonic_time(:millisecond)
{:ok, atlas} = VoxelRegion.SekaiAtlas.pack_raw_export(raw_dir, out_dir, compression_level: level)
elapsed = System.monotonic_time(:millisecond) - started

shards = Path.wildcard(Path.join([out_dir, "shards", "*.vxatlas"]))
shard_bytes = Enum.reduce(shards, 0, fn p, acc -> acc + File.stat!(p).size end)
vectors = Path.wildcard(Path.join([out_dir, "vectors", "*.vxv"]))
placements = Path.wildcard(Path.join([out_dir, "placements", "*.vxp"]))

IO.puts(
  "sekai_atlas packed id=#{atlas.atlas_id} v#{atlas.tile_version} (#{atlas.bytes_per_sample}B/pt) frame=#{atlas.coordinate_frame} heading=#{atlas.heading_deg}deg tiles=#{(atlas.tile_max_x - atlas.tile_min_x + 1) * (atlas.tile_max_z - atlas.tile_min_z + 1)} shards=#{length(shards)} vectors=#{length(vectors)} placements=#{length(placements)} bytes=#{shard_bytes} (#{Float.round(shard_bytes / (1024 * 1024), 2)} MiB) elapsed_ms=#{elapsed} fp=#{String.slice(atlas.fingerprint, 0, 16)}"
)
