defmodule VoxelRegion.CityBundleStore do
  @moduledoc "有界城市离线包。只读 VXR4 及首笔微格事务，可变页与日志归 World。"
  alias VoxelRegion.FileStore
  alias MmoContracts.Voxel.Codec

  @doc "加载版本、三维边界与微格初态指纹。"
  def open(opts) do
    dir = Keyword.fetch!(opts, :bundle_dir)

    with {:ok, raw} <- File.read(Path.join(dir, "bundle.json")),
         {:ok, %{"version" => hex, "initial_sha256" => hash}} <- Jason.decode(raw),
         {:ok, <<version::64>>} <- Base.decode16(hex, case: :lower),
         {:ok, <<digest::binary-size(32)>>} <- Base.decode16(hash, case: :lower),
         {:ok, scene} <- scene(dir, Keyword.fetch!(opts, :world_id)) do
      {:ok,
       %{
         root: dir,
         content_version: version,
         world_dir: Path.join(Keyword.fetch!(opts, :root), hex),
         digest: digest,
         bounds: Enum.zip(Map.fetch!(scene, "l0_min"), Map.fetch!(scene, "l0_max_exclusive"))
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_city_manifest}
    end
  end

  @doc "读取与区域包配套的 Scene 配置。"
  def scene(dir, id) do
    with {:ok, raw} <- File.read(Path.join(dir, "scene-#{id}.json")), do: Jason.decode(raw)
  end

  @doc "初次开服时验证不可变种子并交给 World 的日志边界一次性提交。"
  def initial_transaction(s) do
    path = Path.join([s.root, FileStore.hex(s.content_version), "initial.vxr"])

    with {:ok, raw} <- File.read(path),
         true <- :crypto.hash(:sha256, raw) == s.digest do
      entries =
        for <<size::32, bytes::binary-size(size) <- raw>> do
          {:ok, %{level: 0, seq: 1, content_version: cv}} = Codec.decode_payload_header(bytes)
          true = cv == s.content_version
          %{seq: 1, payload: bytes}
        end

      if entries != [] and Enum.sum_by(entries, &(4 + byte_size(&1.payload))) == byte_size(raw),
        do: {:ok, %{seq: 1, entries: entries, coarse: []}},
        else: {:error, :invalid_city_seed}
    else
      false -> {:error, :invalid_city_seed}
      error -> error
    end
  end

  @doc "返回离线内容版本。"
  defdelegate content_version(store), to: FileStore
  @doc "返回隔离的可写目录。"
  defdelegate world_dir(store), to: FileStore
  @doc "离线世界没有在线生成计数。"
  defdelegate generated(store), to: FileStore

  @doc "世界外显式为空气，城内缺损一律拒绝。"
  def read(s, level, region) when level in 0..5 do
    if inside?(s, level, region) do
      FileStore.read(s, level, region)
    else
      bytes = VoxelRegion.FlatStore.uniform_air_payload(level, region, s.content_version)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  @doc "仅检查包内文件是否存在，绝不生成。"
  def ensure(s, level, region) when level in 0..5 do
    if inside?(s, level, region), do: FileStore.ensure(s, level, region), else: :ok
  end

  defp inside?(s, level, region) do
    span = Integer.pow(2, level)

    Enum.zip(s.bounds, Tuple.to_list(region))
    |> Enum.all?(fn {{lo, hi}, r} -> r * span < hi and (r + 1) * span > lo end)
  end
end
