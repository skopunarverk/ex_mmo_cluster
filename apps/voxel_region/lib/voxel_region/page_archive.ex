defmodule VoxelRegion.PageArchive do
  @moduledoc """
  分类：全局系统功能。PG 冷页归档与无损回迁（`".vxarchive"` `"VXAR"` v1，切片 S6）。

  配合 `DataService.Voxel.PageStore` 完成两阶段安全归档：
  1. 在 `REPEATABLE READ READ ONLY` 快照下抽取 `cut_seq <= max_cut_seq` 的冷页最新可见段行；
  2. 将整包段行经 OTP 29 `:zstd`（level 9）+ 64 位 SHA-256 完整性校验原子写入 `.vxarchive` 文件并回读校验；
  3. 仅在文件落盘且校验通过后，删除 PG 中 `cut_seq <= archive_prefix` 的已归档页行（并发新提交的 `cut_seq > archive_prefix` 永不被删）；
  4. 回迁时校验 `.vxarchive` 完整性与 `content_version`，原子插回 `voxel_page_segment` 后由正常 `read_pages/4` 可见。
  """

  alias DataService.Voxel.PageStore

  @magic "VXAR"
  @version 1
  @flag_zstd 1
  @zstd_opts %{compressionLevel: 9}

  @doc "将冷页快照编码为自校验 `.vxarchive` 二进制。"
  @spec encode(non_neg_integer(), non_neg_integer(), [map()]) :: binary()
  def encode(content_version, prefix, rows)
      when is_integer(content_version) and is_integer(prefix) and is_list(rows) do
    encode(content_version,prefix,rows,@version)
  end

  defp encode(content_version,prefix,rows,version) do
    sorted =
      Enum.sort_by(rows, fn r ->
        {r.level, r.region, r.segment, r.chunk}
      end)

    raw_rows =
      for r <- sorted, into: <<>> do
        {rx, ry, rz} = r.region
        {cx, cy, cz} = r.chunk
        payload = r.payload

        <<r.level::8, rx::32-little-signed, ry::32-little-signed, rz::32-little-signed,
          r.segment::16-little-signed, cx::32-little-signed, cy::32-little-signed,
          cz::32-little-signed, byte_size(payload)::32-little, payload::binary>>
      end

    raw =
      <<content_version::64-little, prefix::64-little-signed, length(sorted)::32-little,
        raw_rows::binary>>

    sha64 = hash64(raw)
    compressed = IO.iodata_to_binary(:zstd.compress(raw, @zstd_opts))

    <<@magic, version::8, @flag_zstd::8, 0::16-little, sha64::64-little, compressed::binary>>
  end

  @doc "解码并校验 `.vxarchive` 二进制。"
  @spec decode(binary()) ::
          {:ok, %{content_version: non_neg_integer(), prefix: integer(), rows: [map()]}}
          | {:error, term()}
  def decode(
        <<@magic, version::8, @flag_zstd::8, 0::16-little, expected_hash::64-little,
          body::binary>>
      ) when version in [1,2] do
    with {:ok, raw} <- decompress(body),
         true <- hash64(raw) == expected_hash || {:error, :checksum_mismatch},
         {:ok, decoded} <- decode_raw(raw) do
      {:ok, decoded}
    end
  end

  def decode(_), do: {:error, :invalid_archive_format}

  @doc """
  两阶段安全归档：抽取冷页 → 原子写 `.vxarchive` → 回读验签 → 删除 PG 中 `cut_seq <= prefix` 的已归档页行。

  选项：
  - `:exclude_pages` — 不允许归档的活跃页集合（`MapSet` 或列表，项为 `{level, region}`）
  - `:repo` — 传给 `PageStore` 的 Ecto Repo
  """
  @spec archive_cold_pages(non_neg_integer(), integer(), Path.t(), keyword()) ::
          {:ok,
           %{
             archived_pages: non_neg_integer(),
             archived_rows: non_neg_integer(),
             deleted_rows: non_neg_integer(),
             bytes: non_neg_integer(),
             prefix: integer() | nil
           }}
          | {:error, term()}
  def archive_cold_pages(content_version, max_cut_seq, archive_path, opts \\ []) do
    exclude = opts |> Keyword.get(:exclude_pages, []) |> MapSet.new()
    store_opts = Keyword.take(opts, [:repo])

    cold_keys =
      content_version
      |> PageStore.cold_page_keys(max_cut_seq, store_opts)
      |> Enum.reject(&MapSet.member?(exclude, &1))

    if cold_keys == [] do
      {:ok,
       %{
         archived_pages: 0,
         archived_rows: 0,
         deleted_rows: 0,
         bytes: 0,
         prefix: PageStore.prefix(content_version, store_opts)
       }}
    else
      %{prefix: prefix, rows: rows, globals: globals} =
        PageStore.snapshot_pages(content_version, cold_keys, store_opts)

      version =
        case VoxelRegion.World.Pages.decode(globals) do
          %{page_format: f} when f in [6, 7] -> 2
          %{page_format: old} when old in 2..5 -> 1
        end
      bytes = encode(content_version, prefix, rows,version)
      File.mkdir_p!(Path.dirname(archive_path))
      tmp = "#{archive_path}.tmp.#{System.unique_integer([:positive])}"
      File.write!(tmp, bytes)
      File.rename!(tmp, archive_path)

      # 落盘后强校验回读，确认归档完整无损后才从 PG 删除。
      with {:ok, verified_bytes} <- File.read(archive_path),
           {:ok, verified} <- decode(verified_bytes),
           true <-
             (verified.content_version == content_version and verified.prefix == prefix and
                length(verified.rows) == length(rows)) || {:error, :archive_verification_failed} do
        # Fine 身份仅在 home 页。没有原子归档标记前始终保留源行。
        deleted = if version==2, do: 0, else: PageStore.delete_archived_pages(content_version, cold_keys, prefix, store_opts)

        {:ok,
         %{
           archived_pages: length(cold_keys),
           archived_rows: length(rows),
           deleted_rows: deleted,
           bytes: byte_size(bytes),
           prefix: prefix
         }}
      end
    end
  end

  @doc "校验 `.vxarchive` 文件并原子回迁至 PG `voxel_page_segment`。"
  @spec restore_archive(non_neg_integer(), Path.t(), keyword()) ::
          {:ok, %{restored_rows: non_neg_integer(), prefix: integer()}} | {:error, term()}
  def restore_archive(expected_content_version, archive_path, opts \\ []) do
    store_opts = Keyword.take(opts, [:repo])

    with {:ok, bytes} <- File.read(archive_path),
         true <- not match?(<<@magic,2,_::binary>>,bytes) or Keyword.get(opts,:isolated_copy,false) || {:error,:fine_unsupported},
         {:ok, %{content_version: cv, prefix: prefix, rows: rows}} <- decode(bytes),
         true <- cv == expected_content_version || {:error, :content_version_mismatch} do
      :ok = PageStore.restore_pages(cv, prefix, rows, store_opts)
      {:ok, %{restored_rows: length(rows), prefix: prefix}}
    end
  end

  defp decode_raw(<<cv::64-little, prefix::64-little-signed, count::32-little, rest::binary>>) do
    decode_rows(count, rest, [], cv, prefix)
  end

  defp decode_raw(_), do: {:error, :truncated_archive}

  defp decode_rows(0, <<>>, acc, cv, prefix) do
    {:ok, %{content_version: cv, prefix: prefix, rows: Enum.reverse(acc)}}
  end

  defp decode_rows(0, _, _, _, _), do: {:error, :trailing_archive_bytes}

  defp decode_rows(
         n,
         <<level::8, rx::32-little-signed, ry::32-little-signed, rz::32-little-signed,
           segment::16-little-signed, cx::32-little-signed, cy::32-little-signed,
           cz::32-little-signed, len::32-little, payload::binary-size(len), rest::binary>>,
         acc,
         cv,
         prefix
       )
       when n > 0 do
    row = %{
      level: level,
      region: {rx, ry, rz},
      segment: segment,
      chunk: {cx, cy, cz},
      payload: payload
    }

    decode_rows(n - 1, rest, [row | acc], cv, prefix)
  end

  defp decode_rows(_, _, _, _, _), do: {:error, :truncated_archive_row}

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
