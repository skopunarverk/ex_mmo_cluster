defmodule VoxelRegion.Vehicle.WorldBridge do
  @moduledoc """
  单次只读的世界宏格采样。每格一立方米，Y 向上，空气编号为零。
  地表来自列顶，外部质量按三维块索引格心；表面高度不参与质量推算。
  快照仅代表给定范围与提交点，不订阅、不写回；世界改变后须重新取样。
  """

  alias VoxelRegion.{Phase, Spatial, World}
  alias VoxelRegion.Magic.MassCoupling

  @chunk Spatial.chunk_size()
  defstruct [:min_y, :seq, tops: %{}, chunks: %{}, mass_kg: 0.0, max_density: 0.0]

  @type coord :: {integer(), integer(), integer()}
  @type surface :: {float(), :solid | :water | :chasm, number()}
  @type t :: %__MODULE__{
          min_y: float(),
          seq: non_neg_integer() | nil,
          tops: %{{integer(), integer()} => surface()},
          chunks: %{coord() => [MassCoupling.element()]},
          mass_kg: float(),
          max_density: number()
        }

  @doc "接纳完整的宏格采样。空列以 min_y（默认 −64 米）作碰撞底面，没有外部质量。"
  @spec from_voxels(%{coord() => non_neg_integer()}, map(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_voxels(voxels, properties, opts \\ []) when is_map(voxels) do
    initial = %__MODULE__{min_y: Keyword.get(opts, :min_y, -64.0) * 1.0}

    Enum.reduce_while(voxels, {:ok, initial}, fn
      {_, 0}, acc ->
        {:cont, acc}

      {{x, y, z} = p, id}, {:ok, bridge} when is_integer(x) and is_integer(y) and is_integer(z) ->
        case properties[:materials][id]["density_kg_m3"] do
          rho when is_number(rho) and rho > 0 ->
            {:cont, {:ok, add(bridge, p, id, rho)}}

          _ ->
            {:halt, {:error, {:missing_density, id}}}
        end

      _, _ ->
        {:halt, {:error, :invalid_voxel}}
    end)
  end

  defp add(b, {x, y, z}, id, rho) do
    top = {y + 1.0, if(Phase.liquid?(id), do: :water, else: :solid), rho}
    tops = Map.update(b.tops, {x, z}, top, &max(&1, top))

    key =
      {Integer.floor_div(x, @chunk), Integer.floor_div(y, @chunk), Integer.floor_div(z, @chunk)}

    element = %{
      body: :world,
      position_m: {x + 0.5, y + 0.5, z + 0.5},
      velocity_m_s: {0.0, 0.0, 0.0},
      mass_kg: rho * 1.0
    }

    chunks = Map.update(b.chunks, key, [element], &[element | &1])

    %{
      b
      | tops: tops,
        chunks: chunks,
        mass_kg: b.mass_kg + rho,
        max_density: max(b.max_density, rho)
    }
  end

  @doc """
  用 World.material_snapshot/3 一次读取半开宏格盒 {{x0,y0,z0},{x1,y1,z1}}。
  保留 seq，拒绝目录不符和细化占用。液体按整格采样，不读取热或液位模拟。
  """
  @spec from_world(GenServer.server(), map(), {coord(), coord()}, keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_world(world, properties, bounds, opts \\ [])

  def from_world(world, properties, {{x0, y0, z0}, {x1, y1, z1}}, opts)
      when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
             is_integer(y1) and is_integer(z1) and x0 < x1 and y0 < y1 and z0 < z1 do
    cells = for x <- x0..(x1 - 1), y <- y0..(y1 - 1), z <- z0..(z1 - 1), do: {x, y, z}

    with %{seq: seq, catalog: digest, probe_occupancy: rows} <-
           World.material_snapshot(world, [], cells) do
      cond do
        digest != nil and
            (not is_binary(properties[:digest]) or
               digest != Base.encode16(properties.digest, case: :lower)) ->
          {:error, :catalog_mismatch}

        Enum.any?(rows, & &1.refined) ->
          {:error, :unsupported_refined_cells}

        true ->
          voxels = Map.new(rows, &{List.to_tuple(&1.cell), &1.material})

          with {:ok, b} <- from_voxels(voxels, properties, Keyword.put_new(opts, :min_y, y0)) do
            {:ok, %{b | seq: seq}}
          end
      end
    end
  end

  def from_world(_, _, _, _), do: {:error, :invalid_bounds}

  @doc "按所在列接地，以中心差分求世界梯度并投影到车头和右舷。"
  @spec terrain_at(t(), number(), number(), number()) ::
          {float(), float(), float(), atom(), number()}
  def terrain_at(b, px, pz, yaw) do
    x = floor(px)
    z = floor(pz)
    {h, kind, rho} = top(b, x, z)
    dx = (elem(top(b, x + 1, z), 0) - elem(top(b, x - 1, z), 0)) / 2
    dz = (elem(top(b, x, z + 1), 0) - elem(top(b, x, z - 1), 0)) / 2
    c = :math.cos(yaw)
    s = :math.sin(yaw)
    {h, :math.atan(dx * c + dz * s), -:math.atan(dz * c - dx * s), kind, rho}
  end

  defp top(b, x, z), do: Map.get(b.tops, {x, z}, {b.min_y, :chasm, 0.0})

  @doc "从三维块中取闭球内的唯一宏格质量微元，每个格心仅属于一个块。"
  @spec mass_elements_in_sphere(t(), MassCoupling.vec3(), number()) :: [MassCoupling.element()]
  def mass_elements_in_sphere(b, {x, y, z}, r) when r >= 0 do
    r2 = r * r

    for i <- blocks(x, r),
        j <- blocks(y, r),
        k <- blocks(z, r),
        %{position_m: {mx, my, mz}} = e <- Map.get(b.chunks, {i, j, k}, []),
        (x - mx) * (x - mx) + (y - my) * (y - my) + (z - mz) * (z - mz) <= r2,
        do: e
  end

  defp blocks(x, r), do: floor((x - r) / @chunk)..floor((x + r) / @chunk)

  @doc "直接取主线质量耦合对载具的净载荷、势、耗散功率和解除储备。反作用归静止世界。"
  @spec sample_repulsor_corner(t(), map(), MassCoupling.vec3()) ::
          {MassCoupling.vec3(), MassCoupling.vec3(), float(), float(), float()}
  def sample_repulsor_corner(b, corner, com_world_m) do
    elements = mass_elements_in_sphere(b, corner.position_m, corner.radius_m)
    result = MassCoupling.sample(Map.put(corner, :body, :vehicle), elements, com_world_m)
    load = result.loads.vehicle
    {load.force_n, load.torque_nm, result.potential_j, result.heat_w, result.release_reserve_j}
  end
end
