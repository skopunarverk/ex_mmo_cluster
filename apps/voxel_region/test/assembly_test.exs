defmodule VoxelRegion.AssemblyTest do
  @moduledoc "只测试：从玩家预制件的编译结果与已发布属性目录推导装配体几何。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.{Assembly, Damage, Prefab}
  alias VoxelRegion.Prefab.Draft

  @fixtures Path.expand("fixtures/combustion", __DIR__)
  @backpack "14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json"
  @before_density "ea9f1ce556c34a195659d02c2cea9cb280690f7456c32ec5f8281b4d61bd1455.json"
  @stone 11
  @wood 19

  setup_all do
    %{properties: Damage.load(Path.join(@fixtures, @backpack))}
  end

  test "玩家用微格木梁接通两个石子件，按各自尺度和每次引用计量", %{properties: properties} do
    # 左石块在负坐标，右石块隔一米。中间八个微格合计 1/64 m³。
    stone = %{Draft.new() | macro_cells: [{{0, 0, 0}, @stone}]}
    {:ok, id, leaf} = Prefab.compile(Prefab.encode(stone), %{})

    {:ok, design} =
      Draft.edit(Draft.new(), [
        child(id, 1, [-8, 0, 0]),
        child(id, 2, [8, 0, 0]),
        %{"op" => "micro_fill", "min" => [0, 3, 7], "max" => [7, 3, 7], "material" => @wood}
      ])

    {:ok, _, compiled} = Prefab.compile(Prefab.encode(design), %{id => leaf})
    assert {:ok, body} = Assembly.build(compiled, properties)
    assert length(body.cells) == 10
    assert body.mass_kg == 5300 + 750 / 64

    assert Enum.find(body.cells, &(&1.key == {:macro, {-1, 0, 0}})) == %{
             key: {:macro, {-1, 0, 0}},
             material_id: @stone,
             mass_kg: 2650,
             position_m: {-0.5, 0.5, 0.5},
             size_m: 1.0
           }

    assert Enum.find(body.cells, &(&1.key == {:micro, {0, 3, 7}})) == %{
             key: {:micro, {0, 3, 7}},
             material_id: @wood,
             mass_kg: 750 / 512,
             position_m: {1 / 16, 7 / 16, 15 / 16},
             size_m: 1 / 8
           }

    {x, y, z} = body.center_m
    assert_in_delta x, 0.5, 1.0e-12
    assert_in_delta y, 0.5 - 750 / 64 / (5300 + 750 / 64) / 16, 1.0e-12
    assert_in_delta z, 0.5 + 750 / 64 / (5300 + 750 / 64) * 7 / 16, 1.0e-12
  end

  test "折向三个轴的四个实心木块保留三个惯性积与对称性", %{properties: properties} do
    blocks = for p <- [{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {1, 1, -1}], do: {p, @wood}
    assert {:ok, body} = Assembly.build(compiled(blocks, []), properties)
    assert body.mass_kg == 3000
    assert body.center_m == {1.25, 1.0, 0.25}

    # 每轴四块自身惯量合计 500。各轴偏移平方和 3/4、1、3/4，交叉和 1/2、-1/4、-1/2。
    assert body.inertia_kg_m2 ==
             {{1812.5, -375.0, 187.5}, {-375.0, 1625.0, 375.0}, {187.5, 375.0, 1812.5}}
  end

  test "同一立方米石料细分后仍为实心立方体", %{properties: properties} do
    micros = for x <- 0..7, y <- 0..7, z <- 0..7, do: {{x, y, z}, @stone}

    for design <- [compiled([{{0, 0, 0}, @stone}], []), compiled([], micros)] do
      assert {:ok, body} = Assembly.build(design, properties)
      assert body.mass_kg == 2650
      assert body.center_m == {0.5, 0.5, 0.5}
      {{xx, xy, xz}, {xy, yy, yz}, {xz, yz, zz}} = body.inertia_kg_m2
      for diagonal <- [xx, yy, zz], do: assert_in_delta(diagonal, 2650 / 6, 1.0e-9)
      for product <- [xy, xz, yz], do: assert_in_delta(product, 0.0, 1.0e-9)
    end
  end

  test "共棱、共顶点或隔空的部件无法形成单一刚体", %{properties: properties} do
    origin = {{0, 0, 0}, @stone}

    for design <- [
          compiled([origin, {{1, 1, 0}, @wood}], []),
          compiled([origin], [{{8, 8, 0}, @wood}]),
          compiled([origin], [{{9, 0, 0}, @wood}]),
          compiled([], [origin, {{1, 1, 1}, @wood}])
        ] do
      assert {:error, :disconnected} = Assembly.build(design, properties)
    end
  end

  test "拒绝缺失和非正密度，指出具体材料", %{properties: properties} do
    design = compiled([{{0, 0, 0}, @wood}], [])
    old = Damage.load(Path.join(@fixtures, @before_density))
    assert {:error, {:missing_density, @wood}} = Assembly.build(design, old)
    assert {:error, {:missing_density, @wood}} = Assembly.build(design, nil)

    for bad <- [0, -1, "750"] do
      catalog = put_in(properties.materials[@wood]["density_kg_m3"], bad)
      assert {:error, {:missing_density, @wood}} = Assembly.build(design, catalog)
    end
  end

  test "已通过发布支撑检查的面线附件也不能漏算", %{properties: properties} do
    for kind <- [0, 1] do
      part = %{slot: 1, kind: kind, axis: 0, anchor: {0, 0, 0}, size: 1, material: @wood}
      design = %{Draft.new() | cells: [{{0, 0, 0}, @stone}], attachments: [part]}
      {:ok, _, geometry} = Prefab.compile(Prefab.encode(design), %{})
      assert {:error, :unsupported_attachments} = Assembly.build(geometry, properties)
    end
  end

  test "局部点载荷改变质心和横向惯量，沿载荷轴不引入额外惯量", %{properties: properties} do
    {:ok, base} = Assembly.build(compiled([{{0, 0, 0}, @wood}], []), properties)
    assert {:ok, ^base} = Assembly.attach_loads(base, [])

    loads = [
      %{position_m: {1.5, 0.5, 0.5}, mass_kg: 125},
      %{position_m: {3.5, 0.5, 0.5}, mass_kg: 125}
    ]

    assert {:ok, loaded} = Assembly.attach_loads(base, loads)
    assert loaded.mass_kg == 1000
    assert loaded.center_m == {1.0, 0.5, 0.5}
    # 绕横向轴的附加项 750 × 0.5² + 125 × (0.5² + 2.5²) = 1000。
    assert loaded.inertia_kg_m2 == {{125.0, 0, 0}, {0, 1125.0, 0}, {0, 0, 1125.0}}

    assert [
             %{key: {:macro, _}},
             %{key: {:load, 0}, material_id: nil, position_m: {1.5, 0.5, 0.5}, size_m: +0.0},
             %{key: {:load, 1}, material_id: nil, position_m: {3.5, 0.5, 0.5}, size_m: +0.0}
           ] = loaded.cells

    assert {:ok, ^loaded} = Assembly.attach_loads(loaded, [])
    assert {:error, :loads_already_attached} = Assembly.attach_loads(loaded, loads)
  end

  test "点载荷条件不完整时拒绝整批", %{properties: properties} do
    {:ok, base} = Assembly.build(compiled([{{0, 0, 0}, @wood}], []), properties)
    valid = %{position_m: {0, 1, 0}, mass_kg: 60}

    for bad <- [
          %{valid | mass_kg: -5},
          %{valid | mass_kg: 0},
          %{valid | position_m: {0, nil, 0}},
          %{}
        ] do
      assert {:error, :invalid_load} = Assembly.attach_loads(base, [valid, bad])
    end
  end

  test "输入各自可表示但惯量溢出时显式失败", %{properties: properties} do
    {:ok, base} = Assembly.build(compiled([{{0, 0, 0}, @wood}], []), properties)
    load = %{position_m: {1.0e160, 0.0, 0.0}, mass_kg: 1}
    assert {:error, :mass_properties_out_of_range} = Assembly.attach_loads(base, [load])
  end

  defp compiled(macros, micros) do
    draft = %{Draft.new() | macro_cells: macros, cells: micros}
    {:ok, _, geometry} = Prefab.compile(Prefab.encode(draft), %{})
    geometry
  end

  defp child(id, slot, anchor) do
    %{
      "op" => "prefab",
      "slot" => slot,
      "id" => Base.encode16(id),
      "anchor_micro" => anchor,
      "orientation" => 0
    }
  end
end
