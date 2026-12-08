defmodule VoxelRegion.SkinPageTest do
  @moduledoc "只测试：真实 Pages format3 紧凑 VXP3 写入与旧 format2 map 前向兼容读；无数据库替身。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Voxel.{Payload, SkinField, Skins}
  alias VoxelRegion.World.Pages

  test "base pages admit legacy format2 maps in loader and persist compact VXP3 in format3" do
    unit = {:page, :base, {1, {-2, 0, 1}}}
    author = %Payload{level: 1, region: {-2, 0, 1}, cells: :binary.copy(<<11, 0>>, 287_496),
      records: %{{1, 2, 3} => Skins.uniform(19)}}
    canonical = Payload.admit(author)
    legacy = Payload.persisted(canonical)
    assert is_map(legacy.records) and not is_struct(legacy.records)
    old_row = %{level: 1, region: {-2, 0, 1}, segment: 20, chunk: {0, 0, 0},
      payload: :erlang.term_to_binary(%{format: 1, value: legacy}, compressed: 6)}
    assert Pages.decode(old_row.payload) == legacy
    assert {^unit, loaded} = Pages.unit_value(old_row)
    assert is_struct(loaded.records, SkinField)
    assert Payload.skins(loaded, {1, 2, 3}, 11) == Skins.uniform(19)
    assert Payload.encode(loaded, %{}, 3, 123) == Payload.encode(legacy, %{}, 3, 123)
    new_row = Pages.row(unit, loaded)
    assert <<"VXP3", 3::8, _::binary>> = new_row.payload
    assert {^unit, reloaded} = Pages.unit_value(new_row)
    assert is_struct(reloaded.records, SkinField)
    assert Payload.encode(reloaded, %{}, 3, 123) == Payload.encode(legacy, %{}, 3, 123)
  end
end
