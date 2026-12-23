defmodule VoxelRegion.World.Meteor do
  @moduledoc "世界源陨石的发射规格与命中写集。时间、碰撞和提交分别沿用 Projectiles、Structures 与 Edits。"
  require Logger
  alias VoxelRegion.{Access, ShardBounds}
  alias VoxelRegion.Magic.{Momentum, Semblance}
  alias VoxelRegion.World.{Canonical, Edits, HeatCommit, MagicAdmission, Projectiles, Structures}

  @max_cells 512

  @doc "在装页前一次性构造有界球弹。按格心闭球包围盒预算，独立于落点的小数部分。"
  def prepare(%{thermal: nil}, _), do: {:error, :thermal_disabled}

  def prepare(
        state,
        %{origin: o, velocity: v, radius_m: r, crater_radius_m: crater, max_crater_cells: limit} = spec
      ) do
    mass = Map.get(spec, :mass_g, 1000)
    heat = Map.get(spec, :impact_heat_j, 0)
    massless = Map.get(spec, :massless, false)
    principal = Map.get(spec, :principal, :system)

    cond do
      not (vector?(o, 2_147_483_647) and vector?(v, 10_000) and is_number(r) and r > 0 and r <= 4 and
             is_number(crater) and crater > 0 and is_number(mass) and mass > 0 and mass <= 1.0e9 and
             is_number(heat) and heat >= 0 and heat <= 1.0e12 and is_boolean(massless) and
             principal?(principal) and Edits.valid_edit_coord?(Semblance.macro(o))) ->
        {:error, :invalid_meteor}

      limit not in 1..@max_cells or crater > 4 or crater_bound(crater) > limit ->
        {:error, :crater_budget}

      not ShardBounds.owns_cell?(state.shard_bounds, Semblance.macro(o)) ->
        {:error, :outside_shard}

      true ->
        # 系统发射也按野外重击授权，不能借内部主体绕开保护区。
        owner = if principal == :system, do: {:mob, 0}, else: principal

        {:ok,
         %{
           origin: o,
           velocity: v,
           radius_m: r,
           mass_g: mass,
           massless: massless,
           heat_mj: round(heat * 1000),
           kinetic_mj: Momentum.structure_contact_load_mj(mass, v),
           meteor: %{radius: crater, principal: owner}
         }}
    end
  end

  def prepare(_, _), do: {:error, :invalid_meteor}

  # 格心在闭球内的单位立方体互不重叠，均落在外扩半个体对角线的球内。
  defp crater_bound(r),
    do: min(Integer.pow(floor(2 * r) + 1, 3), floor(4 * :math.pi() * (r + :math.sqrt(3) / 2) ** 3 / 3))

  defp vector?({x, y, z}, bound), do: Enum.all?([x, y, z], &(is_number(&1) and abs(&1) <= bound))
  defp vector?(_, _), do: false
  defp principal?(:system), do: true
  defp principal?({kind, id}), do: kind in [:mob, :character, :genesis] and is_integer(id)
  defp principal?({:character, id, guild}), do: is_integer(id) and (is_integer(guild) or is_nil(guild))

  defp principal?({:character, id, guild, permissions}),
    do: principal?({:character, id, guild}) and (is_list(permissions) or is_struct(permissions, MapSet))

  defp principal?(_), do: false

  @doc "预热完成后才以本次提交序号创建飞行体。"
  def launch(state, launch) do
    id = {state.seq + 1, 0}

    case MagicAdmission.world_flight_slot(state) do
      :ok ->
        {state, entry} = Structures.launch_meteor(state, id, launch)
        record = Structures.record(entry.body, entry.wire, 1)
        next = HeatCommit.thermal_commit(state, [], %{structures: %{id => record}})
        {:reply, {:ok, id}, Projectiles.wake(next)}

      error ->
        {:reply, error, state}
    end
  end

  @doc "预先构造终态但不发布；完整批次失败只提交终态，绝不重试部分写集。"
  def impact(state, id, point, %{radius: r, principal: owner}, extra) do
    cells = sphere(point, r)

    result =
      with true <-
             Enum.all?(cells, &ShardBounds.owns_cell?(state.shard_bounds, &1)) or {:error, :outside_shard},
           :ok <- Access.authorize_cells(owner, state.protection, cells, :wild_impact),
           true <- Enum.all?(cells, &(not is_map_key(state.refined, &1))) or {:error, :refined_cell},
           :ok <- Edits.guard_damage(state, Enum.map(cells, &{&1, 0}), owner),
           {:ok, edits, state} <- solid_edits(state, cells) do
        case edits do
          [] ->
            {:ok, HeatCommit.thermal_commit(state, [], extra)}

          _ ->
            Edits.apply_batch(state, owner, edits, false, Map.put(extra, :guarded_cells, MapSet.new(cells)))
        end
      end

    case result do
      {:ok, next} ->
        Logger.info("voxel_meteor_impact sid=#{inspect(id)} seq=#{next.seq} point=#{inspect(point)}")
        next

      {:error, reason} ->
        Logger.warning(
          "voxel_meteor_rejected sid=#{inspect(id)} point=#{inspect(point)} reason=#{inspect(reason)}"
        )

        HeatCommit.thermal_commit(state, [], extra)
    end
  end

  defp sphere({x, y, z}, r) do
    range = fn p -> ceil(p - r - 0.5)..floor(p + r - 0.5)//1 end

    for i <- range.(x),
        j <- range.(y),
        k <- range.(z),
        (i + 0.5 - x) ** 2 + (j + 0.5 - y) ** 2 + (k + 0.5 - z) ** 2 <= r * r,
        do: {i, j, k}
  end

  defp solid_edits(state, cells) do
    Enum.reduce_while(Enum.reverse(cells), {:ok, [], state}, fn cell, {:ok, acc, s} ->
      case Canonical.cell_value(s, 0, cell) do
        {:ok, {mat, _}, s} ->
          edits =
            if MmoContracts.VoxelMaterialCatalog.blocks_movement?(mat), do: [{cell, 0} | acc], else: acc

          {:cont, {:ok, edits, s}}

        {:error, reason, _} ->
          {:halt, {:error, reason}}
      end
    end)
  end
end
