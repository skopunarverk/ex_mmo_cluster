defmodule VoxelRegion.Prefab.DiskCodec do
  @moduledoc """
  全局系统功能：`.vxpd` 预制体定义的透明落盘压缩编解码（`"VXPZ"` v1，切片 S1）。

  保持线上 `VXPD` v1–v10 字节与 `SHA-256` 内容寻址身份。v5–v10 机构原样落盘。v1–v4 压缩规则如下。
  - **落盘**：将微格与宏格阵列按局部包围盒相对坐标平面化 + 局部材质调色板重排后经 OTP 29 原生 `:zstd`（level 12）压缩，
    以 `<<"VXPZ", 1::8, ...>>` 写盘（672 份真实青岚预制体实测 40.68 MB → 0.33 MB，缩小 123.9×）；
  - **读盘**：遇 `"VXPD"` 旧未压缩文件原样透传，遇 `"VXPZ"` 透明还原为**逐字节一致**的原 `VXPD` v1–v4；
    损坏流或非法格式显式返回 `{:error, :invalid_prefab_disk_format}`，不静默降级。
  """

  @magic "VXPZ"
  @disk_version 1
  @zstd_opts %{compressionLevel: 12}

  @doc "将合法 `VXPD` v1–v4 与 v10、v13 压缩为 `VXPZ`，v5–v9（机构）与 v11（精细叶）直接写入完整原字节。"
  @spec encode(binary()) :: {:ok, binary()} | {:error, :invalid_prefab_disk_format}
  def encode(<<"VXPD", version::32-little, rest::binary>>) when version in [1, 2, 3, 4, 10, 13] do
    with {:ok, parts} <- split_vxpd(version, rest) do
      action_tail =
        if version in [10, 13],
          do: [<<byte_size(parts.actions)::32-little>>, parts.actions],
          else: []

      raw =
        IO.iodata_to_binary([
          <<version::8>>,
          pack_cells(parts.cells),
          <<parts.child_count::32-little>>,
          parts.children,
          <<parts.att_count::32-little>>,
          parts.attachments,
          pack_cells(parts.macros),
          <<parts.bind_count::32-little>>,
          parts.bindings
          | action_tail
        ])

      compressed = :zstd.compress(raw, @zstd_opts) |> IO.iodata_to_binary()
      {:ok, <<@magic, @disk_version::8, compressed::binary>>}
    end
  end

  # 小型机构定义（v5..v9）与独立精细叶（v11）直接保留完整原字节，读取沿用原始字节分支。
  def encode(<<"VXPD", version::32-little, _::binary>> = bytes)
      when version in 5..9 or version == 11,
      do: {:ok, bytes}

  def encode(_), do: {:error, :invalid_prefab_disk_format}

  @doc "同 `encode/1`，非法输入显式抛出 `ArgumentError`。"
  @spec encode!(binary()) :: binary()
  def encode!(bytes) do
    case encode(bytes) do
      {:ok, encoded} -> encoded
      {:error, reason} -> raise ArgumentError, "cannot encode prefab for disk: #{inspect(reason)}"
    end
  end

  @doc "透明读取原始 `VXPD` 或紧凑 `VXPZ`，还原逐字节一致的 `VXPD`。"
  @spec decode(binary()) :: {:ok, binary()} | {:error, :invalid_prefab_disk_format}
  def decode(<<"VXPD", _::binary>> = legacy), do: {:ok, legacy}

  def decode(<<@magic, @disk_version::8, compressed::binary>>) do
    with {:ok, raw} <- decompress(compressed),
         {:ok, vxpd} <- rebuild_vxpd(raw) do
      {:ok, vxpd}
    end
  end

  def decode(_), do: {:error, :invalid_prefab_disk_format}

  @doc "从路径读取并透明解码为原始 `VXPD` 字节。"
  @spec read_file(Path.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(path) do
    with {:ok, disk_bytes} <- File.read(path) do
      decode(disk_bytes)
    end
  end

  @doc "同 `read_file/1`，失败时抛出异常。"
  @spec read_file!(Path.t()) :: binary()
  def read_file!(path) do
    case read_file(path) do
      {:ok, bytes} -> bytes
      {:error, reason} -> raise "failed to read prefab #{path}: #{inspect(reason)}"
    end
  end

  # ---- VXPD v1..v4 无损拆分与还原

  defp split_vxpd(
         version,
         <<n::32-little, cells::binary-size(n * 14), c::32-little, children::binary-size(c * 49),
           tail::binary>>
       ) do
    case {version, tail} do
      {1, <<>>} ->
        {:ok,
         %{
           cells: cells,
           child_count: c,
           children: children,
           att_count: 0,
           attachments: <<>>,
           macros: <<>>,
           bind_count: 0,
           bindings: <<>>
         }}

      {2, <<a::32-little, att::binary-size(a * 21)>>} ->
        {:ok,
         %{
           cells: cells,
           child_count: c,
           children: children,
           att_count: a,
           attachments: att,
           macros: <<>>,
           bind_count: 0,
           bindings: <<>>
         }}

      {3, <<a::32-little, att::binary-size(a * 21), m::32-little, macros::binary-size(m * 14)>>} ->
        {:ok,
         %{
           cells: cells,
           child_count: c,
           children: children,
           att_count: a,
           attachments: att,
           macros: macros,
           bind_count: 0,
           bindings: <<>>
         }}

      {4,
       <<a::32-little, att::binary-size(a * 21), m::32-little, macros::binary-size(m * 14),
         b::32-little, bindings::binary-size(b * 4)>>} ->
        {:ok,
         %{
           cells: cells,
           child_count: c,
           children: children,
           att_count: a,
           attachments: att,
           macros: macros,
           bind_count: b,
           bindings: bindings,
           actions: <<>>
         }}

      {v,
       <<a::32-little, att::binary-size(a * 21), m::32-little, macros::binary-size(m * 14),
         b::32-little, bindings::binary-size(b * 4), actions::binary>>}
      when v in [10, 13] and byte_size(actions) > 0 ->
        {:ok,
         %{
           cells: cells,
           child_count: c,
           children: children,
           att_count: a,
           attachments: att,
           macros: macros,
           bind_count: b,
           bindings: bindings,
           actions: actions
         }}

      _ ->
        {:error, :invalid_prefab_disk_format}
    end
  end

  defp split_vxpd(_, _), do: {:error, :invalid_prefab_disk_format}

  defp rebuild_vxpd(<<version::8, rest::binary>>) when version in [1, 2, 3, 4, 10, 13] do
    with {:ok, cell_count, cells_bin, rest} <- unpack_cells(rest),
         <<c::32-little, children::binary-size(c * 49), a::32-little, att::binary-size(a * 21),
           rest::binary>> <- rest,
         {:ok, macro_count, macros_bin, rest} <- unpack_cells(rest),
         <<b::32-little, bindings::binary-size(b * 4), tail_rest::binary>> <- rest do
      tail =
        case {version, tail_rest} do
          {1, <<>>} when a == 0 and macro_count == 0 and b == 0 ->
            []

          {2, <<>>} when macro_count == 0 and b == 0 ->
            [<<a::32-little>>, att]

          {3, <<>>} when b == 0 ->
            [<<a::32-little>>, att, <<macro_count::32-little>>, macros_bin]

          {4, <<>>} ->
            [
              <<a::32-little>>,
              att,
              <<macro_count::32-little>>,
              macros_bin,
              <<b::32-little>>,
              bindings
            ]

          {v, <<act_len::32-little, actions::binary-size(act_len)>>}
          when v in [10, 13] and act_len > 0 ->
            [
              <<a::32-little>>,
              att,
              <<macro_count::32-little>>,
              macros_bin,
              <<b::32-little>>,
              bindings,
              actions
            ]

          _ ->
            :invalid
        end

      if tail == :invalid do
        {:error, :invalid_prefab_disk_format}
      else
        {:ok,
         IO.iodata_to_binary([
           <<"VXPD", version::32-little, cell_count::32-little>>,
           cells_bin,
           <<c::32-little>>,
           children
           | tail
         ])}
      end
    else
      _ -> {:error, :invalid_prefab_disk_format}
    end
  end

  defp rebuild_vxpd(_), do: {:error, :invalid_prefab_disk_format}

  # ---- 格阵列包围盒相对坐标平面化 + 局部材质调色板

  defp pack_cells(<<>>), do: <<0::32-little>>

  defp pack_cells(cells_bin) do
    rows =
      for <<x::signed-little-32, y::signed-little-32, z::signed-little-32,
            m::16-little <- cells_bin>>,
          do: {x, y, z, m}

    n = length(rows)

    {min_x, max_x, min_y, max_y, min_z, max_z, mats_rev, mat_map} =
      Enum.reduce(rows, {nil, nil, nil, nil, nil, nil, [], %{}}, fn {x, y, z, m},
                                                                    {lx, hx, ly, hy, lz, hz, mr,
                                                                     mm} ->
        {mr, mm} =
          case Map.fetch(mm, m) do
            {:ok, _} -> {mr, mm}
            :error -> {[m | mr], Map.put(mm, m, map_size(mm))}
          end

        if lx == nil do
          {x, x, y, y, z, z, mr, mm}
        else
          {min(lx, x), max(hx, x), min(ly, y), max(hy, y), min(lz, z), max(hz, z), mr, mm}
        end
      end)

    max_span = Enum.max([max_x - min_x, max_y - min_y, max_z - min_z])
    coord_width = coord_width(max_span)
    mats = Enum.reverse(mats_rev)
    mat_count = length(mats)
    mat_width = if mat_count <= 256, do: 1, else: 2

    dx_bin = for({x, _, _, _} <- rows, into: <<>>, do: pack_uint(x - min_x, coord_width))
    dy_bin = for({_, y, _, _} <- rows, into: <<>>, do: pack_uint(y - min_y, coord_width))
    dz_bin = for({_, _, z, _} <- rows, into: <<>>, do: pack_uint(z - min_z, coord_width))

    mi_bin =
      for({_, _, _, m} <- rows, into: <<>>, do: pack_uint(Map.fetch!(mat_map, m), mat_width))

    mats_bin = for(m <- mats, into: <<>>, do: <<m::16-little>>)

    IO.iodata_to_binary([
      <<n::32-little, min_x::signed-little-32, min_y::signed-little-32, min_z::signed-little-32,
        coord_width::8, mat_width::8, mat_count::16-little>>,
      mats_bin,
      dx_bin,
      dy_bin,
      dz_bin,
      mi_bin
    ])
  end

  defp unpack_cells(<<0::32-little, rest::binary>>), do: {:ok, 0, <<>>, rest}

  defp unpack_cells(
         <<n::32-little, min_x::signed-little-32, min_y::signed-little-32,
           min_z::signed-little-32, cw::8, mw::8, mat_count::16-little, rest::binary>>
       )
       when n > 0 and cw in [1, 2, 4] and mw in [1, 2] and mat_count > 0 do
    mats_bytes = mat_count * 2
    axis_bytes = n * cw
    mi_bytes = n * mw

    case rest do
      <<mats_bin::binary-size(^mats_bytes), dx_bin::binary-size(^axis_bytes),
        dy_bin::binary-size(^axis_bytes), dz_bin::binary-size(^axis_bytes),
        mi_bin::binary-size(^mi_bytes), tail::binary>> ->
        mats = for(<<m::16-little <- mats_bin>>, do: m) |> List.to_tuple()

        case reconstruct_cells(
               dx_bin,
               dy_bin,
               dz_bin,
               mi_bin,
               cw,
               mw,
               min_x,
               min_y,
               min_z,
               mats,
               []
             ) do
          {:ok, cells_bin} -> {:ok, n, cells_bin, tail}
          error -> error
        end

      _ ->
        {:error, :invalid_prefab_disk_format}
    end
  end

  defp unpack_cells(_), do: {:error, :invalid_prefab_disk_format}

  defp reconstruct_cells(<<>>, <<>>, <<>>, <<>>, _cw, _mw, _mx, _my, _mz, _mats, acc),
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp reconstruct_cells(dx_bin, dy_bin, dz_bin, mi_bin, cw, mw, mx, my, mz, mats, acc) do
    {dx, dx_rest} = read_uint(dx_bin, cw)
    {dy, dy_rest} = read_uint(dy_bin, cw)
    {dz, dz_rest} = read_uint(dz_bin, cw)
    {mi, mi_rest} = read_uint(mi_bin, mw)

    if mi >= tuple_size(mats) do
      {:error, :invalid_prefab_disk_format}
    else
      mat = elem(mats, mi)

      row =
        <<mx + dx::signed-little-32, my + dy::signed-little-32, mz + dz::signed-little-32,
          mat::16-little>>

      reconstruct_cells(dx_rest, dy_rest, dz_rest, mi_rest, cw, mw, mx, my, mz, mats, [row | acc])
    end
  end

  defp coord_width(span) when span <= 255, do: 1
  defp coord_width(span) when span <= 65_535, do: 2
  defp coord_width(_span), do: 4

  defp pack_uint(v, 1), do: <<v::8>>
  defp pack_uint(v, 2), do: <<v::16-little>>
  defp pack_uint(v, 4), do: <<v::32-little>>

  defp read_uint(<<v::8, rest::binary>>, 1), do: {v, rest}
  defp read_uint(<<v::16-little, rest::binary>>, 2), do: {v, rest}
  defp read_uint(<<v::32-little, rest::binary>>, 4), do: {v, rest}

  defp decompress(compressed) do
    {:ok, :zstd.decompress(compressed) |> IO.iodata_to_binary()}
  rescue
    _ -> {:error, :invalid_prefab_disk_format}
  end
end
