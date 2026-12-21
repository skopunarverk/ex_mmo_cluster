defmodule VoxelRegion.ProjectionNative do
  @moduledoc """
  全局系统功能：窗口快照热路径的纯计算 DirtyCpu NIF 边界（不持有状态、不改变内容身份）。

  - `encode_epoch_chunks/1`：从 `EpochChunk` 紧凑正文直接排序并编码为 `PropertyBatch.epochs` 线字节；
  - `project_region_body/7`：从解压后的 L0 region body 直接投影 64 个碰撞 chunk（`16³` / `128³`），
    与 `VoxelRegion.CollisionSource` 纯 Elixir 投影逐字节等价。
  """

  use Rustler, otp_app: :voxel_region, crate: "voxim_projection"

  @doc "校验规范砖流，返回精格计数、粗代理材质及三档合面数。"
  def compile_fine(_bricks, _materials), do: :erlang.nif_error(:nif_not_loaded)

  @doc "将 `{cx, cy, cz, epoch_chunk_data}` 列表直接排序并编码为大端 20 B/条 `PropertyBatch.epochs` 二进制。"
  @spec encode_epoch_chunks([{integer(), integer(), integer(), binary()}]) ::
          {non_neg_integer(), binary()}
  def encode_epoch_chunks(_chunks), do: :erlang.nif_error(:nif_not_loaded)

  @doc "单趟流式遍历 iodata，同步计算 RFC-1321 MD5 前 8 字节小端 u64 与 RFC-1950 zlib 压缩正文；超出 `max_bytes` 显式抛出 `ArgumentError`。"
  @spec zlib_md5_iodata(iodata(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer(), binary()}
  def zlib_md5_iodata(_iodata, _max_bytes), do: :erlang.nif_error(:nif_not_loaded)

  @doc "单趟流式遍历 iodata，以 SIMD zlib-rs level 2（deflate_fast）压缩为 RFC-1950 二进制（无平铺拷贝、无 MD5）；超出 `max_bytes` 显式抛出 `ArgumentError`。"
  @spec zlib_compress_iodata(iodata(), non_neg_integer()) :: binary()
  def zlib_compress_iodata(_iodata, _max_bytes), do: :erlang.nif_error(:nif_not_loaded)

  @doc "对已接纳的规范 `SkinField` CSR 做稀疏增删改并按首次使用序重建贴图池，与 `Payload.terrain_raw/2` 逐字节一致。"
  def patch_skin_field(_old_ext, _rows, _xs, _faces, _masks, _bases, _fmi, _maps, _patches),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc "将解压后的 L0 region body 投影为 64 个 `{dx, dy, dz, n, cells_binary}` 碰撞块。"
  @spec project_region_body(
          non_neg_integer(),
          binary(),
          binary(),
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          {integer(), integer(), integer()}
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer(), 16 | 128, binary()}]
  def project_region_body(
        _version,
        _raw,
        _macro_lut,
        _micro_lut,
        _water_id,
        _water_micro_code,
        _capacity,
        _region
      ),
      do: :erlang.nif_error(:nif_not_loaded)
end
