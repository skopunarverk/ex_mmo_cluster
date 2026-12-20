defmodule VoxelRegion.LiquidAdoptionSignatureTest do
  @moduledoc "只测试：合法不可变地形的纯 owner 回调；26 邻区不应使派生备忘常驻展开 ring 或大父二进制。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.World.{Cache, Liquids, Payloads}
  alias MmoContracts.Voxel.{Payload, Skins}
  alias VoxelRegion.TestSupport.BinaryRetention

  # 26 邻区共享同一个大父 binary 的切片；备忘若是其切片，就会把约 575 KB 父对象拖进 World 常驻。
  defp dry_state do
    bytes = 66 * 66 * 66 * 2
    parent = :binary.copy(<<0>>, bytes * 2)
    cells = binary_part(parent, 0, bytes)
    bases = for x <- -1..1, y <- -1..1, z <- -1..1, into: %{},
      do: {{0, {x,y,z}}, %Payload{level: 0, region: {x,y,z}, cells: cells}}
    %{region_bases: bases, overlay_regions: %{}, overlay: %{}, decoded: %{}, cache: Cache.new(0), snapshots: MapSet.new(Map.keys(bases)),
      liquid_bounds: {{-1,-1,-1},{65,65,65}}, liquid_units: %{}, liquid_adopted: %{}}
  end

  test "26个邻区的干地形检查只保留固定内容指纹" do
    state = dry_state()
    assert {:ok, _, overrides, _} = Payloads.terrain_materials(state, 0, {0,0,0})
    assert map_size(overrides) == 0
    checked = Liquids.adopt_liquid_sources(state, {0,0,0})
    memo = Map.fetch!(checked.liquid_adopted, {0,0,0})
    IO.inspect(%{ring_entries: map_size(overrides), memo_words: :erts_debug.flat_size(memo)},
      label: "LIQUID_ADOPTION_MEMO")
    assert is_binary(memo)
    assert byte_size(memo) == 32
    # 不依赖 :binary.referenced_byte_size（OTP 27.2.4 对 <= 64 字节恒返回 8 倍）：备忘不得拖住材料平面父对象。
    assert BinaryRetention.max_retained_bytes(fn ->
             Map.fetch!(Liquids.adopt_liquid_sources(dry_state(), {0,0,0}).liquid_adopted, {0,0,0})
           end) <= 32
    assert Liquids.adopt_liquid_sources(checked, {0,0,0}).liquid_adopted == checked.liquid_adopted
    # 已有合法数量的液体只改变地形身份，不需重复提交；内容变更不能复用旧干区指纹。
    water = {0,0,0}
    changed = %{checked | overlay: %{{0, water} => {21, Skins.uniform(21)}},
      overlay_regions: %{{0, {0,0,0}} => MapSet.new([water])}, liquid_units: %{water => 2_097_152}}
    next = Liquids.adopt_liquid_sources(changed, {0,0,0})
    refute next.liquid_adopted[{0,0,0}] == memo
    assert byte_size(next.liquid_adopted[{0,0,0}]) == 32
    assert next.liquid_units == changed.liquid_units

    # 基线含水但被非液体 overlay 遮盖时指纹记录遮盖关系；遮盖移除后指纹变化，不得误复旧干区备忘。
    wet_cells = :binary.copy(<<21, 0>>, 1) <> :binary.copy(<<0, 0>>, 66 * 66 * 66 - 1)
    wet_base = %{dry_state() | region_bases: Map.put(dry_state().region_bases, {0, {0, 0, 0}}, %Payload{level: 0, region: {0, 0, 0}, cells: wet_cells})}
    masked_cell = {-1, -1, -1}
    masked = %{wet_base | overlay: %{{0, masked_cell} => {11, Skins.uniform(11)}},
      overlay_regions: %{{0, {0, 0, 0}} => MapSet.new([masked_cell])}}
    checked_masked = Liquids.adopt_liquid_sources(masked, {0, 0, 0})
    assert byte_size(checked_masked.liquid_adopted[{0, 0, 0}]) == 32
    assert checked_masked.liquid_units == %{}
    # 改写为另一非液体遮盖（12）也反映在遮盖指纹中，防止错把旧遮盖当当前地形。
    remasked = %{checked_masked | overlay: %{{0, masked_cell} => {12, Skins.uniform(12)}}}
    checked_remasked = Liquids.adopt_liquid_sources(remasked, {0, 0, 0})
    refute checked_remasked.liquid_adopted[{0, 0, 0}] == checked_masked.liquid_adopted[{0, 0, 0}]

    # 基线含水（local_A = {0,0,0} -> world {-1,-1,-1}）且邻区 region_base 在 ring 放水（world {64,1,1} -> local_B = {65,2,2}）时，
    # 非液体 overlay 覆盖 local_B 必须压制邻区 ring 水，不得误留 ring 水候选导致误接纳或错误指纹。
    nb_water_cells =
      for z <- 0..65, y <- 0..65, x <- 0..65, into: <<>> do
        if {x, y, z} == {1, 2, 2}, do: <<21, 0>>, else: <<0, 0>>
      end

    ring_masked =
      %{
        masked
        | region_bases:
            Map.put(
              masked.region_bases,
              {0, {1, 0, 0}},
              %Payload{level: 0, region: {1, 0, 0}, cells: nb_water_cells}
            ),
          overlay:
            Map.put(masked.overlay, {0, {64, 1, 1}}, {11, Skins.uniform(11)}),
          overlay_regions:
            Map.update!(masked.overlay_regions, {0, {0, 0, 0}}, &MapSet.put(&1, {64, 1, 1})),
          liquid_bounds: {{-2, -2, -2}, {66, 66, 66}}
      }
      |> Map.put(:resident, MapSet.new([{0, {0, 0, 0}}]))

    # 验证非液体 overlay 遮盖 ring 水后，{64,1,1} 不会被视为待接纳水源（不触发粗层缺页挂闸，直接判定为干区并写指纹）。
    checked_ring_masked = Liquids.adopt_liquid_sources(ring_masked, {0, 0, 0})
    assert is_map(checked_ring_masked)
    assert byte_size(checked_ring_masked.liquid_adopted[{0, 0, 0}]) == 32
    assert checked_ring_masked.liquid_units == %{}
  end
end
