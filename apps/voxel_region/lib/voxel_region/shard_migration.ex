defmodule VoxelRegion.ShardMigration do
  @moduledoc """
  水平扩展上线一次性幂等分片拆分迁移（决策稿 D3）：
  将存量单分片（`shard_id = "default"`）的 `voxel_safe_prefix`、`voxel_world_globals` 与 `voxel_overlay_log`
  在单一 PostgreSQL 事务内按 L3（512 m）对齐的 `ShardBounds` 拆分至目标 `WorldShard` 集合。

  设计不变量：
  - `voxel_page_segment` 与 `voxel_identity_locator` 天然按空间坐标正交，保持原位零拷贝；
  - 每个目标分片继承已发布前缀 `seq = P`（防止首次冷启误判 `prefix: nil` 而调用 `clear_unpublished` 清空存量页段）；
  - `voxel_world_globals` 保留共享目录/配置/保护区等全局字段，按 `ShardBounds.owns_cell?/2` 拆分带物理坐标归属的
    `beacons`、`service_anchors` 与 `mechanisms`（杜绝跨片驻留拉页与双片重复 tick 同一机关）；
  - `voxel_overlay_log` 按 `(level, region_x, region_z)` 重标 `shard_id`；
  - 重复执行完全幂等：若 `"default"` 已退场且全部目标分片前缀就位，直接返回 `{:ok, %{status: :already_split}}`。
  """

  alias DataService.Repo
  alias VoxelRegion.ShardBounds
  alias VoxelRegion.World.PageCodec

  @default_shard "default"
  @micro VoxelRegion.Spatial.micro_resolution()

  @doc "按生产 `VOXIM_TOPOLOGY` JSON 文件中的分片定义执行幂等拆分（SSOT，避免手抄边界出错）。"
  @spec split_default_shard_from_topology!(non_neg_integer(), Path.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def split_default_shard_from_topology!(content_version, topology_path, opts \\ [])
      when is_integer(content_version) and is_binary(topology_path) do
    topology = topology_path |> File.read!() |> Jason.decode!()
    scenes = Map.fetch!(topology, "scenes")

    specs =
      for scene <- scenes do
        raw = Map.fetch!(scene, "shard")

        %{
          shard_id: Map.fetch!(raw, "shard_id"),
          shard_code: Map.fetch!(raw, "shard_code"),
          rx_min: parse_bound(Map.get(raw, "rx_min"), :neg_inf),
          rx_max: parse_bound(Map.get(raw, "rx_max"), :pos_inf),
          rz_min: parse_bound(Map.get(raw, "rz_min"), :neg_inf),
          rz_max: parse_bound(Map.get(raw, "rz_max"), :pos_inf)
        }
      end

    split_default_shard!(content_version, specs, opts)
  end

  @doc "将 `content_version` 下 `shard_id = \"default\"` 的存量前缀、全局行与日志幂等拆分至指定分片列表。"
  @spec split_default_shard!(non_neg_integer(), [map() | keyword() | ShardBounds.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def split_default_shard!(content_version, shard_specs, opts \\ [])
      when is_integer(content_version) and is_list(shard_specs) and shard_specs != [] do
    shards =
      Enum.map(shard_specs, fn
        %ShardBounds{} = b -> b
        spec -> ShardBounds.new!(spec)
      end)

    ids = Enum.map(shards, & &1.shard_id)

    if Enum.member?(ids, @default_shard) or length(ids) != length(Enum.uniq(ids)) do
      raise ArgumentError, "target shard_ids must be unique and distinct from #{@default_shard}"
    end

    repo = Keyword.get(opts, :repo, Repo)
    cv = signed(content_version)

    repo.transaction(
      fn ->
        case Ecto.Adapters.SQL.query!(
               repo,
               "SELECT seq FROM voxel_safe_prefix WHERE content_version = $1 AND shard_id = $2 FOR UPDATE",
               [cv, @default_shard]
             ).rows do
          [] ->
            existing =
              Ecto.Adapters.SQL.query!(
                repo,
                "SELECT shard_id, seq FROM voxel_safe_prefix WHERE content_version = $1 AND shard_id = ANY($2::text[])",
                [cv, ids]
              ).rows
              |> Map.new(fn [sid, seq] -> {sid, seq} end)

            if Enum.all?(ids, &Map.has_key?(existing, &1)) do
              %{status: :already_split, shards: existing}
            else
              repo.rollback(:default_shard_not_found)
            end

          [[prefix]] ->
            %{rows: globals_rows} =
              Ecto.Adapters.SQL.query!(
                repo,
                "SELECT payload FROM voxel_world_globals WHERE content_version = $1 AND shard_id = $2 AND cut_seq = $3",
                [cv, @default_shard, prefix]
              )

            default_globals =
              case globals_rows do
                [[bin]] -> PageCodec.decode_term(bin)
                [] -> nil
              end

            shard_stats =
              Enum.with_index(shards)
              |> Map.new(fn {bounds, idx} ->
                Ecto.Adapters.SQL.query!(
                  repo,
                  "INSERT INTO voxel_safe_prefix (content_version, shard_id, seq) VALUES ($1, $2, $3) " <>
                    "ON CONFLICT (content_version, shard_id) DO NOTHING",
                  [cv, bounds.shard_id, prefix]
                )

                stats =
                  if default_globals != nil do
                    {filtered, counts} = scope_globals(default_globals, bounds, idx == 0)
                    encoded = PageCodec.encode_term(filtered)

                    Ecto.Adapters.SQL.query!(
                      repo,
                      "INSERT INTO voxel_world_globals (content_version, shard_id, cut_seq, payload) " <>
                        "VALUES ($1, $2, $3, $4) ON CONFLICT (content_version, shard_id, cut_seq) DO NOTHING",
                      [cv, bounds.shard_id, prefix, encoded]
                    )

                    counts
                  else
                    %{beacons: 0, mechanisms: 0, service_anchors: 0}
                  end

                {bounds.shard_id, stats}
              end)

            moved = retag_overlay_log(repo, cv, shards)

            Ecto.Adapters.SQL.query!(
              repo,
              "DELETE FROM voxel_world_globals WHERE content_version = $1 AND shard_id = $2",
              [cv, @default_shard]
            )

            Ecto.Adapters.SQL.query!(
              repo,
              "DELETE FROM voxel_safe_prefix WHERE content_version = $1 AND shard_id = $2",
              [cv, @default_shard]
            )

            %{
              status: :split,
              prefix: prefix,
              overlay_rows_moved: moved,
              shards: shard_stats
            }
        end
      end,
      timeout: 300_000
    )
  end

  defp scope_globals(globals, %ShardBounds{} = bounds, primary?) when is_map(globals) do
    beacons =
      globals
      |> Map.get(:beacons, %{})
      |> Enum.filter(fn {_id, record} -> owns_micro_or_default?(bounds, Map.get(record, :core), primary?) end)
      |> Map.new()

    service_anchors =
      globals
      |> Map.get(:service_anchors, %{})
      |> Enum.filter(fn {_k, record} -> owns_micro_or_default?(bounds, Map.get(record, :core), primary?) end)
      |> Map.new()

    mechanisms =
      globals
      |> Map.get(:mechanisms, %{})
      |> Enum.filter(fn {_id, record} -> owns_mechanism?(bounds, record, primary?) end)
      |> Map.new()

    filtered =
      globals
      |> maybe_replace(:beacons, beacons)
      |> maybe_replace(:service_anchors, service_anchors)
      |> maybe_replace(:mechanisms, mechanisms)

    {filtered,
     %{
       beacons: map_size(beacons),
       service_anchors: map_size(service_anchors),
       mechanisms: map_size(mechanisms)
     }}
  end

  defp maybe_replace(map, key, value) do
    if Map.has_key?(map, key), do: Map.put(map, key, value), else: map
  end

  defp owns_micro_or_default?(bounds, {x, y, z}, _primary?)
       when is_integer(x) and is_integer(y) and is_integer(z) do
    ShardBounds.owns_cell?(bounds, {Integer.floor_div(x, @micro), Integer.floor_div(y, @micro), Integer.floor_div(z, @micro)})
  end

  defp owns_micro_or_default?(_bounds, _other, primary?), do: primary?

  defp owns_mechanism?(bounds, record, primary?) when is_map(record) do
    cond do
      match?({x, y, z} when is_integer(x) and is_integer(y) and is_integer(z), Map.get(record, :anchor)) ->
        owns_micro_or_default?(bounds, record.anchor, primary?)

      match?({x, y, z} when is_integer(x) and is_integer(y) and is_integer(z), Map.get(record, :cell)) ->
        ShardBounds.owns_cell?(bounds, record.cell)

      match?({x, y, z} when is_number(x) and is_number(y) and is_number(z), Map.get(record, :pivot)) ->
        {px, py, pz} = record.pivot
        ShardBounds.owns_cell?(bounds, {floor(px), floor(py), floor(pz)})

      true ->
        primary?
    end
  end

  defp owns_mechanism?(_bounds, _record, primary?), do: primary?

  defp retag_overlay_log(repo, cv, shards) do
    per_shard =
      Enum.reduce(shards, 0, fn bounds, acc ->
        {scope_sql, scope_params} = overlay_scope_clause(bounds, 4)

        %{num_rows: n} =
          Ecto.Adapters.SQL.query!(
            repo,
            "UPDATE voxel_overlay_log SET shard_id = $1 WHERE content_version = $2 AND shard_id = $3" <>
              scope_sql,
            [bounds.shard_id, cv, @default_shard | scope_params]
          )

        acc + n
      end)

    # 残余 L4–L5 或非空间全局日志行归入首个主分片，保证 'default' 清零。
    %{num_rows: fallback} =
      Ecto.Adapters.SQL.query!(
        repo,
        "UPDATE voxel_overlay_log SET shard_id = $1 WHERE content_version = $2 AND shard_id = $3",
        [hd(shards).shard_id, cv, @default_shard]
      )

    per_shard + fallback
  end

  defp overlay_scope_clause(
         %ShardBounds{rx_min: rx_min, rx_max: rx_max, rz_min: rz_min, rz_max: rz_max},
         start_idx
       ) do
    {clauses, params, _} =
      [
        {"level <= 3", nil},
        if(is_integer(rx_min), do: {"(region_x << level) >= $", rx_min}),
        if(is_integer(rx_max), do: {"(region_x << level) < $", rx_max}),
        if(is_integer(rz_min), do: {"(region_z << level) >= $", rz_min}),
        if(is_integer(rz_max), do: {"(region_z << level) < $", rz_max})
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce({[], [], start_idx}, fn
        {sql, nil}, {cs, ps, idx} -> {cs ++ [sql], ps, idx}
        {sql, val}, {cs, ps, idx} -> {cs ++ [sql <> Integer.to_string(idx)], ps ++ [val], idx + 1}
      end)

    {" AND " <> Enum.join(clauses, " AND "), params}
  end

  defp parse_bound(nil, default), do: default
  defp parse_bound(v, _default) when is_integer(v), do: v

  defp signed(cv) do
    <<value::64-signed>> = <<cv::64>>
    value
  end
end
