defmodule VoxelRegion.CityBundleStoreTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.{CityBundleStore, FileStore}
  alias MmoContracts.Voxel.Payload

  @tag :tmp_dir
  test "城内缺失显式失败，边界外为空气，拒绝错位文件", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    root = Path.join(dir, "state")
    path = FileStore.path(dir, 1, 0, {0, 0, 0})
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      Path.join(dir, "bundle.json"),
      Jason.encode!(%{version: FileStore.hex(1), initial_sha256: String.duplicate("0", 64)})
    )

    File.write!(
      Path.join(dir, "scene-city.json"),
      Jason.encode!(%{l0_min: [0, 0, 0], l0_max_exclusive: [1, 1, 1]})
    )

    assert {:ok, s} = CityBundleStore.open(root: root, bundle_dir: dir, world_id: "city")
    assert {:error, :missing} = CityBundleStore.read(s, 0, {0, 0, 0})
    assert {:ok, air, _} = CityBundleStore.read(s, 0, {0, -1, 0})
    assert {:ok, %{region: {0, -1, 0}}} = Payload.decode(air)
    File.write!(path, air)
    assert {:error, :missing} = CityBundleStore.read(s, 0, {0, 0, 0})
    assert {:error, _} = CityBundleStore.initial_transaction(s)
  end
end
