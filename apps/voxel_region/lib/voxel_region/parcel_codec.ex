defmodule VoxelRegion.ParcelCodec do
  @moduledoc """
  分类：全局系统功能。城市 / POI 静态地块（`.vxparcel`）紧凑二进制编解码器（`"VXPL"` v1，切片 S6）。

  面向 `VoxelRegion.World.parcel_export/2` 与 `parcel_install/4` 的离线/分发存储，彻底替代大体积原始 ETF：
  - **宏格层**：按 `16³` 子块分砖（相对 `box` 原点）；整砖同材质无表皮仅占 `3 B`，混合砖按局部材质调色板紧凑编码；
  - **预制体定义**：复用切片 S1 `VoxelRegion.Prefab.DiskCodec`（`VXPZ`，135× 压缩），解码后逐字节还原原 `VXPD` v1–v4 并核对 `SHA-256`；
  - **微格细化层**：复用切片 S1 `VoxelRegion.World.PageCodec.encode_refined/2` 子块共享 `owner_table` + `mat_table`；
  - **整包保护**：外层经 OTP 29 `:zstd`（level 9）压缩并附 64 位 SHA-256 完整性校验，损坏或篡改显式拒绝。
  """

  alias VoxelRegion.{CollisionSource, RefinedSlots}
  alias VoxelRegion.Prefab.DiskCodec
  alias VoxelRegion.World.PageCodec

  @magic "VXPL"
  @version 1
  @flag_zstd 1
  @brick 16
  @zstd_opts %{compressionLevel: 9}

  @doc "将 `World.parcel_export/2` 产出的地块 map 编码为紧凑 `.vxparcel` 二进制。"
  @spec encode(map()) :: {:ok, binary()} | {:error, term()}
  def encode(
        %{box: {{x0, y0, z0}, {x1, y1, z1}}, cells: cells, definitions: definitions} = parcel
      )
      when x0 < x1 and y0 < y1 and z0 < z1 and is_map(cells) and is_map(definitions) do
    try do
      version = Map.get(parcel,:format,@version)
      true = version in [1,2]
      bricks_bin = encode_cell_bricks({{x0, y0, z0}, {x1, y1, z1}}, cells)
      defs_bin = encode_definitions(definitions)
      refined_bin = encode_refined_chunks(Map.get(parcel, :refined, %{}))

      meta =
        parcel
        |> Map.drop([:cells, :definitions, :refined])
        |> :erlang.term_to_binary()

      raw =
        IO.iodata_to_binary([
          <<x0::32-little-signed, y0::32-little-signed, z0::32-little-signed,
            x1::32-little-signed, y1::32-little-signed, z1::32-little-signed>>,
          <<byte_size(bricks_bin)::32-little>>,
          bricks_bin,
          <<byte_size(defs_bin)::32-little>>,
          defs_bin,
          <<byte_size(refined_bin)::32-little>>,
          refined_bin,
          <<byte_size(meta)::32-little>>,
          meta
        ])

      sha64 = hash64(raw)
      compressed = IO.iodata_to_binary(:zstd.compress(raw, @zstd_opts))

      {:ok,
       <<@magic, version::8, @flag_zstd::8, 0::16-little, sha64::64-little, compressed::binary>>}
    rescue
      e in [ArgumentError, MatchError] -> {:error, {:encode_failed, Exception.message(e)}}
    end
  end

  def encode(_), do: {:error, :invalid_parcel}

  @doc "解码并校验 `.vxparcel` 二进制，无损还原可供 `World.parcel_install/4` 消费的地块 map。"
  @spec decode(binary()) :: {:ok, map()} | {:error, term()}
  def decode(
        <<@magic, version::8, @flag_zstd::8, 0::16-little, expected_hash::64-little,
          body::binary>>
      ) when version in [1,2] do
    with {:ok, raw} <- decompress(body),
         true <- hash64(raw) == expected_hash || {:error, :checksum_mismatch},
         {:ok, parcel} <- decode_raw(raw),
         true <- version==Map.get(parcel,:format,1) || {:error,:invalid_parcel_format} do
      {:ok, parcel}
    end
  end

  def decode(_), do: {:error, :invalid_parcel_format}

  @doc "原子写入 `.vxparcel` 文件（先写临时文件再改名）。"
  @spec write_file(Path.t(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def write_file(path, parcel) do
    with {:ok, bytes} <- encode(parcel) do
      File.mkdir_p!(Path.dirname(path))
      tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
      File.write!(tmp, bytes)
      File.rename!(tmp, path)
      {:ok, byte_size(bytes)}
    end
  end

  @doc "读取并解码 `.vxparcel` 文件。"
  @spec read_file(Path.t()) :: {:ok, map()} | {:error, term()}
  def read_file(path) do
    with {:ok, bytes} <- File.read(path) do
      decode(bytes)
    end
  end

  # ---------------------------------------------------------------------------
  # 宏格 16³ 分砖编解码
  # ---------------------------------------------------------------------------

  defp encode_cell_bricks({{x0, y0, z0}, {x1, y1, z1}}, cells) do
    bx_max = div(x1 - x0 - 1, @brick)
    by_max = div(y1 - y0 - 1, @brick)
    bz_max = div(z1 - z0 - 1, @brick)

    bricks =
      for bz <- 0..bz_max, by <- 0..by_max, bx <- 0..bx_max do
        lx0 = x0 + bx * @brick
        ly0 = y0 + by * @brick
        lz0 = z0 + bz * @brick
        lx1 = min(lx0 + @brick, x1)
        ly1 = min(ly0 + @brick, y1)
        lz1 = min(lz0 + @brick, z1)
        encode_one_brick(lx0, ly0, lz0, lx1, ly1, lz1, cells)
      end

    IO.iodata_to_binary([<<length(bricks)::32-little>>, bricks])
  end

  defp encode_one_brick(lx0, ly0, lz0, lx1, ly1, lz1, cells) do
    ordered =
      for z <- lz0..(lz1 - 1), y <- ly0..(ly1 - 1), x <- lx0..(lx1 - 1) do
        Map.fetch!(cells, {x, y, z})
      end

    [{first_m, first_skin} | rest] = ordered

    if first_skin == nil and Enum.all?(rest, fn {m, s} -> m == first_m and s == nil end) do
      <<0::8, first_m::16-little>>
    else
      {mats_rev, _mat_idx, indices_rev, skins_rev, _pos} =
        Enum.reduce(ordered, {[], %{}, [], [], 0}, fn {m, skin}, {ml, mi, idxs, sks, pos} ->
          {ml, mi, code} =
            case Map.fetch(mi, m) do
              {:ok, c} ->
                {ml, mi, c}

              :error ->
                c = map_size(mi)
                {[m | ml], Map.put(mi, m, c), c}
            end

          sks = if skin == nil, do: sks, else: [{pos, skin} | sks]
          {ml, mi, [code | idxs], sks, pos + 1}
        end)

      mats = Enum.reverse(mats_rev)
      mat_count = length(mats)
      wide = if mat_count <= 256, do: 1, else: 2
      mat_table = for m <- mats, into: <<>>, do: <<m::16-little>>

      idx_bin =
        case wide do
          1 -> for c <- Enum.reverse(indices_rev), into: <<>>, do: <<c::8>>
          2 -> for c <- Enum.reverse(indices_rev), into: <<>>, do: <<c::16-little>>
        end

      skins_bin =
        case skins_rev do
          [] ->
            <<0::32-little>>

          list ->
            raw_sk = :erlang.term_to_binary(Enum.reverse(list))
            <<byte_size(raw_sk)::32-little, raw_sk::binary>>
        end

      <<1::8, wide::8, mat_count::16-little, mat_table::binary, idx_bin::binary,
        skins_bin::binary>>
    end
  end

  defp decode_cell_bricks({{x0, y0, z0}, {x1, y1, z1}}, <<brick_count::32-little, rest::binary>>) do
    bx_max = div(x1 - x0 - 1, @brick)
    by_max = div(y1 - y0 - 1, @brick)
    bz_max = div(z1 - z0 - 1, @brick)

    coords =
      for bz <- 0..bz_max, by <- 0..by_max, bx <- 0..bx_max do
        lx0 = x0 + bx * @brick
        ly0 = y0 + by * @brick
        lz0 = z0 + bz * @brick
        {lx0, ly0, lz0, min(lx0 + @brick, x1), min(ly0 + @brick, y1), min(lz0 + @brick, z1)}
      end

    if length(coords) != brick_count do
      {:error, :brick_count_mismatch}
    else
      Enum.reduce_while(coords, {:ok, [], rest}, fn {lx0, ly0, lz0, lx1, ly1, lz1},
                                                    {:ok, acc, bin} ->
        case decode_one_brick(lx0, ly0, lz0, lx1, ly1, lz1, bin) do
          {:ok, pairs, tail} -> {:cont, {:ok, [pairs | acc], tail}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, nested, <<>>} ->
          {:ok, nested |> Enum.reverse() |> List.flatten() |> Map.new()}

        {:ok, _, _} ->
          {:error, :trailing_brick_bytes}

        {:error, _} = err ->
          err
      end
    end
  end

  defp decode_cell_bricks(_, _), do: {:error, :invalid_brick_section}

  defp decode_one_brick(lx0, ly0, lz0, lx1, ly1, lz1, <<0::8, m::16-little, tail::binary>>) do
    pairs =
      for z <- lz0..(lz1 - 1), y <- ly0..(ly1 - 1), x <- lx0..(lx1 - 1) do
        {{x, y, z}, {m, nil}}
      end

    {:ok, pairs, tail}
  end

  defp decode_one_brick(
         lx0,
         ly0,
         lz0,
         lx1,
         ly1,
         lz1,
         <<1::8, wide::8, mat_count::16-little, rest::binary>>
       )
       when wide in [1, 2] and mat_count > 0 do
    count = (lx1 - lx0) * (ly1 - ly0) * (lz1 - lz0)
    mat_bytes = mat_count * 2
    idx_bytes = count * wide

    case rest do
      <<mat_table::binary-size(^mat_bytes), idx_bin::binary-size(^idx_bytes),
        skins_len::32-little, skins_raw::binary-size(skins_len), tail::binary>> ->
        mats = for <<m::16-little <- mat_table>>, do: m
        mat_tuple = List.to_tuple(mats)

        skins_map =
          if skins_len == 0 do
            %{}
          else
            skins_raw |> :erlang.binary_to_term([:safe]) |> Map.new()
          end

        indices =
          case wide do
            1 -> for <<c::8 <- idx_bin>>, do: c
            2 -> for <<c::16-little <- idx_bin>>, do: c
          end

        coords = for z <- lz0..(lz1 - 1), y <- ly0..(ly1 - 1), x <- lx0..(lx1 - 1), do: {x, y, z}

        pairs =
          coords
          |> Enum.zip(indices)
          |> Enum.with_index()
          |> Enum.map(fn {{coord, code}, pos} ->
            {coord, {elem(mat_tuple, code), Map.get(skins_map, pos)}}
          end)

        {:ok, pairs, tail}

      _ ->
        {:error, :truncated_palette_brick}
    end
  end

  defp decode_one_brick(_, _, _, _, _, _, _), do: {:error, :invalid_brick_tag}

  # ---------------------------------------------------------------------------
  # Prefab 定义（复用 S1 DiskCodec VXPZ）
  # ---------------------------------------------------------------------------

  defp encode_definitions(definitions) do
    entries =
      definitions
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {id, vxpd} ->
        true = is_binary(id) and byte_size(id) == 32
        vxpz = DiskCodec.encode!(vxpd)
        <<id::binary-size(32), byte_size(vxpz)::32-little, vxpz::binary>>
      end)

    IO.iodata_to_binary([<<length(entries)::32-little>>, entries])
  end

  defp decode_definitions(<<count::32-little, rest::binary>>) do
    decode_def_loop(count, rest, %{})
  end

  defp decode_definitions(_), do: {:error, :invalid_definitions_section}

  defp decode_def_loop(0, <<>>, acc), do: {:ok, acc}
  defp decode_def_loop(0, _, _), do: {:error, :trailing_definition_bytes}

  defp decode_def_loop(
         n,
         <<id::binary-size(32), len::32-little, vxpz::binary-size(len), rest::binary>>,
         acc
       )
       when n > 0 do
    with {:ok, vxpd} <- DiskCodec.decode(vxpz),
         true <- :crypto.hash(:sha256, vxpd) == id || {:error, :definition_hash_mismatch} do
      decode_def_loop(n - 1, rest, Map.put(acc, id, vxpd))
    end
  end

  defp decode_def_loop(_, _, _), do: {:error, :truncated_definition_entry}

  # ---------------------------------------------------------------------------
  # Refined 微格（按 16³ 子块复用 S1 PageCodec）
  # ---------------------------------------------------------------------------

  defp encode_refined_chunks(refined) when map_size(refined) == 0, do: <<0::32-little>>

  defp encode_refined_chunks(refined) do
    chunks =
      refined
      |> Enum.group_by(fn {cell, _slots} -> CollisionSource.chunk_coord(cell) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {{cx, cy, cz} = chunk, entries} ->
        payload = PageCodec.encode_refined(chunk, Map.new(entries))

        <<cx::32-little-signed, cy::32-little-signed, cz::32-little-signed,
          byte_size(payload)::32-little, payload::binary>>
      end)

    IO.iodata_to_binary([<<length(chunks)::32-little>>, chunks])
  end

  defp decode_refined_chunks(<<count::32-little, rest::binary>>) do
    decode_refined_loop(count, rest, %{})
  end

  defp decode_refined_chunks(_), do: {:error, :invalid_refined_section}

  defp decode_refined_loop(0, <<>>, acc), do: {:ok, acc}
  defp decode_refined_loop(0, _, _), do: {:error, :trailing_refined_bytes}

  defp decode_refined_loop(
         n,
         <<cx::32-little-signed, cy::32-little-signed, cz::32-little-signed, len::32-little,
           payload::binary-size(len), rest::binary>>,
         acc
       )
       when n > 0 do
    try do
      decoded = PageCodec.decode_unit({:chunk, :refined, {cx, cy, cz}}, payload)

      merged =
        Enum.reduce(decoded, acc, fn {cell, slots}, m ->
          Map.put(m, cell, RefinedSlots.to_map(slots))
        end)

      decode_refined_loop(n - 1, rest, merged)
    rescue
      _ -> {:error, :invalid_refined_chunk}
    end
  end

  defp decode_refined_loop(_, _, _), do: {:error, :truncated_refined_chunk}

  # ---------------------------------------------------------------------------
  # 解码主入口与辅助函数
  # ---------------------------------------------------------------------------

  defp decode_raw(
         <<x0::32-little-signed, y0::32-little-signed, z0::32-little-signed, x1::32-little-signed,
           y1::32-little-signed, z1::32-little-signed, bricks_len::32-little,
           bricks_bin::binary-size(bricks_len), defs_len::32-little,
           defs_bin::binary-size(defs_len), ref_len::32-little, ref_bin::binary-size(ref_len),
           meta_len::32-little, meta_bin::binary-size(meta_len)>>
       )
       when x0 < x1 and y0 < y1 and z0 < z1 do
    box = {{x0, y0, z0}, {x1, y1, z1}}

    with {:ok, cells} <- decode_cell_bricks(box, bricks_bin),
         {:ok, definitions} <- decode_definitions(defs_bin),
         {:ok, refined} <- decode_refined_chunks(ref_bin),
         {:ok, meta} <- decode_meta(meta_bin) do
      {:ok,
       meta
       |> Map.put(:box, box)
       |> Map.put(:cells, cells)
       |> Map.put(:definitions, definitions)
       |> Map.put(:refined, refined)}
    end
  end

  defp decode_raw(_), do: {:error, :truncated_parcel_sections}

  defp decode_meta(bin) do
    # 离线新 VM 尚未加载 World 的元数据键，复用冷启动回放的写入方加载与安全 ETF 解码。
    case VoxelRegion.OverlayLog.term(bin) do
      map when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_parcel_metadata}
    end
  rescue
    _ -> {:error, :invalid_parcel_metadata}
  end

  defp decompress(body) do
    {:ok, IO.iodata_to_binary(:zstd.decompress(body))}
  rescue
    _ -> {:error, :zstd_decompress_failed}
  catch
    _, _ -> {:error, :zstd_decompress_failed}
  end

  defp hash64(raw) do
    <<h::64-little, _::binary>> = :crypto.hash(:sha256, raw)
    h
  end
end
