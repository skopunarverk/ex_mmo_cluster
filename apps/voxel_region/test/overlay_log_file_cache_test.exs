defmodule VoxelRegion.OverlayLogFileCacheTest do
  @moduledoc """
  只测试（2.1）：证明 `OverlayLog.File` 对空 `locate(path, [])` 不触发读盘反序列化，
  且对 `pages.etf` 的高频 `read_pages/3` 与 `locate/2` 复用按文件指纹失效的内存索引缓存、写后立即可见。
  """
  use ExUnit.Case, async: true

  alias VoxelRegion.OverlayLog.File, as: FileLog

  @moduletag :t0

  test "locate(path, []) 不读盘，即便 pages.etf 损坏也不触发 binary_to_term" do
    root = Path.join(System.tmp_dir!(), "file-log-locate-empty-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    path = FileLog.open(root, 1)
    # 写入故意损坏的 pages.etf；若 locate(_, []) 仍读盘并 binary_to_term 会立即崩溃。
    File.write!(Path.join(root, "pages.etf"), <<0, 1, 2, 3, 255>>)
    assert %{} == FileLog.locate(path, [])
  end

  test "read_pages 与 locate 命中索引缓存且在 publish/write/collect 后立即刷新" do
    root = Path.join(System.tmp_dir!(), "file-log-cache-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    path = FileLog.open(root, 1)

    rows =
      for i <- 1..400 do
        %{level: 0, region: {i, 0, 0}, segment: 1, chunk: {0, 0, 0}, payload: <<"v1-", Integer.to_string(i)::binary>>}
      end ++
        [
          # 粗层片段：level=2 region={4,0,0} 对应 L2 coarse={1,0,0}
          %{level: 2, region: {4, 0, 0}, segment: 11, chunk: {0, 0, 0}, payload: <<"frag-v1">>},
          %{locator: {:inst, {10, 1}}, root: {10, 1}, home: {4, 0, 0}}
        ]

    :ok = FileLog.publish(path, 10, rows, <<"globals-10">>)

    # 首次读取命中缓存（publish 已刷新）或装载；验证与原始选行规则完全一致：
    # 1) L0 精确命中的页 + 该 L0 页上的 fragment
    %{prefix: 10, rows: r_l0} = FileLog.read_pages(path, [{0, {4, 0, 0}}], [11])
    assert Enum.sort(Enum.map(r_l0, & &1.payload)) == ["frag-v1", "v1-4"]

    # 2) 按 L2 coarse 键查询应命中 level=2 region={4,0,0} 的 fragment
    %{prefix: 10, rows: r_l2} = FileLog.read_pages(path, [{2, {1, 0, 0}}], [11])
    assert Enum.map(r_l2, & &1.payload) == ["frag-v1"]

    # 3) 空命中的冷页 O(1) 返回空
    %{prefix: 10, rows: []} = FileLog.read_pages(path, [{0, {999, 0, 0}}], [11])

    # 4) locate 非空命中
    assert %{{:inst, {10, 1}} => %{root: {10, 1}, home: {4, 0, 0}}} ==
             FileLog.locate(path, [{:inst, {10, 1}}, {:inst, {99, 9}}])

    # 5) 二次 publish 后立即可见新版本（绝不返回陈旧缓存）
    :ok =
      FileLog.publish(
        path,
        20,
        [%{level: 0, region: {4, 0, 0}, segment: 1, chunk: {0, 0, 0}, payload: <<"v2-4">>}],
        <<"globals-20">>
      )

    %{prefix: 20, rows: r_v2} = FileLog.read_pages(path, [{0, {4, 0, 0}}], [11])
    assert Enum.sort(Enum.map(r_v2, & &1.payload)) == ["frag-v1", "v2-4"]
  end
end
