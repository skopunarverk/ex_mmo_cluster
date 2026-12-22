defmodule VoxelRegion.World.PassageGeometryTest do
  @moduledoc """
  只测试：用独立的小型占用和页状态验证热步通路采样。通过正式 Canonical 读取微格、宏格和基底，
  基底使用空页或缺页夹具。不启动 World 或网络，不覆盖路径选择和材料结算。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.Skins
  alias VoxelRegion.{Protection, RefinedSlots}
  alias VoxelRegion.World.{DecodedCache, PassageGeometry}

  defmodule MissingSource do
    @moduledoc "只测试：L0 驻留，源基底不可用。"
    @doc "返回源契约约定的缺失错误。"
    def read(_, 0, _), do: {:error, :missing}
  end

  @macro_row %{granularity: 0, micro: {-8, -16, 24}}
  @micro_row %{granularity: 1, micro: {-1, -9, 31}}

  defp state do
    %{
      resident: :all,
      protection: Protection.new(),
      thermal: %{config: %{}},
      instances: %{},
      refined: %{},
      overlay: %{},
      epochs: %{},
      macro_owners: %{},
      liquid_units: %{},
      material_units_per_micro: 1,
      properties: %{materials: %{7 => %{"loose_threshold_units" => 256}}},
      region_bases: %{},
      decoded: %{},
      decoded_lru: DecodedCache.new(),
      source: VoxelRegion.TestSupport.Source,
      source_state: %{observer: self()}
    }
  end

  test "负坐标微格按槽判定，稀疏孔不能通过整个宏格" do
    cell = {-1, -2, 3}
    slots = RefinedSlots.new(%{511 => {7, {19, 5}}})
    s = %{state() | refined: %{cell => slots}}

    assert PassageGeometry.origin(@macro_row) == cell
    assert PassageGeometry.origin(@micro_row) == {-1, -9, 31}
    assert {:wall, ^s} = PassageGeometry.sample(cell, @macro_row, s)
    assert {:open, ^s} = PassageGeometry.sample({-2, -9, 31}, @micro_row, s)

    assert {{:solid, target}, ^s} = PassageGeometry.sample({-1, -9, 31}, @micro_row, s)
    assert target == Map.merge(@micro_row, %{material: 7, incarnation: 19, owner: {19, 5}})
  end

  test "半格的下四层有料，上四层可通，整格端点要求满量" do
    cell = {-1, -2, 3}
    s = %{state() | overlay: %{{0, cell} => {7, Skins.uniform(7)}}, liquid_units: %{cell => 256}}

    assert {:wall, ^s} = PassageGeometry.sample(cell, @macro_row, s)
    assert {:open, ^s} = PassageGeometry.sample({-1, -12, 31}, @micro_row, s)
    assert {{:solid, target}, ^s} = PassageGeometry.sample({-1, -13, 31}, @micro_row, s)
    assert target == Map.merge(@macro_row, %{material: 7, incarnation: 0, owner: {0, 0}})

    # 向上取整虽已覆盖顶层，宏格仍以数量为准。
    nearly = %{s | liquid_units: %{cell => 511}}
    assert {:wall, ^nearly} = PassageGeometry.sample(cell, @macro_row, nearly)

    full = %{s | liquid_units: %{cell => 512}}
    assert {{:solid, ^target}, ^full} = PassageGeometry.sample(cell, @macro_row, full)
  end

  test "跨持有者和跨气候区均拒绝，不拿区外空气或实体抵墙" do
    region = %{holder: :reserved, min: {0, 3}, max: {0, 3}}
    zone = %{"min" => [-1, 4], "max" => [-1, 4], "ambient_kelvin" => 280}

    s = %{
      state()
      | protection: Protection.apply(Protection.new(), %{{1, 0} => region}),
        thermal: %{config: %{"climate_zones" => [zone]}},
        overlay: %{
          {0, {0, -2, 3}} => {0, Skins.uniform(0)},
          {0, {-1, -2, 4}} => {7, Skins.uniform(7)}
        }
    }

    assert {:unknown, ^s} = PassageGeometry.sample({0, -9, 31}, @micro_row, s)
    assert {:unknown, ^s} = PassageGeometry.sample({-1, -2, 4}, @macro_row, s)
  end

  test "冷页不读源，驻留页读不到基底仍未知，成功时返回解码缓存" do
    point = {0, -2, 3}
    key = {0, {0, -1, 0}}
    cold = %{state() | resident: MapSet.new([{0, {-1, -1, 0}}])}
    assert {:unknown, ^cold} = PassageGeometry.sample(point, @macro_row, cold)

    missing = %{state() | source: MissingSource}
    assert {:unknown, after_miss} = PassageGeometry.sample(point, @macro_row, missing)
    assert after_miss.decoded_lru.misses == 1

    assert {:open, warm} = PassageGeometry.sample(point, @macro_row, state())
    assert Map.has_key?(warm.decoded, key)
    assert {:open, hit} = PassageGeometry.sample(point, @macro_row, warm)
    assert hit.decoded_lru.hits == 1
  end
end
