defmodule CharacterServer.Migration do
  @moduledoc """
  旧版体素全局表（`voxel_world_globals` / `voxel_world_state`）到 `character_server` 独立 PG 资产表的
  可重复、幂等一次性回填工具。

  不变量：
  - 所有表写入采用 `ON CONFLICT DO NOTHING` 或幂等 `idempotency_key`，重复执行零重复发料、零覆盖已产生的新交易状态；
  - 仅在升级旧库快照时按需调用，不进入在线热路径。
  """

  alias DataService.{CharacterAssets, Repo}
  alias Ecto.Adapters.SQL

  @doc """
  从指定 `content_version`（u64 整数）的 `voxel_world_globals` 与 `voxel_world_state`
  最新切点幂等回填 8 类角色资产至 PG 关系表。
  """
  @spec backfill_from_voxel_tables(non_neg_integer()) :: {:ok, map()} | {:error, term()}
  def backfill_from_voxel_tables(content_version)
      when is_integer(content_version) and content_version >= 0 do
    <<signed_cv::64-signed>> = <<content_version::64>>

    Repo.transaction(fn ->
      globals_counts = backfill_globals_in_tx(signed_cv)
      state_counts = backfill_world_state_in_tx(signed_cv)
      Map.merge(globals_counts, state_counts)
    end)
  end

  defp backfill_globals_in_tx(cv) do
    case SQL.query!(
           Repo,
           "SELECT payload FROM voxel_world_globals WHERE content_version = $1 ORDER BY cut_seq DESC LIMIT 1",
           [cv]
         ).rows do
      [[bin]] when is_binary(bin) ->
        globals = decode_payload(bin)
        now = DateTime.utc_now()
        phase_map = Map.get(globals, :phase_inventory, %{})

        mats =
          globals
          |> Map.get(:material_balances, %{})
          |> Enum.count(fn
            {{cid, mat}, bal}
            when is_integer(cid) and cid > 0 and is_integer(mat) and mat > 0 and
                   is_integer(bal) and bal > 0 ->
              {pe, pu, present} =
                case Map.fetch(phase_map, {cid, mat}) do
                  :error ->
                    {0.0, 0.0, false}

                  {:ok, {e, u}} when is_number(e) and is_number(u) and u >= 0 and u == u * 1.0 ->
                    {e * 1.0, u * 1.0, true}

                  _ ->
                    Repo.rollback({:invalid_phase_inventory, cid, mat})
                end

              SQL.query!(
                Repo,
                """
                INSERT INTO character_materials (cid, material, balance, phase_energy, phase_units, revision, updated_at, phase_present)
                VALUES ($1, $2, $3, $4, $5, 1, $6, $7)
                ON CONFLICT (cid, material) DO NOTHING
                """,
                [cid, mat, bal, pe, pu, now, present]
              )

              true

            _ ->
              false
          end)

        casters =
          globals
          |> Map.get(:caster_energy, %{})
          |> Enum.count(fn
            {cid, energy} when is_integer(cid) and cid > 0 and is_number(energy) ->
              energy_mj =
                if is_integer(energy), do: max(energy, 0), else: max(round(energy * 1000), 0)

              SQL.query!(
                Repo,
                """
                INSERT INTO character_caster_state (cid, energy_mj, granted_j, revision, updated_at)
                VALUES ($1, $2, 0.0, 1, $3)
                ON CONFLICT (cid) DO NOTHING
                """,
                [cid, energy_mj, now]
              )

              true

            _ ->
              false
          end)

        beacons =
          globals
          |> Map.get(:beacon_attunements, %{})
          |> Enum.reduce(0, fn
            {cid, ids}, acc when is_integer(cid) and cid > 0 and is_list(ids) ->
              Enum.each(ids, fn id ->
                if is_binary(id) and byte_size(id) > 0 do
                  CharacterAssets.attune_beacon(cid, id)
                end
              end)

              acc + length(ids)

            _, acc ->
              acc
          end)

        %{materials_backfilled: mats, casters_backfilled: casters, beacons_backfilled: beacons}

      _ ->
        %{materials_backfilled: 0, casters_backfilled: 0, beacons_backfilled: 0}
    end
  end

  defp backfill_world_state_in_tx(cv) do
    rows =
      SQL.query!(
        Repo,
        """
        SELECT DISTINCT ON (domain, entity_key) domain, entity_key, payload
        FROM voxel_world_state
        WHERE content_version = $1 AND domain IN (1, 2)
        ORDER BY domain, entity_key, cut_seq DESC
        """,
        [cv]
      ).rows

    Enum.reduce(rows, %{items_backfilled: 0, licenses_backfilled: 0}, fn
      [1, <<cid::unsigned-64>>, bin], acc ->
        data = decode_payload(bin)
        now = DateTime.utc_now()

        item_count =
          data
          |> Map.get(:items, %{})
          |> Enum.count(fn
            {{item_id, slots}, count}
            when is_integer(item_id) and item_id > 0 and is_list(slots) and is_integer(count) and
                   count > 0 ->
              norm = slots |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort()
              skey = :crypto.hash(:sha256, :erlang.term_to_binary(norm))
              encoded = %{"entries" => Enum.map(norm, fn {k, v} -> [k, v] end)}

              SQL.query!(
                Repo,
                """
                INSERT INTO character_items (cid, item_id, slots_key, slots, count, revision, updated_at)
                VALUES ($1, $2, $3, $4, $5, 1, $6)
                ON CONFLICT (cid, item_id, slots_key) DO NOTHING
                """,
                [cid, item_id, skey, encoded, count, now]
              )

              true

            _ ->
              false
          end)

        loadout = Map.get(data, :loadout, %{})

        Enum.each(loadout, fn
          {slot, {item_id, slots}}
          when is_atom(slot) and is_integer(item_id) and is_list(slots) ->
            norm = slots |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort()
            skey = :crypto.hash(:sha256, :erlang.term_to_binary(norm))
            encoded = %{"entries" => Enum.map(norm, fn {k, v} -> [k, v] end)}

            SQL.query!(
              Repo,
              """
              INSERT INTO character_loadouts (cid, slot, item_id, slots_key, slots, updated_at)
              VALUES ($1, $2, $3, $4, $5, $6)
              ON CONFLICT (cid, slot) DO NOTHING
              """,
              [cid, Atom.to_string(slot), item_id, skey, encoded, now]
            )

          _ ->
            :ok
        end)

        %{acc | items_backfilled: acc.items_backfilled + item_count}

      [2, def_id, bin], acc when is_binary(def_id) and byte_size(def_id) > 0 ->
        entry = decode_payload(bin)
        now = DateTime.utc_now()

        if is_map(entry) and is_integer(entry[:owner]) and entry[:owner] > 0 do
          mode_str = Atom.to_string(entry[:mode] || :public_free)
          price = entry[:price] || 0

          SQL.query!(
            Repo,
            """
            INSERT INTO prefab_licenses (definition_id, owner_cid, mode, price, updated_at)
            VALUES ($1, $2, $3, $4, $5)
            ON CONFLICT (definition_id) DO NOTHING
            """,
            [def_id, entry.owner, mode_str, price, now]
          )

          Enum.each(Map.get(entry, :holders, MapSet.new()), fn holder_cid ->
            if is_integer(holder_cid) and holder_cid > 0 do
              SQL.query!(
                Repo,
                """
                INSERT INTO prefab_license_holders (definition_id, holder_cid, granted_at)
                VALUES ($1, $2, $3)
                ON CONFLICT (definition_id, holder_cid) DO NOTHING
                """,
                [def_id, holder_cid, now]
              )
            end
          end)

          %{acc | licenses_backfilled: acc.licenses_backfilled + 1}
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  # 一次性历史表回填：读取本系统自身持久化在 PostgreSQL 中的历史快照（可能包含已迁出/删除的旧版本原子，
  # 且离线 eval 进程未必已加载 voxel_region 模块），与 `VoxelRegion.OverlayLog` 快照读取一致。
  defp decode_payload(<<"VXP3", 0, compressed::binary>>) do
    bin = compressed |> :zstd.decompress() |> IO.iodata_to_binary()

    case :erlang.binary_to_term(bin) do
      %{format: 1, value: value} -> value
      other -> other
    end
  end

  defp decode_payload(bin) when is_binary(bin) do
    case :erlang.binary_to_term(bin) do
      %{format: 1, value: value} -> value
      other -> other
    end
  end
end
