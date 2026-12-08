defmodule VoxelRegion.ColumnBoundsIndex do
  @moduledoc """
  分类：全局系统功能。紧凑定长二进制列边界索引（`baseline/col_bounds.vxb`，切片 S3）。

  替代原 `baseline/index.etf` 中的 `%{{level, rx, rz} => {a, b, c, d}}` Elixir Map：
  - 磁盘与内存均以单一连续定长二进制承载（每列 16 字节：`4 × i32-little-signed`），零 BEAM Map 堆膨胀；
  - `data` 为不可变 off-heap refc binary，跨进程传递零拷贝、查询 `fetch/4` 为纯 `O(1)` 切片；
  - 精确无损覆盖任意 `i32` 高度与 `u16` 省区边界（兼容主世界、浮空岛及后续 Sekai 源）。

  ## 二进制格式（v1）

  - Header（10 B）：`"VXCB"`（4 B）+ `ver::8 = 1` + `extent::32-little-unsigned` + `level_count::8`
  - Level 目录（每级 17 B，按 `level` 升序）：
    `level::8, lo::32-little-signed, hi::32-little-signed, data_offset::64-little-unsigned`
  - Data 段：各级连续排列，每级含 `(hi - lo + 1)^2` 条 16 字节记录，按 `rx <- lo..hi, rz <- lo..hi` 行主序存放。
  """

  @magic "VXCB"
  @version 1
  @header_size 10
  @level_entry_size 17
  @record_size 16

  @type bounds :: {integer(), integer(), integer(), integer()}
  @type level_meta :: {integer(), integer(), pos_integer(), non_neg_integer()}

  @type t :: %__MODULE__{
          extent: pos_integer(),
          levels: %{optional(non_neg_integer()) => level_meta()},
          data: binary(),
          count: non_neg_integer()
        }

  @enforce_keys [:extent, :levels, :data, :count]
  defstruct [:extent, :levels, :data, :count]

  @doc "按各级有序二进制切片直接构造索引（Bake 主路径，零中间 Elixir Map）。"
  @spec from_level_binaries(pos_integer(), [{non_neg_integer(), integer(), integer(), binary()}]) ::
          t()
  def from_level_binaries(extent, level_specs)
      when is_integer(extent) and extent > 0 and is_list(level_specs) do
    sorted = Enum.sort_by(level_specs, &elem(&1, 0))

    {levels, chunks, _offset, count} =
      Enum.reduce(sorted, {%{}, [], 0, 0}, fn {level, lo, hi, bin},
                                              {lvl_acc, chunk_acc, off, cnt} ->
        true = is_integer(level) and level >= 0 and level <= 255
        true = is_integer(lo) and is_integer(hi) and lo <= hi
        side = hi - lo + 1
        expected_cols = side * side
        expected_bytes = expected_cols * @record_size

        if byte_size(bin) != expected_bytes do
          raise ArgumentError,
                "level #{level} bounds binary size mismatch: got #{byte_size(bin)}, expected #{expected_bytes}"
        end

        meta = {lo, hi, side, off}

        {Map.put(lvl_acc, level, meta), [bin | chunk_acc], off + expected_bytes,
         cnt + expected_cols}
      end)

    %__MODULE__{
      extent: extent,
      levels: levels,
      data: IO.iodata_to_binary(Enum.reverse(chunks)),
      count: count
    }
  end

  @doc "从旧格式 `%{{level, rx, rz} => {a, b, c, d}}` Map 转换（兼容旧工具与迁移）。"
  @spec from_bounds_map(pos_integer(), %{{non_neg_integer(), integer(), integer()} => bounds()}) ::
          t()
  def from_bounds_map(extent, bounds_map)
      when is_integer(extent) and extent > 0 and is_map(bounds_map) do
    by_level =
      Enum.group_by(bounds_map, fn {{level, _rx, _rz}, _b} -> level end)

    level_specs =
      Enum.map(by_level, fn {level, entries} ->
        xs = Enum.map(entries, fn {{_l, rx, _rz}, _} -> rx end)
        zs = Enum.map(entries, fn {{_l, _rx, rz}, _} -> rz end)
        lo = min(Enum.min(xs), Enum.min(zs))
        hi = max(Enum.max(xs), Enum.max(zs))

        bin =
          for rx <- lo..hi, rz <- lo..hi, into: <<>> do
            {a, b, c, d} = Map.fetch!(bounds_map, {level, rx, rz})
            pack_bounds({a, b, c, d})
          end

        {level, lo, hi, bin}
      end)

    from_level_binaries(extent, level_specs)
  end

  @doc "将四元组边界编码为 16 字节定长小端二进制。"
  @spec pack_bounds(bounds()) :: <<_::128>>
  def pack_bounds({a, b, c, d})
      when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) do
    <<a::32-little-signed, b::32-little-signed, c::32-little-signed, d::32-little-signed>>
  end

  @doc "编码为 `col_bounds.vxb` 完整二进制。"
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{extent: extent, levels: levels, data: data}) do
    sorted = levels |> Map.to_list() |> Enum.sort_by(&elem(&1, 0))

    dir =
      for {level, {lo, hi, _side, offset}} <- sorted, into: <<>> do
        <<level::8, lo::32-little-signed, hi::32-little-signed, offset::64-little-unsigned>>
      end

    <<@magic, @version::8, extent::32-little-unsigned, length(sorted)::8, dir::binary,
      data::binary>>
  end

  @doc "解码并校验 `col_bounds.vxb` 二进制（信任边界一次校验）。"
  @spec decode(binary()) :: {:ok, t()} | {:error, term()}
  def decode(<<@magic, @version::8, extent::32-little-unsigned, level_count::8, rest::binary>>)
      when extent > 0 do
    dir_bytes = level_count * @level_entry_size

    if byte_size(rest) < dir_bytes do
      {:error, :truncated_directory}
    else
      <<dir::binary-size(^dir_bytes), data::binary>> = rest
      parse_directory(dir, data, extent)
    end
  end

  def decode(<<@magic, ver::8, _::binary>>) when ver != @version,
    do: {:error, {:unsupported_version, ver}}

  def decode(_), do: {:error, :invalid_col_bounds_index}

  @doc "原子写入 `col_bounds.vxb`（同目录临时文件 + rename）。"
  @spec write_file(t(), Path.t()) :: :ok
  def write_file(%__MODULE__{} = index, path) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}.tmp"
    File.write!(tmp, encode(index))
    File.rename!(tmp, path)
    :ok
  end

  @doc "从磁盘读取并解码 `col_bounds.vxb`。"
  @spec read_file(Path.t()) :: {:ok, t()} | {:error, term()}
  def read_file(path) do
    case File.read(path) do
      {:ok, bytes} -> decode(bytes)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "O(1) 查询 `(level, rx, rz)` 列边界。"
  @spec fetch(t(), non_neg_integer(), integer(), integer()) :: {:ok, bounds()} | :error
  def fetch(%__MODULE__{levels: levels, data: data}, level, rx, rz) do
    case Map.fetch(levels, level) do
      {:ok, {lo, hi, side, offset}} when rx >= lo and rx <= hi and rz >= lo and rz <= hi ->
        pos = offset + ((rx - lo) * side + (rz - lo)) * @record_size

        <<a::32-little-signed, b::32-little-signed, c::32-little-signed, d::32-little-signed>> =
          binary_part(data, pos, @record_size)

        {:ok, {a, b, c, d}}

      _ ->
        :error
    end
  end

  @doc "总索引列数。"
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{count: count}), do: count

  @doc "已索引的所有 level（升序）。"
  @spec levels(t()) :: [non_neg_integer()]
  def levels(%__MODULE__{levels: levels}), do: levels |> Map.keys() |> Enum.sort()

  @doc "遍历单级全部 `{{rx, rz}, bounds}`，按 `(rx, rz)` 确定顺序返回。"
  @spec level_entries(t(), non_neg_integer()) :: [{{integer(), integer()}, bounds()}]
  def level_entries(%__MODULE__{levels: levels, data: data}, level) do
    case Map.fetch(levels, level) do
      {:ok, {lo, hi, side, offset}} ->
        for rx <- lo..hi, rz <- lo..hi do
          pos = offset + ((rx - lo) * side + (rz - lo)) * @record_size

          <<a::32-little-signed, b::32-little-signed, c::32-little-signed, d::32-little-signed>> =
            binary_part(data, pos, @record_size)

          {{rx, rz}, {a, b, c, d}}
        end

      :error ->
        []
    end
  end

  @doc "遍历全部级别的 `{{level, rx, rz}, bounds}`。"
  @spec all_entries(t()) :: [{{non_neg_integer(), integer(), integer()}, bounds()}]
  def all_entries(%__MODULE__{} = index) do
    for level <- levels(index), {{rx, rz}, bounds} <- level_entries(index, level) do
      {{level, rx, rz}, bounds}
    end
  end

  @doc "文件头固定字节数（用于估算与测试）。"
  @spec header_size() :: pos_integer()
  def header_size, do: @header_size

  defp parse_directory(dir, data, extent) do
    parse_directory_entries(dir, data, %{}, 0, 0, extent)
  end

  defp parse_directory_entries(<<>>, data, levels, expected_offset, count, extent) do
    if byte_size(data) == expected_offset do
      {:ok, %__MODULE__{extent: extent, levels: levels, data: data, count: count}}
    else
      {:error, :data_size_mismatch}
    end
  end

  defp parse_directory_entries(
         <<level::8, lo::32-little-signed, hi::32-little-signed, offset::64-little-unsigned,
           rest::binary>>,
         data,
         levels,
         expected_offset,
         count,
         extent
       ) do
    cond do
      lo > hi ->
        {:error, {:invalid_range, level, lo, hi}}

      Map.has_key?(levels, level) ->
        {:error, {:duplicate_level, level}}

      offset != expected_offset ->
        {:error, {:invalid_offset, level, offset, expected_offset}}

      true ->
        side = hi - lo + 1
        cols = side * side
        bytes = cols * @record_size

        if offset + bytes > byte_size(data) do
          {:error, :truncated_data}
        else
          parse_directory_entries(
            rest,
            data,
            Map.put(levels, level, {lo, hi, side, offset}),
            offset + bytes,
            count + cols,
            extent
          )
        end
    end
  end
end
