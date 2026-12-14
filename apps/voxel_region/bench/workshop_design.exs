Code.require_file("workshop_mechanism.exs", __DIR__)

defmodule VoxelRegion.WorkshopDesign do
  @moduledoc """
  只测试。将工作台提交的宏格、挂点和可选站位编译成局部装配体和有序的术式 IR。
  坐标为 Y 向上的整数米格。版本号由交互层处理，预制件身份仅取决于材料和几何。
  本入口只接纳设计，启动、供能和运行由试验调用方负责。
  """

  alias VoxelRegion.{Assembly, Prefab, Thermal}
  alias VoxelRegion.Magic.{Catalog, CouplingProgram}
  alias VoxelRegion.Prefab.Draft

  @type coord :: {0..15, 0..15, 0..15}
  @type design :: %{
          assembly: Assembly.t(),
          mounts: [{{:macro, coord()}, binary()}],
          prefab_id: binary(),
          passenger: coord() | nil
        }

  defguardp inside(x, y, z) when x in 0..15 and y in 0..15 and z in 0..15

  @doc "接收 Jason 解码的完整设计与服务端目录。任意一项失败则返回错误，不生成部分装配。"
  @spec compile(term(), map() | nil, Catalog.t()) :: {:ok, design() | map()} | {:error, term()}
  def compile(%{"mode" => "mechanism"} = request, properties, catalog),
    do: VoxelRegion.WorkshopMechanism.compile(request, properties, catalog)

  def compile(
        %{"revision" => revision, "cells" => cells, "mounts" => mounts} = request,
        properties,
        %Catalog{} = catalog
      )
      when is_list(cells) and is_list(mounts) and
             (map_size(request) == 3 or
                (map_size(request) == 4 and is_map_key(request, "passenger"))) do
    cond do
      not is_integer(revision) or revision <= 0 ->
        {:error, :invalid_revision}

      cells == [] ->
        {:error, :empty_assembly}

      length(mounts) > catalog.quotas.structures_per_caster ->
        {:error, :structure_quota}

      true ->
        with {:ok, blocks} <- blocks(cells, %{}, false),
             {:ok, passenger, loads} <- passenger(Map.fetch(request, "passenger"), blocks),
             {:ok, programs} <- programs(mounts, blocks, catalog, []),
             draft = %{Draft.new() | macro_cells: Map.to_list(blocks)},
             {:ok, id, compiled} <- Prefab.compile(Prefab.encode(draft), %{}),
             {:ok, base} <- Assembly.build(compiled, properties),
             {:ok, assembly} <- Assembly.attach_loads(base, loads) do
          {:ok, %{assembly: assembly, mounts: programs, prefab_id: id, passenger: passenger}}
        end
    end
  end

  def compile(_, _, _), do: {:error, :invalid_request}

  # 有界坐标加上格位唯一性，将宏格总数限制在 16³。最终排序由 Prefab.encode/1 负责。
  defp blocks([], _, false), do: {:error, :missing_base}
  defp blocks([], occupied, true), do: {:ok, occupied}

  defp blocks([[x, y, z, material] | rest], occupied, base?) when inside(x, y, z) do
    p = {x, y, z}

    cond do
      material not in [19, 11, 25, 27] -> {:error, :invalid_material}
      Map.has_key?(occupied, p) -> {:error, :duplicate_cell}
      true -> blocks(rest, Map.put(occupied, p, material), base? or y == 0)
    end
  end

  defp blocks(_, _, _), do: {:error, :invalid_cell}

  defp passenger(:error, _), do: {:ok, nil, []}

  defp passenger({:ok, [x, y, z]}, blocks) when inside(x, y, z) do
    p = {x, y, z}

    cond do
      not Map.has_key?(blocks, p) ->
        {:error, :empty_passenger_cell}

      Map.has_key?(blocks, {x, y + 1, z}) or Map.has_key?(blocks, {x, y + 2, z}) ->
        {:error, :passenger_blocked}

      true ->
        {:ok, p, [%{position_m: {x + 0.5, y + 1.9, z + 0.5}, mass_kg: 75}]}
    end
  end

  defp passenger(_, _), do: {:error, :invalid_passenger}

  defp programs([], _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp programs([[x, y, z, q, b, radius] | rest], blocks, catalog, acc) when inside(x, y, z) do
    p = {x, y, z}
    key = {:macro, p}

    cond do
      not Map.has_key?(blocks, p) ->
        {:error, :empty_mount}

      List.keymember?(acc, key, 0) ->
        {:error, :duplicate_mount}

      Enum.all?(Thermal.neighbors(p), &Map.has_key?(blocks, &1)) ->
        {:error, :enclosed_mount}

      true ->
        opts = [q_j_kg: q, b_per_s: b, radius_m: radius, energy_j: 300_000, size_mm: 500]

        with {:ok, bytes} <- CouplingProgram.compile(catalog, opts) do
          programs(rest, blocks, catalog, [{key, bytes} | acc])
        end
    end
  end

  defp programs(_, _, _, _), do: {:error, :invalid_mount}
end
