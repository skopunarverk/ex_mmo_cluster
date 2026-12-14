defmodule VoxelRegion.PrefabMechanism do
  @moduledoc "一份编译几何的互斥完备分区。每件保留同一局部原点，独立计算连通、质量和惯量。"
  alias VoxelRegion.Assembly

  @doc "按 id、role、cells 和可选 loads 分区。格键为 {尺度, 坐标}，仅活动件可以承载点质量。"
  def build(compiled, properties, specs) when is_list(specs) do
    with {:ok, cells} <- Assembly.elements(compiled, properties),
         :ok <- partition(specs, cells) do
      lookup = Map.new(cells, &{&1.key, &1})

      Enum.reduce_while(specs, {:ok, %{}}, fn part, {:ok, parts} ->
        with {:ok, base} <- Assembly.from_elements(Enum.map(part.cells, &Map.fetch!(lookup, &1))),
             {:ok, body} <- Assembly.attach_loads(base, Map.get(part, :loads, [])) do
          {:cont, {:ok, Map.put(parts, part.id, %{role: part.role, body: body})}}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  def build(_, _, _), do: {:error, :invalid_part}

  defp partition(specs, cells) do
    cond do
      not Enum.all?(specs, &valid?/1) ->
        {:error, :invalid_part}

      Enum.any?(specs, &(&1.cells == [])) ->
        {:error, :empty_part}

      Enum.uniq_by(specs, & &1.id) != specs ->
        {:error, :duplicate_part}

      not Enum.any?(specs, &(&1.role == :dynamic)) ->
        {:error, :no_dynamic_part}

      true ->
        keys = Enum.flat_map(specs, & &1.cells)
        assigned = MapSet.new(keys)
        actual = MapSet.new(cells, & &1.key)

        cond do
          length(keys) != MapSet.size(assigned) -> {:error, :overlap}
          not MapSet.subset?(assigned, actual) -> {:error, :unknown_cell}
          assigned != actual -> {:error, :unassigned_cell}
          true -> :ok
        end
    end
  end

  defp valid?(%{id: id, role: role, cells: keys} = part)
       when role in [:fixed, :dynamic] and is_list(keys) do
    (is_integer(id) or (is_binary(id) and id != "")) and
      (role == :dynamic or Map.get(part, :loads, []) == [])
  end

  defp valid?(_), do: false
end
