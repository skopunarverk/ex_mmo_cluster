defmodule VoxelRegion.Assembly do
  @moduledoc """
  全局系统功能：用编译后的预制件和本次接纳的物性目录求装配体局部质量特性。

  实体格按均匀实心立方体计。格键使用各自尺度的整数坐标，格心与质心都用定义局部的米坐标，
  Y 向上。六面连通仅表示存在几何连接，接头能承受的力需另行判断。换材、改变几何或密度后重新构建。
  """

  alias VoxelRegion.{Damage, Prefab, Spatial, Thermal}

  @enforce_keys [:cells, :mass_kg, :center_m, :inertia_kg_m2]
  defstruct @enforce_keys

  @type vec3 :: {number(), number(), number()}
  @type cell :: %{
          key: {:macro | :micro, {integer(), integer(), integer()}} | {:load, non_neg_integer()},
          material_id: pos_integer() | nil,
          position_m: vec3(),
          size_m: number(),
          mass_kg: number()
        }
  @type t :: %__MODULE__{
          cells: [cell()],
          mass_kg: number(),
          center_m: vec3(),
          inertia_kg_m2: {vec3(), vec3(), vec3()}
        }

  @doc """
  接收 `Prefab.compile/2` 成功返回的几何与 `Damage.load/1` 的目录。子件变换与占用冲突由预制件编译负责。
  面线附件缺少统一的实体截面和采样约定，含这些槽的预制件整体拒绝。
  """
  @spec build(map(), map() | nil) :: {:ok, t()} | {:error, atom() | {:missing_density, integer()}}
  def build(compiled, properties) do
    with {:ok, cells} <- elements(compiled, properties), do: from_elements(cells)
  end

  @doc "展开编译几何，按目录密度生成分区前的全部实心格。"
  def elements(%{summary: %{attachment_slots: n}}, _) when n > 0,
    do: {:error, :unsupported_attachments}

  def elements(compiled, properties) do
    with {:ok, densities} <- densities(compiled.material_counts, properties),
         do: {:ok, volume_cells(compiled, densities)}
  end

  @doc "将 elements/2 返回的无重复实体格子集作为一个面连通刚体积分。"
  def from_elements(cells) do
    with :ok <- connected(cells), do: integrate(cells)
  end

  @doc """
  以原始装配体为基准一次附加全部点载荷。位置用定义局部米坐标，质量为正，载荷编号从零起。
  点载荷参与质量采样和惯量计算，不能作为新的安装位。空列表保留输入，更换载荷须传原始装配体。
  """
  @spec attach_loads(t(), [%{position_m: vec3(), mass_kg: number()}]) ::
          {:ok, t()}
          | {:error, :invalid_load | :loads_already_attached | :mass_properties_out_of_range}
  def attach_loads(%__MODULE__{} = base, []), do: {:ok, base}

  def attach_loads(%__MODULE__{cells: cells}, loads) do
    cond do
      not is_list(loads) or not Enum.all?(loads, &valid_load?/1) ->
        {:error, :invalid_load}

      Enum.any?(cells, &match?(%{key: {:load, _}}, &1)) ->
        {:error, :loads_already_attached}

      true ->
        points =
          Enum.with_index(loads, fn p, index ->
            %{
              key: {:load, index},
              material_id: nil,
              position_m: p.position_m,
              size_m: 0.0,
              mass_kg: p.mass_kg
            }
          end)

        integrate(cells ++ points)
    end
  end

  defp valid_load?(%{position_m: {x, y, z}, mass_kg: mass}),
    do: is_number(x) and is_number(y) and is_number(z) and is_number(mass) and mass > 0

  defp valid_load?(_), do: false

  # 目录允许不发布密度。只检查本件用到的材料，多项缺失时报告最小材料编号。
  defp densities(counts, properties) do
    ids = Map.merge(counts.macro, counts.micro) |> Map.keys() |> Enum.sort()

    Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, acc} ->
      case properties[:materials][id]["density_kg_m3"] do
        density when is_number(density) and density > 0 ->
          {:cont, {:ok, Map.put(acc, id, density)}}

        _ ->
          {:halt, {:error, {:missing_density, id}}}
      end
    end)
  end

  defp volume_cells(compiled, densities) do
    layers = [
      {:macro, 1.0, Damage.volume(0), Prefab.macro_footprint(compiled, {0, 0, 0}, 0)},
      {:micro, 1 / Spatial.micro_resolution(), Damage.volume(1),
       Prefab.footprint(compiled, {0, 0, 0}, 0)}
    ]

    for {kind, size, volume, cells} <- layers, {{x, y, z} = coord, id} <- cells do
      %{
        key: {kind, coord},
        material_id: id,
        position_m: {(x + 0.5) * size, (y + 0.5) * size, (z + 0.5) * size},
        size_m: size,
        mass_kg: Map.fetch!(densities, id) * volume
      }
    end
  end

  @doc "在接纳格分区时先验面连通，无需物性目录。"
  def connected([]), do: {:error, :empty_assembly}

  def connected([first | _] = cells) do
    keys = MapSet.new(cells, & &1.key)

    # 同尺度按六邻格直接走。跨尺度只从微格一侧找面邻并双向登记，整宏格无需拆成微格。
    seams =
      for %{key: {:micro, p} = micro} <- cells,
          near <- Thermal.neighbors(p),
          macro = {:macro, elem(Prefab.macro_slot(near), 0)},
          MapSet.member?(keys, macro),
          reduce: %{} do
        edges ->
          edges
          |> Map.update(macro, [micro], &[micro | &1])
          |> Map.update(micro, [macro], &[macro | &1])
      end

    visit([first.key], MapSet.delete(keys, first.key), seams)
  end

  defp visit([], pending, _) do
    if MapSet.size(pending) == 0, do: :ok, else: {:error, :disconnected}
  end

  defp visit([{kind, coord} = key | rest], pending, seams) do
    adjacent = for near <- Thermal.neighbors(coord), do: {kind, near}

    neighbors = adjacent ++ Map.get(seams, key, [])

    {stack, pending} =
      Enum.reduce(neighbors, {rest, pending}, fn near, {stack, left} = acc ->
        if MapSet.member?(left, near), do: {[near | stack], MapSet.delete(left, near)}, else: acc
      end)

    visit(stack, pending, seams)
  end

  # 先在第一格附近累加一阶矩，减少定义原点远离实体时的精度损失。
  defp integrate([first | _] = cells) do
    {ox, oy, oz} = first.position_m

    {mass, sx, sy, sz} =
      Enum.reduce(cells, {0.0, 0.0, 0.0, 0.0}, fn cell, {sum, sx, sy, sz} ->
        {x, y, z} = cell.position_m
        m = cell.mass_kg
        {sum + m, sx + m * (x - ox), sy + m * (y - oy), sz + m * (z - oz)}
      end)

    center = {ox + sx / mass, oy + sy / mass, oz + sz / mass}

    {:ok,
     %__MODULE__{
       cells: cells,
       mass_kg: mass,
       center_m: center,
       inertia_kg_m2: inertia(cells, center)
     }}
  rescue
    # 各输入均有限时，质量矩和距离平方仍可能超出浮点范围。
    ArithmeticError -> {:error, :mass_properties_out_of_range}
  end

  # 均匀立方体绕自身中心的每轴惯量为 m·a²/6，点载荷边长为零。平行轴项按完整对称矩阵累加。
  defp inertia(cells, {cx, cy, cz}) do
    {xx, yy, zz, xy, xz, yz} =
      Enum.reduce(cells, {0.0, 0.0, 0.0, 0.0, 0.0, 0.0}, fn cell, {xx, yy, zz, xy, xz, yz} ->
        {x, y, z} = cell.position_m
        {dx, dy, dz} = {x - cx, y - cy, z - cz}
        m = cell.mass_kg
        own = m * cell.size_m * cell.size_m / 6

        {xx + own + m * (dy * dy + dz * dz), yy + own + m * (dx * dx + dz * dz),
         zz + own + m * (dx * dx + dy * dy), xy - m * dx * dy, xz - m * dx * dz, yz - m * dy * dz}
      end)

    {{xx, xy, xz}, {xy, yy, yz}, {xz, yz, zz}}
  end
end
