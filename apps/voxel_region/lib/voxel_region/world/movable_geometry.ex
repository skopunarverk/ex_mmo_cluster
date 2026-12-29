defmodule VoxelRegion.World.MovableGeometry do
  @moduledoc "按叶局部格冻结在世材料和属性；落格与运动轨迹共用相同的整数端点。"
  alias VoxelRegion.{Damage, Prefab, RefinedSlots, Attachments}
  alias Prefab.Joints
  alias VoxelRegion.World.{Fine, Edits, AttachmentOps, Prefabs, Pages, Tools}
  alias MmoContracts.Voxel.{SolidCollider, Skins}
  import VoxelRegion.World.Canonical
  @size VoxelRegion.Spatial.micro_resolution()
  @zero {0, 0, 0}

  @doc "仅该 occurrence 的固定格，不展开子树。"
  def fixed(s, id),
    do:
      Enum.uniq(micro_owner_cells(s, [id]) ++ Enum.to_list(Map.get(s.macro_owner_cells, id, [])))

  @doc "从父局部定义推导世界端点。"
  def pose(parent, ref, joint, phase) do
    r = Joints.pose(ref, joint, phase)

    %{
      anchor: Prefab.point(r.anchor, parent.anchor, parent.orientation),
      orientation: Prefab.compose(parent.orientation, r.orientation)
    }
  end

  defp macro(p), do: elem(Prefab.macro_slot(p), 0)
  defp scale({x, y, z}, n), do: {x * n, y * n, z * n}
  defp inverse(o), do: Enum.find(0..23, &(Prefab.compose(&1, o) == 0))
  defp local(cells, a, o), do: Prefab.footprint(cells, Prefab.point(scale(a, -1), @zero, o), o)
  @doc "从 canonical 活槽与损伤索引构造局部冻结包。"
  def shape(s, id) do
    row = s.instances[id]
    inv = inverse(row.orientation)

    micro =
      for {cell, slots} <- owner_refined(s, [id]),
          {slot, {m, ^id}} <- slots,
          do: {Prefab.micro_coord(cell, slot), m}

    macros =
      for cell <- Map.get(s.macro_owner_cells, id, []) do
        {:ok, {m, _}, _} = cell_value(s, 0, cell)
        {cell, m}
      end

    %{
      row: row,
      micro: local(micro, row.anchor, inv),
      macros: local(macros, macro(row.anchor), inv)
    }
  end

  @doc "按叶冻结实际稀疏属性。"
  def freeze(s, id, definitions) do
    %{row: row, micro: micro, macros: macros} = shape(s, id)
    inv = inverse(row.orientation)
    cells = MapSet.new(Prefabs.subtree_cells(s, [id]))

    source_rows = for %{owner: ^id} = row <- damage_rows_in(s, s, cells), do: row

    phase_keys =
      for %{granularity: 1} = r <- source_rows,
          phase_material?(s, r.material),
          into: MapSet.new(),
          do: Damage.key(r)

    cost = if s.thermal, do: Tools.removal_cost(s, source_rows, phase_keys), else: %{}

    damage =
      for r <- source_rows do
        [{p, _}] =
          if r.granularity == 0,
            do: local([{macro(r.micro), 0}], macro(row.anchor), inv),
            else: local([{r.micro, 0}], row.anchor, inv)

        %{r | micro: p}
      end

    mask =
      if row[:fine] do
        MmoContracts.Voxel.Fine.live_mask(row)
      else
        leaf = Map.fetch!(definitions, row.definition_id)
        overrides(leaf, micro, macros)
      end

    %{row: row, micro: micro, macros: macros, damage: damage, mask: mask, removal_cost: cost}
  end

  @doc "局部冻结包投影为目标姿态的实占集合。"
  def project(snapshot, pose) do
    row = Map.merge(snapshot.row, pose)

    micro =
      if row[:fine],
        do: MmoContracts.Voxel.Fine.cells(row),
        else: Prefab.footprint(snapshot.micro, row.anchor, row.orientation)

    macros = Prefab.footprint(snapshot.macros, macro(row.anchor), row.orientation)

    %{
      row: row,
      micro: micro,
      macros: macros,
      cells: Enum.uniq(Prefabs.footprint_macros(micro) ++ Enum.map(macros, &elem(&1, 0)))
    }
  end

  @doc "摘出后保留实例身份，在途精细件从投影索引退出。"
  def extract(s, id, geo) do
    row = Map.put(geo.row, :in_transit, true)

    if row[:fine] do
      Fine.put_instance(s, id, row)
    else
      s =
        Enum.reduce(geo.cells, s, fn cell, s ->
          slots =
            Map.get(s.refined, cell, RefinedSlots.empty())
            |> RefinedSlots.to_map()
            |> Map.reject(fn {_, {_, owner}} -> owner == id end)

          s = put_refined(s, cell, slots)

          if macro_owner(s, cell) == id do
            s = put_macro_owner(s, cell, nil)

            Edits.put_overlay(
              %{s | placed_by: chunk_delete(s.placed_by, cell)},
              0,
              cell,
              {0, Skins.uniform(0)}
            )
          else
            s
          end
        end)

      put_in(s.instances[id], row)
    end
  end

  @doc "附件按实际微格面、棱的支撑采样判定，不能在开合时剪掉。"
  def attached?(s, geo) do
    macros = Map.new(geo.macros)
    points = MapSet.new(geo.micro, &elem(&1, 0))

    Enum.any?(AttachmentOps.affected_attachments(s, geo.cells), fn slot ->
      Enum.any?(
        Attachments.neighbors(slot),
        &(MapSet.member?(points, &1) or Map.has_key?(macros, macro(&1)))
      )
    end)
  end

  @doc "在不可变候选状态上试落，任一冲突时丢弃整个候选。"
  def insert(s, id, geo) do
    macros = Map.new(geo.macros)

    cond do
      attached?(s, geo) or Enum.any?(geo.cells, &Map.has_key?(s.liquid_units, &1)) ->
        {:error, :blocked_by_terrain}

      geo.row[:fine] &&
          Enum.any?(geo.micro, fn {point, _} ->
            Map.has_key?(Fine.index(s).decor_micros, point)
          end) ->
        {:error, :blocked_by_terrain}

      geo.row[:fine] ->
        case Fine.admit(s, [geo.row], MapSet.new()) do
          {:ok, s} -> {:ok, Fine.put_instance(s, id, geo.row)}
          {:error, :occupied} -> {:error, :blocked_by_terrain}
          {:error, _} = error -> error
        end

      true ->
        added =
          Enum.group_by(geo.micro, fn {p, _} -> macro(p) end, fn {p, m} ->
            {elem(Prefab.macro_slot(p), 1), {m, id}}
          end)

        idx = Fine.index(s)

        Enum.reduce_while(geo.cells, {:ok, put_in(s.instances[id], geo.row)}, fn cell, {:ok, s} ->
          case cell_value(s, 0, cell) do
            {:ok, {0, _}, s} ->
              slots = Map.get(s.refined, cell, RefinedSlots.empty()) |> RefinedSlots.to_map()
              extra = Map.get(added, cell, [])

              cond do
                macros[cell] &&
                    (map_size(slots) > 0 or Fine.solid_reserved?(s, cell) or
                       (map_size(idx.decor_micros) > 0 and
                          Enum.any?(
                            0..(@size * @size * @size - 1),
                            &Map.has_key?(idx.decor_micros, Prefab.micro_coord(cell, &1))
                          ))) ->
                  {:halt, {:error, :blocked_by_terrain}}

                m = macros[cell] ->
                  s = put_macro_owner(s, cell, id)

                  s =
                    if cid = geo.row.placed_by,
                      do: %{s | placed_by: chunk_put(s.placed_by, cell, cid)},
                      else: s

                  {:cont, {:ok, Edits.put_overlay(s, 0, cell, {m, Skins.uniform(m)})}}

                Enum.any?(extra, fn {slot, _} ->
                  Map.has_key?(slots, slot) or Map.has_key?(Fine.solid_slots_at(s, cell), slot) or
                      Map.has_key?(idx.decor_micros, Prefab.micro_coord(cell, slot))
                end) ->
                  {:halt, {:error, :blocked_by_terrain}}

                true ->
                  {:cont,
                   {:ok,
                    Edits.put_overlay(
                      put_refined(s, cell, Map.merge(slots, Map.new(extra))),
                      0,
                      cell,
                      {0, Skins.uniform(0)}
                    )}}
              end

            {:ok, _, _} ->
              {:halt, {:error, :blocked_by_terrain}}

            {:error, reason, _} ->
              {:halt, {:error, reason}}
          end
        end)
    end
  end

  @doc "目标格属性沿原身份迁移；宏格身份跟随本笔写入代际。"
  def restore(s, id, snapshot, pose) do
    rows =
      for r <- snapshot.damage do
        if r.granularity == 0 do
          [{cell, _}] = Prefab.footprint([{r.micro, 0}], macro(pose.anchor), pose.orientation)
          %{r | micro: scale(cell, @size), incarnation: s.seq + 1, seq: s.seq + 1}
        else
          [{p, _}] = Prefab.footprint([{r.micro, 0}], pose.anchor, pose.orientation)
          %{r | micro: p, seq: s.seq + 1}
        end
      end

    {Pages.touch(%{s | damage: Map.merge(s.damage, Map.new(rows, &{Damage.key(&1), &1}))}, id),
     rows}
  end

  @doc "冻结前按标准剩余燃料与精细砖规则计算拆解账。"
  def refund(s, id, geo) do
    if geo.row[:fine] do
      {:ok, bill} = Fine.live_quantities(s, id, geo.row)
      bill
    else
      for {cells, n} <- [{geo.micro, 1}, {geo.macros, @size * @size * @size}],
          {p, m} <- cells,
          reduce: %{} do
        acc ->
          target =
            if n == 1 do
              %{owner: id, incarnation: elem(id, 0), micro: p, material: m, granularity: 1}
            else
              elem(target_at(scale(p, @size), s), 0)
            end

          units = Tools.recover_units(s, target, n * s.material_units_per_micro)
          Map.update(acc, m, units, &(&1 + units))
      end
    end
  end

  @doc "紧包围盒和右手运动轨迹；旋转型 center_m 表示枢轴。"
  def solid(geo, parent, j, to, seq, n, t0) do
    bounds =
      for i <- 0..2 do
        ranges =
          for {xs, size} <- [{geo.micro, 1}, {geo.macros, @size}],
              {p, _} <- xs,
              do: {elem(p, i) * size, (elem(p, i) + 1) * size}

        lo = Enum.min_by(ranges, &elem(&1, 0)) |> elem(0)
        hi = Enum.max_by(ranges, &elem(&1, 1)) |> elem(1)
        {(lo + hi) / (2 * @size), (hi - lo) / (2 * @size)}
      end

    {c, h} = Enum.unzip(bounds)
    center = List.to_tuple(c)
    rate = if(to == :open, do: 1000, else: -1000) / j.duration_ms

    base = %SolidCollider{
      seq: seq,
      n: n,
      center_m: center,
      half_m: List.to_tuple(h),
      motion_kind: j.kind,
      t0_us: t0,
      t1_us: t0 + j.duration_ms * 1000
    }

    case j.kind do
      :linear ->
        %{
          base
          | vel_mps: scale(Prefab.point(j.delta_micro, @zero, parent.orientation), rate / @size)
        }

      :revolute ->
        pivot = scale(Prefab.point(j.pivot_micro, parent.anchor, parent.orientation), 1 / @size)
        axis = scale(Prefab.point(Joints.axis(j.axis_step), @zero, parent.orientation), 1.0)

        %{
          base
          | center_m: pivot,
            arm_m: Joints.sub(center, pivot),
            axis: axis,
            omega_rad_s: :math.pi() / 2 * rate
        }
    end
  end

  @doc "真实活格中心到角色的距离，微格空间使用同尺度半径。"
  def reachable?(s, position, ids) do
    range = MmoContracts.BlueprintActions.reach_m()
    eye = scale(position, @size)
    near = fn p -> VoxelRegion.World.Production.build_reach(eye, p, range * @size) == :ok end

    Enum.any?(ids, fn id ->
      Enum.any?(
        Map.get(s.macro_owner_cells, id, []),
        &(VoxelRegion.World.Production.build_reach(position, &1, range) == :ok)
      ) or
        case s.instances[id] do
          %{fine: _} = row ->
            Enum.any?(MmoContracts.Voxel.Fine.cells(row), fn {p, _} -> near.(p) end)

          _ ->
            Enum.any?(owner_refined(s, [id]), fn {cell, slots} ->
              Enum.any?(slots, fn {slot, {_, owner}} ->
                owner == id and near.(Prefab.micro_coord(cell, slot))
              end)
            end)
        end
    end)
  end

  @doc "定义仅给出序号，实际存活与变材均取自当前 owner。"
  def overrides(leaf, micro, macros) do
    count = length(leaf.cells)

    changes =
      for {base, live, offset} <- [
            {leaf.cells, Map.new(micro), 0},
            {Map.get(leaf, :macro_cells, []), Map.new(macros), count}
          ],
          {{point, initial}, index} <- Enum.with_index(base, offset),
          actual = Map.get(live, point, 0),
          actual != initial,
          do: {index, actual}

    cond do
      changes == [] -> nil
      Enum.all?(changes, fn {i, m} -> i < count and m == 0 end) -> Enum.map(changes, &elem(&1, 0))
      true -> {:overrides, changes}
    end
  end

  @doc "冻结前按逐格相态与整件损伤构造移除份额。"
  def phase_refunds(s, {birth, _} = id, geo) do
    targets =
      for {point, m} <- geo.micro,
          phase_material?(s, m),
          do: %{micro: point, granularity: 1, incarnation: birth, owner: id, material: m}

    Prefabs.phase_micro_refunds(s, targets)
  end
end
