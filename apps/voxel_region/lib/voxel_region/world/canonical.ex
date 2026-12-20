defmodule VoxelRegion.World.Canonical do
  alias VoxelRegion.RefinedSlots
  @moduledoc """
  全局系统功能：`VoxelRegion.World` 状态上的 canonical 读取与材料判定。

  只读 World 的权威状态（overlay、区域基底、refined、稀疏属性记录、有限数量与目录）；读取 baseline 时
  返回带解码缓存的新 state，从不写真值。World 与热模拟（`VoxelRegion.World.Thermal`）共用这一份读取语义。
  """
  alias VoxelRegion.{Attachments, CollisionSource, Damage, EpochChunk, Phase, Prefab}
  alias VoxelRegion.World.Pages
  alias MmoContracts.Voxel.Payload
  import Bitwise

  @micro VoxelRegion.Spatial.micro_resolution()
  true = VoxelRegion.Spatial.region_size() == 64 and VoxelRegion.Spatial.chunk_size() == 16

  @doc "持有给定部件身份微格的 refined 宏格，按格坐标的确定序（`in_refined_order/2`）。"
  def micro_owner_cells(state,ids), do: for({cell, _} <- owner_refined(state, ids), do: cell)

  @doc "含这些部件身份微格的 `{cell, slots}`（部件索引），按格坐标的确定序。"
  def owner_refined(state, ids),
    do: in_refined_order(state,
      Enum.reduce(ids, MapSet.new(), &MapSet.union(&2, Map.get(state.refined_owners, &1, MapSet.new()))))

  # ---- refined 的派生索引（可由 refined 重建，不持久化、不是第二真值）
  #
  # refined_owners：部件身份 => 含其微格的宏格集合；refined_regions：L0 区域 => 区域内的 refined 子表（宏格 => 槽，
  # 与 refined 共享同一槽值）。两者只由 put_refined/3、put_refined_loaded/2 与 index_refined/1 写，随 refined 的每次写入同步更新，让按部件或
  # 按区域的读取只碰相关的格，不再随世界的细化格总数线性扫描；区域子表随写入换新，提交前后按区域比较即得改动格。
  # refined_region_owners：区域 => %{部件 => 占用宏格数}，由同一写入口维护；开窗只定位整件，不再展开微格槽。

  @doc "按 refined 整表重建派生索引；在线与重放都由 put_refined/3 增量维护，这里供核对增量结果（单测、等价对照）。"
  def index_refined(state) do
    state = %{state | refined: Map.new(state.refined, fn {cell, slots} -> {cell, RefinedSlots.new(slots)} end)}
    {owners, regions, region_owners} =
      Enum.reduce(state.refined, {%{}, %{}, %{}}, fn {cell, slots}, {owners, regions, region_owners} ->
        present = slot_owners(slots)
        region = region_of(cell)
        {index_owners(owners, cell, present, MapSet.new()), put_region_cell(regions, region, cell, slots),
          index_region_owners(region_owners, region, present, MapSet.new())}
      end)

    Map.merge(state, %{refined_owners: owners, refined_regions: regions, refined_region_owners: region_owners})
  end

  @doc "写一个宏格的细化槽（空 map 即删除），同步维护派生索引。"
  def put_refined(state, cell, slots) do
    slots = RefinedSlots.new(slots)
    old = slot_owners(Map.get(state.refined, cell, RefinedSlots.empty()))
    new = slot_owners(slots)
    added = MapSet.difference(new, old)
    removed = MapSet.difference(old, new)
    refined = if RefinedSlots.size(slots) == 0, do: Map.delete(state.refined, cell), else: Map.put(state.refined, cell, slots)

    state = Enum.reduce(MapSet.union(old, new), Pages.wrote(state, cell), &Pages.touch(&2, &1))
    state = Map.put(state, :refined_region_owners,
      index_region_owners(Map.get(state, :refined_region_owners, %{}), region_of(cell), added, removed))
    owners = state.refined_owners |> index_owners(cell, added, MapSet.new())
      |> index_owners(cell, MapSet.new(), removed)
    dead = Enum.reject(old, &Map.has_key?(owners, &1))
    # 最后一个格消失即释放派生几何及其旧输入引用，不依赖将来有人再次读取这个已经消失的部件。
    state = if dead == [], do: state,
      else: Map.update(state, :component_cache, %{}, &Map.drop(&1, dead))

    %{Pages.mark(state, Pages.cell_unit(:refined, cell)) | refined: refined,
      refined_owners: owners,
      refined_regions: put_region_cell(state.refined_regions, region_of(cell), cell, slots)}
  end

  @doc "装页批量写入 refined 宏格与派生索引：不判脏、不写 `written`/`owners_touched`，语义与逐格 `put_refined/3` 严格等价。"
  def put_refined_loaded(state, cells) when map_size(cells) == 0, do: state

  def put_refined_loaded(state, cells) do
    if cold_refined_batch?(state.refined, cells) do
      put_refined_loaded_fresh(state, cells)
    else
      put_refined_loaded_merge(state, cells)
    end
  end

  defp cold_refined_batch?(existing, cells) do
    Enum.all?(cells, fn
      {cell, %RefinedSlots{count: count}} when count > 0 -> not is_map_key(existing, cell)
      _ -> false
    end)
  end

  # 冷装页快路径：所有格均为非空新格时，单遍按 owner 与 region 汇总，C 层 Map.merge/MapSet.union 一次合并。
  defp put_refined_loaded_fresh(state, cells) do
    {by_region, by_owner, reg_owner_counts} =
      Enum.reduce(cells, {%{}, %{}, %{}}, fn {cell, slots}, {br, bo, roc} ->
        region = region_of(cell)
        owners = RefinedSlots.owners(slots)
        br = Map.update(br, region, [{cell, slots}], &[{cell, slots} | &1])

        {bo, roc} =
          Enum.reduce(owners, {bo, roc}, fn owner, {bo_acc, roc_acc} ->
            {Map.update(bo_acc, owner, [cell], &[cell | &1]),
             Map.update(roc_acc, {region, owner}, 1, &(&1 + 1))}
          end)

        {br, bo, roc}
      end)

    refined = if map_size(state.refined) == 0, do: cells, else: Map.merge(state.refined, cells)

    refined_regions =
      if map_size(by_region) == 1 do
        [{region, _}] = Map.to_list(by_region)
        Map.update(state.refined_regions, region, cells, &Map.merge(&1, cells))
      else
        Enum.reduce(by_region, state.refined_regions, fn {region, list}, acc ->
          part = Map.new(list)
          Map.update(acc, region, part, &Map.merge(&1, part))
        end)
      end

    refined_owners =
      Enum.reduce(by_owner, state.refined_owners, fn {owner, list}, acc ->
        set = MapSet.new(list)
        Map.update(acc, owner, set, &MapSet.union(&1, set))
      end)

    region_owners =
      Enum.reduce(reg_owner_counts, Map.get(state, :refined_region_owners, %{}), fn {{region, owner}, cnt}, acc ->
        count_member(acc, region, owner, cnt)
      end)

    Map.put(
      %{state | refined: refined, refined_owners: refined_owners, refined_regions: refined_regions},
      :refined_region_owners,
      region_owners
    )
  end

  defp put_refined_loaded_merge(state, cells) do
    {refined, refined_regions, region_owners, owners, dead_candidates} =
      Enum.reduce(
        cells,
        {state.refined, state.refined_regions, Map.get(state, :refined_region_owners, %{}),
         state.refined_owners, MapSet.new()},
        fn {cell, raw_slots}, {ref_map, reg_map, ro_map, own_map, dead_acc} ->
          slots = RefinedSlots.new(raw_slots)
          old = slot_owners(Map.get(ref_map, cell, RefinedSlots.empty()))
          new = slot_owners(slots)
          added = MapSet.difference(new, old)
          removed = MapSet.difference(old, new)
          region = region_of(cell)

          ref_map =
            if RefinedSlots.size(slots) == 0,
              do: Map.delete(ref_map, cell),
              else: Map.put(ref_map, cell, slots)

          ro_map = index_region_owners(ro_map, region, added, removed)
          own_map = own_map |> index_owners(cell, added, MapSet.new()) |> index_owners(cell, MapSet.new(), removed)
          reg_map = put_region_cell(reg_map, region, cell, slots)
          dead_acc = if MapSet.size(removed) == 0, do: dead_acc, else: MapSet.union(dead_acc, removed)
          {ref_map, reg_map, ro_map, own_map, dead_acc}
        end
      )

    dead = Enum.reject(dead_candidates, &Map.has_key?(owners, &1))

    state =
      if dead == [],
        do: state,
        else: Map.update(state, :component_cache, %{}, &Map.drop(&1, dead))

    Map.put(
      %{state | refined: refined, refined_owners: owners, refined_regions: refined_regions},
      :refined_region_owners,
      region_owners
    )
  end

  @doc "这些 L0 区域内的细化部件身份；读取随写入维护的宏格计数，不展开微格槽。"
  def refined_owners_in_regions(state, regions) do
    for region <- regions, owner <- Map.keys(Map.get(state.refined_region_owners, region, %{})),
      into: MapSet.new(), do: owner
  end

  defp index_region_owners(index, region, added, removed) do
    index = Enum.reduce(added, index, &count_member(&2, region, &1, 1))
    Enum.reduce(removed, index, &count_member(&2, region, &1, -1))
  end

  # ---- liquid_units 的派生索引（可由 liquid_units 重建，不持久化、不是第二真值）
  #
  # liquid_regions：L0 区域 => 该区「宏格 => 数量」子表。只由 put_liquid/2、put_liquid_loaded/2 与 index_liquid/1 写；
  # 区域载荷与区域换基底只碰相关区域的数量记录，不随世界的有限数量格总数线性扫描。

  @doc "按 liquid_units 整表重建派生索引：单测核对增量结果。"
  def index_liquid(state) do
    {units, regions} =
      Enum.reduce(state.liquid_units, {%{}, %{}}, fn
        {_cell, 0}, acc ->
          acc

        {cell, quantity}, {units, regions} ->
          region = region_of(cell)

          {Map.put(units, cell, quantity),
           Map.update(regions, region, %{cell => quantity}, &Map.put(&1, cell, quantity))}
      end)

    Map.merge(state, %{liquid_units: units, liquid_regions: regions})
  end

  @doc "写数量变化 `{cell, quantity}`（0 即删除，与 `Liquid.apply_changes/2` 同义），同步维护派生索引。"
  def put_liquid(state, changes) do
    Enum.reduce(changes, state, fn {cell, quantity}, s ->
      region = region_of(cell)
      s = s |> Pages.mark(Pages.cell_unit(:liquid_units, cell)) |> Pages.wrote(cell)

      if quantity == 0 do
        %{s | liquid_units: Map.delete(s.liquid_units, cell),
          liquid_regions: put_region_cell(s.liquid_regions, region, cell, %{})}
      else
        %{s | liquid_units: Map.put(s.liquid_units, cell, quantity),
          liquid_regions: Map.update(s.liquid_regions, region, %{cell => quantity}, &Map.put(&1, cell, quantity))}
      end
    end)
  end

  @doc "装页批量写入有限液体数量与区域索引：不判脏、不写 `written`，语义与逐格 `put_liquid/2` 严格等价。"
  def put_liquid_loaded(state, changes) when map_size(changes) == 0, do: state

  def put_liquid_loaded(state, changes) do
    case single_positive_liquid_region(:maps.iterator(changes), nil) do
      {:ok, region} ->
        units =
          if map_size(state.liquid_units) == 0,
            do: changes,
            else: Map.merge(state.liquid_units, changes)

        regions =
          Map.update(state.liquid_regions, region, changes, &Map.merge(&1, changes))

        %{state | liquid_units: units, liquid_regions: regions}

      :fallback ->
        {units, regions} =
          Enum.reduce(changes, {state.liquid_units, state.liquid_regions}, fn
            {cell, 0}, {u, r} ->
              {Map.delete(u, cell), put_region_cell(r, region_of(cell), cell, %{})}

            {cell, quantity}, {u, r} ->
              region = region_of(cell)
              {Map.put(u, cell, quantity), Map.update(r, region, %{cell => quantity}, &Map.put(&1, cell, quantity))}
          end)

        %{state | liquid_units: units, liquid_regions: regions}
    end
  end

  defp single_positive_liquid_region(iter, current) do
    case :maps.next(iter) do
      :none ->
        {:ok, current}

      {cell, quantity, next} when is_integer(quantity) and quantity > 0 ->
        reg = region_of(cell)

        if current == nil or current == reg,
          do: single_positive_liquid_region(next, reg),
          else: :fallback

      _ ->
        :fallback
    end
  end

  @doc "这些 L0 区域内的 `{宏格, 数量}`。"
  def liquid_in_regions(state, regions),
    do: regions |> Enum.uniq() |> Enum.flat_map(&Map.to_list(Map.get(state.liquid_regions, &1, %{})))

  # ---- macro_owners 的派生索引（可由 macro_owners 重建，不持久化、不是第二真值）
  #
  # macro_owner_regions：L0 区域 => 该区「宏格 => 归属」子表；macro_region_owners：L0 区域 => %{归属 => 宏格数}；
  # macro_owner_cells：归属 => 宏格集合。只由 put_macro_owner/3、put_macro_owners_loaded/3 与 index_macro_owners/1 写；树冠投影、区域载荷、
  # 驻留闭包与存活实例只碰相关区域或归属者，不随世界的归属宏格总数或单页十万级宏格线性扫描。

  @doc "按 macro_owners 整表重建派生索引：纯单遍重建，不触发页脏标记，载入后与单测核对增量结果。"
  def index_macro_owners(state) do
    {owners, owner_regions, region_owners, owner_cells} =
      Enum.reduce(state.macro_owners, {%{}, %{}, %{}, %{}}, fn
        {_cell, nil}, acc ->
          acc

        {cell, owner}, {owners, owner_regions, region_owners, owner_cells} ->
          region = region_of(cell)

          {
            Map.put(owners, cell, owner),
            Map.update(owner_regions, region, %{cell => owner}, &Map.put(&1, cell, owner)),
            count_member(region_owners, region, owner, 1),
            index_cell(owner_cells, owner, cell, true)
          }
      end)

    Map.merge(state, %{
      macro_owners: owners,
      macro_owner_regions: owner_regions,
      macro_region_owners: region_owners,
      macro_owner_cells: owner_cells
    })
  end

  @doc "写一个宏格的归属（nil 即删除），同步维护派生索引。"
  def put_macro_owner(state, cell, owner) do
    old = Map.get(state.macro_owners, cell)
    region = region_of(cell)
    cells = state.macro_owner_cells |> index_cell_if(old, cell, false) |> index_cell_if(owner, cell, true)
    region_owners =
      if old == owner do
        Map.get(state, :macro_region_owners, %{})
      else
        Map.get(state, :macro_region_owners, %{})
        |> then(&if(old != nil, do: count_member(&1, region, old, -1), else: &1))
        |> then(&if(owner != nil, do: count_member(&1, region, owner, 1), else: &1))
      end
    state = state |> Pages.mark(Pages.cell_unit(:macro_owners, cell)) |> Pages.wrote(cell)
    state = Enum.reduce(Enum.reject([old, owner], &is_nil/1), state, &Pages.touch(&2, &1))

    if owner == nil do
      Map.put(
        %{state | macro_owners: Map.delete(state.macro_owners, cell),
          macro_owner_regions: put_region_cell(state.macro_owner_regions, region, cell, %{}), macro_owner_cells: cells},
        :macro_region_owners,
        region_owners
      )
    else
      Map.put(
        %{state | macro_owners: Map.put(state.macro_owners, cell, owner),
          macro_owner_regions: Map.update(state.macro_owner_regions, region, %{cell => owner}, &Map.put(&1, cell, owner)),
          macro_owner_cells: cells},
        :macro_region_owners,
        region_owners
      )
    end
  end

  @doc "装页批量写入单个 16³ 子块的归属宏格与派生索引：不判脏、不写 `written`/`owners_touched`，按唯一归属者批量汇总计数，语义与逐格 `put_macro_owner/3` 严格等价。"
  def put_macro_owners_loaded(state, _chunk, cells) when map_size(cells) == 0, do: state

  def put_macro_owners_loaded(state, {cx, cy, cz}, cells) do
    region = {bsr(cx, 2), bsr(cy, 2), bsr(cz, 2)}
    reg_existing = Map.get(state.macro_owner_regions, region, %{})

    if map_size(reg_existing) == 0 do
      put_macro_owners_fresh(state, region, cells)
    else
      put_macro_owners_merge(state, region, reg_existing, cells)
    end
  end

  # 冷区首块：区表为空且不含 nil 时直接复用传入的 cells map 做 C 级 Map.merge，免去逐格重建中间 map。
  defp put_macro_owners_fresh(state, region, cells) do
    {has_nil?, adds} =
      Enum.reduce(cells, {false, %{}}, fn
        {_cell, nil}, {_nil?, adds} -> {true, adds}
        {cell, owner}, {nil?, adds} -> {nil?, Map.update(adds, owner, [cell], &[cell | &1])}
      end)

    if map_size(adds) == 0 do
      state
    else
      clean = if has_nil?, do: Map.reject(cells, fn {_, o} -> o == nil end), else: cells
      macro_owners = if map_size(state.macro_owners) == 0, do: clean, else: Map.merge(state.macro_owners, clean)
      macro_owner_regions = Map.put(state.macro_owner_regions, region, clean)

      region_owners =
        Enum.reduce(adds, Map.get(state, :macro_region_owners, %{}), fn {o, list}, acc ->
          count_member(acc, region, o, length(list))
        end)

      owner_cells =
        Enum.reduce(adds, state.macro_owner_cells, fn {o, list}, acc ->
          set = MapSet.new(list)
          Map.update(acc, o, set, &MapSet.union(&1, set))
        end)

      Map.put(
        %{
          state
          | macro_owners: macro_owners,
            macro_owner_regions: macro_owner_regions,
            macro_owner_cells: owner_cells
        },
        :macro_region_owners,
        region_owners
      )
    end
  end

  defp put_macro_owners_merge(state, region, reg_existing, cells) do
    {all_fresh?, changed?, deletes, adds, removes} =
      Enum.reduce(cells, {true, false, [], %{}, %{}}, fn {cell, owner}, {fresh?, chg?, dels, adds, rems} ->
        case Map.fetch(reg_existing, cell) do
          {:ok, ^owner} ->
            {false, chg?, dels, adds, rems}

          {:ok, old} ->
            rems = Map.update(rems, old, [cell], &[cell | &1])

            if owner == nil,
              do: {false, true, [cell | dels], adds, rems},
              else: {false, true, dels, Map.update(adds, owner, [cell], &[cell | &1]), rems}

          :error ->
            if owner == nil,
              do: {false, chg?, dels, adds, rems},
              else: {fresh?, true, dels, Map.update(adds, owner, [cell], &[cell | &1]), rems}
        end
      end)

    if not changed? do
      state
    else
      puts = if all_fresh?, do: cells, else: Map.reject(cells, fn {_, o} -> o == nil end)

      macro_owners =
        state.macro_owners
        |> then(&if(map_size(puts) == 0, do: &1, else: Map.merge(&1, puts)))
        |> then(&if(deletes == [], do: &1, else: Map.drop(&1, deletes)))

      reg_table =
        reg_existing
        |> then(&if(map_size(puts) == 0, do: &1, else: Map.merge(&1, puts)))
        |> then(&if(deletes == [], do: &1, else: Map.drop(&1, deletes)))

      macro_owner_regions =
        if map_size(reg_table) == 0,
          do: Map.delete(state.macro_owner_regions, region),
          else: Map.put(state.macro_owner_regions, region, reg_table)

      region_owners =
        Map.get(state, :macro_region_owners, %{})
        |> then(fn ro ->
          Enum.reduce(removes, ro, fn {o, list}, acc -> count_member(acc, region, o, -length(list)) end)
        end)
        |> then(fn ro ->
          Enum.reduce(adds, ro, fn {o, list}, acc -> count_member(acc, region, o, length(list)) end)
        end)

      owner_cells =
        state.macro_owner_cells
        |> then(fn oc ->
          Enum.reduce(removes, oc, fn {o, list}, acc ->
            case Map.fetch(acc, o) do
              {:ok, set} ->
                rest = MapSet.difference(set, MapSet.new(list))
                if MapSet.size(rest) == 0, do: Map.delete(acc, o), else: Map.put(acc, o, rest)

              :error ->
                acc
            end
          end)
        end)
        |> then(fn oc ->
          Enum.reduce(adds, oc, fn {o, list}, acc ->
            set = MapSet.new(list)
            Map.update(acc, o, set, &MapSet.union(&1, set))
          end)
        end)

      Map.put(
        %{
          state
          | macro_owners: macro_owners,
            macro_owner_regions: macro_owner_regions,
            macro_owner_cells: owner_cells
        },
        :macro_region_owners,
        region_owners
      )
    end
  end

  @doc "读取单个宏格的归属实例；属性快照只冻结分区的 `macro_owner_regions` 时同样 O(1) 命中。"
  def macro_owner(%{macro_owners: owners}, cell) when map_size(owners) > 0,
    do: Map.get(owners, cell, {0, 0})

  def macro_owner(%{macro_owner_regions: regions}, cell) when map_size(regions) > 0 do
    case Map.get(regions, region_of(cell)) do
      table when is_map(table) -> Map.get(table, cell, {0, 0})
      _ -> {0, 0}
    end
  end

  def macro_owner(_state, _cell), do: {0, 0}

  @doc "这些 L0 区域内的 `{宏格, 归属}`。"
  def macro_owners_in_regions(state, regions),
    do: regions |> Enum.uniq() |> Enum.flat_map(&Map.to_list(Map.get(state.macro_owner_regions, &1, %{})))

  defp index_cell_if(index, nil, _cell, _add?), do: index
  defp index_cell_if(index, owner, cell, add?), do: index_cell(index, owner, cell, add?)

  # ---- attachments 的派生索引（可由 attachments 重建，不持久化、不是第二真值）
  #
  # attachment_regions：L0 区域 => 锚点在该区的 %{附件槽 => 值}（`Attachments.region/1`，与区域换基底同一归属）。
  # 子表随值一起存：未写的区域子表与提交前是同一个值，比较提交前后只碰写过的区域，改值也看得见。
  # 只由 put_attachments/2、put_attachments_loaded/2、drop_attachments/2 与 index_attachments/1 写，随 attachments 的每次写入同步更新，
  # 让按格／按区域找附件只碰相关区域，不随世界附件总数线性扫描（M1：单格编辑每笔曾多次整表展开全部附件）。

  @doc "按 attachments 整表重建派生索引：载入、整体替换附件表（目录迁移、GM、维护入口）后调用，单测核对增量结果。"
  def index_attachments(state) do
    state
    |> Map.put(:attachment_regions,
      Enum.reduce(state.attachments, %{}, fn {slot, value}, index -> put_region_cell(index, Attachments.region(slot), slot, value) end))
    |> Map.put(:aid_regions, Enum.reduce(state.attachments, %{}, fn {slot, {aid, _}}, index -> count_member(index, aid, Attachments.region(slot), 1) end))
    |> Map.put(:attachment_region_aids, Enum.reduce(state.attachments, %{}, fn {slot, {aid, _}}, index -> count_member(index, Attachments.region(slot), aid, 1) end))
  end

  # aid_regions（M2b 覆盖页集合用）：附件 id => %{L0 区域 => 该区里它的槽数}；
  # attachment_region_aids（M2b 驻留闭包与退页用）：L0 区域 => %{附件 id => 槽数}，只由下面三个写入口维护，不持久化。
  # 缺字段的局部 state（单测夹具）从空表开始。
  defp count_member(index, group, member, delta) do
    counts = Map.update(Map.get(index, group, %{}), member, delta, &(&1 + delta))
    counts = if Map.get(counts, member) == 0, do: Map.delete(counts, member), else: counts
    if map_size(counts) == 0, do: Map.delete(index, group), else: Map.put(index, group, counts)
  end

  defp aid_slots(state, slots_values, delta) do
    Enum.reduce(slots_values, Map.get(state, :aid_regions, %{}), fn {slot, {aid, _}}, index -> count_member(index, aid, Attachments.region(slot), delta) end)
  end

  defp region_aid_slots(state, slots_values, delta) do
    Enum.reduce(slots_values, Map.get(state, :attachment_region_aids, %{}), fn {slot, {aid, _}}, index -> count_member(index, Attachments.region(slot), aid, delta) end)
  end

  @doc "写入（新增或改值）附件槽，同步维护派生索引。"
  def put_attachments(state, entries) do
    state = Enum.reduce(entries, state, fn {slot, _}, s -> s |> Pages.mark(Pages.slot_unit(slot)) |> Pages.wrote(Pages.slot_cell(slot)) end)
    replaced = for {slot, _} <- entries, {:ok, old} <- [Map.fetch(state.attachments, slot)], do: {slot, old}
    regions = aid_slots(%{aid_regions: aid_slots(state, replaced, -1)}, entries, 1)
    region_aids = region_aid_slots(%{attachment_region_aids: region_aid_slots(state, replaced, -1)}, entries, 1)
    state = Enum.reduce(replaced ++ Enum.to_list(entries), state, fn {_, {aid, _}}, s -> Pages.touch(s, {:aid, aid}) end)
    %{state | attachments: Map.merge(state.attachments, entries),
      attachment_regions: Enum.reduce(entries, state.attachment_regions,
        fn {slot, value}, index -> put_region_cell(index, Attachments.region(slot), slot, value) end)}
    |> Map.put(:aid_regions, regions)
    |> Map.put(:attachment_region_aids, region_aids)
  end

  @doc "装页批量写入附件槽与派生索引：不判脏、不写 `written`/`owners_touched`，单遍按区与附件 id 汇总后批量合并，语义与 `put_attachments/2` 严格等价。"
  def put_attachments_loaded(state, entries) when map_size(entries) == 0, do: state

  def put_attachments_loaded(state, entries) do
    existing = state.attachments

    {single_region, deltas} =
      Enum.reduce(entries, {nil, %{}}, fn {slot, {aid, _}}, {sr, dl} ->
        region = Attachments.region(slot)

        sr =
          case sr do
            nil -> region
            ^region -> region
            _ -> :multi
          end

        dl =
          case Map.fetch(existing, slot) do
            {:ok, {^aid, _}} ->
              dl

            {:ok, {old_aid, _}} ->
              dl
              |> Map.update({old_aid, region}, -1, &(&1 - 1))
              |> Map.update({aid, region}, 1, &(&1 + 1))

            :error ->
              Map.update(dl, {aid, region}, 1, &(&1 + 1))
          end

        {sr, dl}
      end)

    attachments = if map_size(existing) == 0, do: entries, else: Map.merge(existing, entries)

    attachment_regions =
      case single_region do
        :multi ->
          Enum.reduce(entries, state.attachment_regions, fn {slot, value}, index ->
            put_region_cell(index, Attachments.region(slot), slot, value)
          end)

        region ->
          Map.update(state.attachment_regions, region, entries, &Map.merge(&1, entries))
      end

    {regions, region_aids} =
      Enum.reduce(
        deltas,
        {Map.get(state, :aid_regions, %{}), Map.get(state, :attachment_region_aids, %{})},
        fn
          {{_aid, _region}, 0}, acc ->
            acc

          {{aid, region}, delta}, {ar, ra} ->
            {count_member(ar, aid, region, delta), count_member(ra, region, aid, delta)}
        end
      )

    %{state | attachments: attachments, attachment_regions: attachment_regions}
    |> Map.put(:aid_regions, regions)
    |> Map.put(:attachment_region_aids, region_aids)
  end

  @doc "删除附件槽，同步维护派生索引。"
  def drop_attachments(state, slots) do
    dropped = for slot <- slots, {:ok, value} <- [Map.fetch(state.attachments, slot)], do: {slot, value}
    marked = Enum.reduce(dropped, state, fn {slot, {aid, _}}, s ->
      s |> Pages.mark(Pages.slot_unit(slot)) |> Pages.wrote(Pages.slot_cell(slot)) |> Pages.touch({:aid, aid})
    end)
    %{marked | attachments: Map.drop(state.attachments, slots),
      attachment_regions: Enum.reduce(dropped, state.attachment_regions, fn {slot, _}, index ->
        drop_region_cell(index, Attachments.region(slot), slot)
      end)}
    |> Map.put(:aid_regions, aid_slots(state, dropped, -1))
    |> Map.put(:attachment_region_aids, region_aid_slots(state, dropped, -1))
  end

  # ---- structure 的片段索引（M2b，可由 structure 重建，不持久化）
  #
  # structure_pages：`{level, L0 页}` => 该片段里的格（level 坐标）。只由 put_structure/3 与 put_structure_loaded/3 写；页按片段写回与抽取。

  @doc "写一项 L1–L5 structure（nil 即删除），同步维护片段索引并判脏。缺字段的局部 state（单测夹具）也可用。"
  def put_structure(state, {level, cell} = key, grid) do
    page = {level, Pages.fragment_page(level, cell)}
    index = Map.get(state, :structure_pages, %{})
    state = Pages.mark(state, Pages.structure_unit(key))

    if grid == nil do
      Map.merge(state, %{structure: Map.delete(state.structure, key), structure_pages: unset(index, page, cell)})
    else
      Map.merge(state, %{structure: Map.put(state.structure, key, grid),
        structure_pages: Map.update(index, page, MapSet.new([cell]), &MapSet.put(&1, cell))})
    end
  end

  @doc "装页批量写入单个粗层片段的 L1–L5 structure 与片段索引：不判脏，语义与逐项 `put_structure/3` 严格等价。"
  def put_structure_loaded(state, _frag_key, entries) when map_size(entries) == 0, do: state

  def put_structure_loaded(state, frag_key, entries) do
    index = Map.get(state, :structure_pages, %{})

    if Enum.any?(entries, fn {_, grid} -> grid == nil end) do
      {structure, pages} =
        Enum.reduce(entries, {state.structure, index}, fn
          {{level, cell} = key, nil}, {st, sp} ->
            {Map.delete(st, key), unset(sp, {level, Pages.fragment_page(level, cell)}, cell)}

          {{level, cell} = key, grid}, {st, sp} ->
            page = {level, Pages.fragment_page(level, cell)}
            {Map.put(st, key, grid), Map.update(sp, page, MapSet.new([cell]), &MapSet.put(&1, cell))}
        end)

      Map.merge(state, %{structure: structure, structure_pages: pages})
    else
      structure = if map_size(state.structure) == 0, do: entries, else: Map.merge(state.structure, entries)
      cells = MapSet.new(entries, fn {{_level, cell}, _grid} -> cell end)
      pages = Map.update(index, frag_key, cells, &MapSet.union(&1, cells))
      Map.merge(state, %{structure: structure, structure_pages: pages})
    end
  end

  defp unset(index, page, cell) do
    case Map.fetch(index, page) do
      {:ok, cells} ->
        rest = MapSet.delete(cells, cell)
        if MapSet.size(rest) == 0, do: Map.delete(index, page), else: Map.put(index, page, rest)

      :error ->
        index
    end
  end

  @doc "锚点在这些L0区域内的全部附件槽，按槽确定排序。"
  def attachments_in_regions(state, regions),
    do: state |> attachment_region_tables(regions) |> Enum.flat_map(&Map.keys/1) |> Enum.sort()

  @doc "锚点在这些L0区域内且满足条件的附件槽；先筛选再按槽确定排序。"
  def attachments_in_regions(state, regions, keep?) do
    for table <- attachment_region_tables(state, regions), {slot, _} <- table, keep?.(slot) do
      slot
    end
    |> Enum.sort()
  end

  defp attachment_region_tables(state, regions),
    do: for(region <- Enum.uniq(regions), do: Map.get(state.attachment_regions, region, %{}))

  @doc """
  锚点可能投到这些 L1 父格上的附件 `{slot, value}`（按槽排序），供 `Attachments.l1_faces/2` 只看相关区域：
  面槽归父格 p 时锚点宏格在 2p..2p+2（另一侧支撑按锚点 −1 微格归属，多出 +2）。
  """
  def attachments_near_parents(state, parents) do
    regions = for {x, y, z} <- parents, dx <- 0..2, dy <- 0..2, dz <- 0..2, do: region_of({2 * x + dx, 2 * y + dy, 2 * z + dz})
    for slot <- attachments_in_regions(state, regions), do: {slot, Map.fetch!(state.attachments, slot)}
  end

  @doc "锚点在 L0 区域 core 及一宏格 ring 内可能出现的附件（本区与 26 邻区），供 `Attachments.extract/2` 只看相关区域。"
  def attachments_around_region(state, {rx, ry, rz}) do
    regions = for x <- (rx - 1)..(rx + 1), y <- (ry - 1)..(ry + 1), z <- (rz - 1)..(rz + 1), do: {x, y, z}
    Map.take(state.attachments, attachments_in_regions(state, regions))
  end

  @doc """
  足迹（`Attachments.macros/1`：锚点宏格与负侧支撑宏格）可能落在这些宏格上的附件 `{slot, value}`：
  取各格所在区与相邻区的槽，与逐槽比较全部附件得到的相交集合相同。
  """
  def attachments_touching(state, cells) do
    regions = cells |> Enum.map(&region_of/1) |> Enum.uniq()
    Map.take(state.attachments, attachments_in_regions(state,
      for({rx, ry, rz} <- regions, dx <- -1..1, dy <- -1..1, dz <- -1..1, do: {rx + dx, ry + dy, rz + dz})))
  end

  @doc "before 有、state 里被删或改了值的附件 `{槽, 提交前值}`（按槽排序）：只比较索引里子表不同的区域。"
  def changed_attachments(before, state) do
    for {region, slots} <- before.attachment_regions, (now = Map.get(state.attachment_regions, region, %{})) != slots,
        {slot, value} <- slots, Map.get(now, slot) != value do
      {slot, value}
    end
    |> Enum.sort()
  end

  @doc "before 有而 state 没有的附件槽（按槽排序）。"
  def dropped_attachments(before, state),
    do: for({slot, _} <- changed_attachments(before, state), not Map.has_key?(state.attachments, slot), do: slot)

  @doc "这些 L0 区域内的 refined 宏格。"
  def refined_in_regions(state, regions),
    do: Enum.reduce(regions, MapSet.new(), &MapSet.union(&2, MapSet.new(Map.keys(Map.get(state.refined_regions, &1, %{})))))

  @doc "提交前后槽不同的 refined 宏格：只在区域子表不同的区域里逐格比较（未写的区域子表与提交前是同一个值）。"
  def changed_refined_cells(before, state) do
    regions = Enum.uniq(Map.keys(before.refined_regions) ++ Map.keys(state.refined_regions))

    for region <- regions, (old = Map.get(before.refined_regions, region, %{})) != (new = Map.get(state.refined_regions, region, %{})),
        cell <- Enum.uniq(Map.keys(old) ++ Map.keys(new)), Map.get(old, cell) != Map.get(new, cell),
        do: cell
  end

  defp put_region_cell(index, region, cell, %RefinedSlots{count: 0}), do: drop_region_cell(index, region, cell)
  defp put_region_cell(index, region, cell, slots) when map_size(slots) == 0, do: drop_region_cell(index, region, cell)
  defp put_region_cell(index, region, cell, value), do: Map.update(index, region, %{cell => value}, &Map.put(&1, cell, value))

  defp drop_region_cell(index, region, cell) do
    case Map.fetch(index, region) do
      {:ok, cells} ->
        cells = Map.delete(cells, cell)
        if map_size(cells) == 0, do: Map.delete(index, region), else: Map.put(index, region, cells)

      :error ->
        index
    end
  end

  # placed_by 按 16³ 子块嵌套普通map；epochs独立由EpochChunk维护紧凑正文。
  # 放置归属读写只经这几个函数；日志与观察仍用平铺的 `格 => 值`。
  @doc "嵌套宏格表里某格的值。"
  def chunk_get(nested, cell, default \\ nil),
    do: nested |> Map.get(CollisionSource.chunk_coord(cell), %{}) |> Map.get(cell, default)

  @doc "写一格。"
  def chunk_put(nested, cell, value), do: put_region_cell(nested, CollisionSource.chunk_coord(cell), cell, value)

  @doc "删一格。"
  def chunk_delete(nested, cell), do: drop_region_cell(nested, CollisionSource.chunk_coord(cell), cell)

  @doc "并入平铺的 `格 => 值`。"
  def chunk_merge(nested, flat), do: Enum.reduce(flat, nested, fn {cell, value}, acc -> chunk_put(acc, cell, value) end)

  @doc "展开成平铺表；`box`（L0 区域坐标）给出时只取落在盒内的格，与 `PropertyObservation.contains?/2` 同一判定。"
  def chunk_flat(nested, box \\ nil),
    do: for({chunk, cells} <- nested, box == nil or CollisionSource.in_box?(chunk, box), kv <- cells, into: %{}, do: kv)


  @doc """
  refined 中这些宏格的 `{cell, slots}`，按格坐标排序的确定序（父稿 Q5，用户已批准）：按部件累加（浮点 HP 求和、代表格、
  观察格列表）不再依赖整表遍历次序——M2b 按需装页后驻留的 refined 随装页历史不同，整表次序也随之不同。
  """
  def in_refined_order(state, cells),
    do: for(cell <- Enum.sort(cells), {:ok, slots} <- [Map.fetch(state.refined, cell)], do: {cell, slots})

  defp slot_owners(%RefinedSlots{} = slots), do: RefinedSlots.owners(slots)
  defp slot_owners(slots), do: for({_, {_, owner}} <- slots, into: MapSet.new(), do: owner)

  defp index_owners(index, cell, added, removed) do
    index = Enum.reduce(added, index, fn owner, index -> index_cell(index, owner, cell, true) end)
    Enum.reduce(removed, index, fn owner, index -> index_cell(index, owner, cell, false) end)
  end

  defp index_cell(index, key, cell, true), do: Map.update(index, key, MapSet.new([cell]), &MapSet.put(&1, cell))

  defp index_cell(index, key, cell, false) do
    case Map.fetch(index, key) do
      {:ok, cells} ->
        cells = MapSet.delete(cells, cell)
        if MapSet.size(cells) == 0, do: Map.delete(index, key), else: Map.put(index, key, cells)

      :error ->
        index
    end
  end

  @doc "区域基底或 baseline source 的已解码载荷；读 source 时把解码结果缓存进 state。"
  def decoded(state, level, region) do
    key = {level, region}

    case Map.fetch(state.region_bases, key) do
      {:ok, payload} -> {:ok, payload, state}
      :error -> decoded_source(state, key)
    end
  end

  @doc "baseline source 的已解码载荷（经字节计权 LRU 缓存维护，避免探索路径无界增长）。"
  def decoded_source(state, {level, region} = key) do
    case VoxelRegion.World.DecodedCache.get(state, key) do
      {:ok, payload, state} ->
        {:ok, payload, state}

      {:miss, state} ->
        with {:ok, bytes, _header} <- state.source.read(state.source_state, level, region),
             {:ok, payload} <- Payload.decode(bytes) do
          {:ok, payload, VoxelRegion.World.DecodedCache.put(state, key, payload)}
        else
          {:error, reason} -> {:error, reason, state}
          other -> {:error, {:invalid_payload, other}, state}
        end
    end
  end

  @doc "某级 canonical 格的 `{material, skins}`：overlay 优先，其次区域基底与 baseline。"
  def cell_value(state, level, cell) do
    case Map.fetch(state.overlay, {level, cell}) do
      {:ok, value} ->
        {:ok, value, state}

      :error ->
        region = region_of(cell)

        case decoded(state, level, region) do
          {:ok, payload, state} ->
            {:ok, Payload.value(payload, Payload.local(region, cell)), state}

          {:error, :missing, state} ->
            {:error, :missing, state}

          {:error, reason, state} ->
            {:error, reason, state}
        end
    end
  end

  @doc "格所在的 64³ region 坐标。"
  defdelegate region_of(cell), to: VoxelRegion.Spatial

  @doc "向负无穷取整的整数除法。"
  def floor_div(a, b), do: div(a - rem(rem(a, b) + b, b), b)

  @doc "微格坐标处的实占用目标（refined 微格或整宏格）；空气与有限数量之上的空位为 nil。"
  def target_at(micro, state) do
    {:ok, target, state} = fetch_target_at(micro, state)
    {target, state}
  end

  @doc "判定归属实例是否走 Phase 3 局部格破坏（`granularity: 1`）而非整件血池（`granularity: 2`）。"
  def local_damage_owner?(state, owner) do
    case Map.get(state.instances, owner) do
      %{local_damage: true} -> true
      %{fine: fine} -> MmoContracts.Voxel.Fine.solid?(fine)
      _ -> false
    end
  end

  @doc """
  在调用方已确认驻留的页上读取实占用。空位返回 `{:ok, nil, state}`，
  基底读失败返回 `{:error, reason, state}`，保留读取缓存。
  """
  def fetch_target_at(micro, state) do
    {cell, slot} = Prefab.macro_slot(micro)

    with {:ok, slots} <- Map.fetch(state.refined, cell),
         {:ok, {material, {birth, _} = owner}} <- RefinedSlots.fetch(slots, slot) do
      granularity = if local_damage_owner?(state, owner), do: 1, else: 2

      {:ok,
       %{
         micro: micro,
         granularity: granularity,
         incarnation: birth,
         owner: owner,
         material: material
       }, state}
    else
      _ ->
        case VoxelRegion.World.Fine.solid_at(state, micro) do
          {:ok, material, {birth, _} = owner, brick_idx, mass_frac} ->
            {:ok,
             %{
               micro: micro,
               granularity: 1,
               incarnation: birth,
               owner: owner,
               material: material,
               fine_brick: brick_idx,
               mass_fraction: mass_frac
             }, state}

          :error ->
            if is_map_key(state.refined, cell) do
              {:ok, nil, state}
            else
              with {:ok, {material, _}, state} <- cell_value(state, 0, cell) do
                {cx, cy, cz} = cell

                target =
                  if material != 0 and
                       not (finite_material?(state, material) and Map.has_key?(state.liquid_units, cell) and
                              rem(div(slot, @micro), @micro) >=
                                div(state.liquid_units[cell] * @micro + liquid_capacity(state) - 1, liquid_capacity(state))),
                    do: %{
                      micro: {cx * @micro, cy * @micro, cz * @micro},
                      granularity: 0,
                      incarnation: EpochChunk.get(state.epochs, cell, 0),
                      owner: macro_owner(state, cell),
                      material: material
                    }

                {:ok, target, state}
              end
            end
        end
    end
  end

  @doc """
  提交前（before）这些宏格上实占目标（`target_at/2`）的 damage 行：未细分格的宏格行，refined 格逐槽的微格热节点行（granularity 1）
  与部件行（granularity 2，只取代表坐标落在这些格里的），以及 Fine64 Solid 活砖的 granularity 1 属性行。
  """
  def damage_rows_in(before, state, cells) do
    {keys, _} =
      Enum.reduce(cells, {MapSet.new(), %{before | decoded: Map.merge(state.decoded, before.decoded)}}, fn cell, {keys, at} ->
        ref_slots = Map.fetch(before.refined, cell)
        fine_slots = VoxelRegion.World.Fine.solid_slots_at(before, cell)

        cond do
          ref_slots != :error or map_size(fine_slots) > 0 ->
            keys =
              case ref_slots do
                {:ok, slots} ->
                  for {slot, {material, {birth, _} = owner}} <- slots,
                      key <- [{1, Prefab.micro_coord(cell, slot), birth, owner, material}, {2, owner}],
                      into: keys,
                      do: key

                :error ->
                  keys
              end

            keys =
              for {slot, {material, {birth, _} = owner}} <- fine_slots,
                  into: keys,
                  do: {1, Prefab.micro_coord(cell, slot), birth, owner, material}

            {keys, at}

          true ->
            case target_at(cell |> Tuple.to_list() |> Enum.map(&(&1 * @micro)) |> List.to_tuple(), at) do
              {nil, at} -> {keys, at}
              {target, at} -> {MapSet.put(keys, Damage.key(target)), at}
            end
        end
      end)

    for key <- Enum.sort(keys), {:ok, row} <- [Map.fetch(before.damage, key)], MapSet.member?(cells, Damage.macro(row)), do: row
  end

  @doc "目标当前的属性记录：已有稀疏记录合并目标身份，否则按目录、环境与实占用派生默认记录。"
  def property_state(state, target, component_hp \\ nil) do
    m = Map.fetch!(state.properties.materials, target.material)

    row =
      case Map.fetch(state.damage, Damage.key(target)) do
        {:ok, t} ->
          Map.merge(t, target)
          |> Map.merge(%{seq: state.seq, request_id: 0, defense: m["defense"] * 1.0})

        :error ->
          hp =
            case target.granularity do
              2 ->
                if is_nil(component_hp), do: component_max_hp(state, target.owner), else: component_hp

              3 ->
                if is_nil(component_hp), do: attachment_max_hp(state, target), else: component_hp

              4 ->
                m["max_hp_per_macro"] *
                  VoxelRegion.ThermalAttachments.volume(
                    Attachments.slot(target),
                    state.properties
                  )

              0 ->
                Damage.max_hp(m, 0) * finite_volume(state, target)

              1 ->
                Damage.max_hp(m, 1) * Map.get(target, :mass_fraction, 1.0)

              g ->
                Damage.max_hp(m, g)
            end

          row =
            Map.merge(target, %{
              seq: state.seq,
              request_id: 0,
              hp: hp,
              max_hp: hp,
              defense: m["defense"] * 1.0,
              digest: state.properties.digest,
              flags: 0
            })

          if state.thermal && target.granularity in [0, 4] &&
               Map.has_key?(m, "heat_capacity_per_macro"),
             do: Map.put(row, :temperature_kelvin, ambient_at(state, Damage.macro(target))),
             else: row
      end

    # 整件 HP 记录上的环境值仅声明附件默认温度；命中槽的确认温度由 granularity 4 覆盖。
    row =
      if state.thermal && target.granularity == 3 && Map.has_key?(m, "heat_capacity_per_macro"),
        do: Map.put(row, :temperature_kelvin, ambient_at(state, Damage.macro(target))),
        else: row

    attach_anima(state, target, row)
  end

  @doc """
  从唯一真值 `state.anima` 派生整宏格的灵炁三元组并附到属性行（Hello 47 `0x7E` 后缀）。
  仅在灵炁场已启用（`state.magic.anima != nil`）且目标为未细分整宏格（`granularity == 0`）时附加；
  未启用灵炁场时原样返回，确保既有无灵炁测试与旧世界零改动。
  """
  def attach_anima(%{magic: %{anima: params}} = state, %{granularity: 0} = target, row)
      when params != nil do
    cell = Damage.macro(target)
    mu = Damage.anima_capacity(state.properties, target.material)
    rest_j = VoxelRegion.AnimaField.rest_j(params, mu) * 1.0

    case Map.fetch(Map.get(state, :anima, %{}), cell) do
      {:ok, %{a_j: a, at_us: at}} ->
        Map.merge(row, %{anima_j: a * 1.0, anima_at_us: at, anima_rest_j: rest_j})

      :error ->
        Map.merge(row, %{anima_j: rest_j, anima_at_us: 0, anima_rest_j: rest_j})
    end
  end

  def attach_anima(_state, _target, row), do: row

  @doc "部件全部微格的最大 HP 之和。"
  def component_max_hp(state, owner) do
    for cell <- micro_owner_cells(state, MapSet.new([owner])),
        {_, {material, id}} <- Map.fetch!(state.refined, cell),
        id == owner,
        reduce: 0.0 do
      hp -> hp + Damage.max_hp(Map.fetch!(state.properties.materials, material), 1)
    end
  end

  @doc "同一附件实例占用的全部槽。"
  def attachment_slots(state, id), do: for({slot, {^id, _}} <- state.attachments, do: slot)

  @doc "附件整件最大 HP，按实例槽的材料量折算；slots 缺省为该实例当前全部槽。"
  def attachment_max_hp(state, target, slots \\ nil),
    do:
      state.properties.materials[target.material]["max_hp_per_macro"] *
        Attachments.units(slots || attachment_slots(state, target.incarnation), state.properties) /
        (@micro * @micro * @micro * state.material_units_per_micro)

  @doc "两个目标是否为同一实占用身份（坐标、实例、归属、材质）。"
  def same_target?(a, b),
    do:
      Enum.all?(
        [:micro, :incarnation, :owner, :material],
        &(Map.fetch!(a, &1) == Map.fetch!(b, &1))
      )

  # 脚下宏格：position 是胶囊中心，feet = 中心下移半高；+0.5 容忍贴地 skin（同 NPC Body 的脚格约定）。
  # 施法留热与走火只能作为未细分宏格的有限热源落地；脚下不是这样的格（腾空、细分构件、空气）时拒绝施放。
  @doc "角色脚下的未细分热宏格；主世界为空且角色携带外部实体域落脚点时按目录热容复核。脚下不是这样的格时 `{:error, :no_footing, state}`。"
  def foot_target(state, actor) do
    {fx, fy, fz} = actor.feet
    {x, y, z} = cell = {floor(fx), floor(fy + 0.5) - 1, floor(fz)}

    case target_at({x * @micro + 4, y * @micro, z * @micro + 4}, state) do
      {%{granularity: 0} = foot, state} ->
        if heat_node?(state, foot), do: {:ok, foot, state}, else: {:error, :no_footing, state}

      {nil, state} ->
        external_foot_target(state, actor, cell)

      {_, state} ->
        {:error, :no_footing, state}
    end
  end

  defp external_foot_target(
         state,
         %{floating_island_foot: %{material: material, main_cell: {x, y, z} = cell, writable: writable?}},
         cell
       )
       when is_integer(material) and material != 0 and is_boolean(writable?) do
    foot = %{
      micro: {x * @micro, y * @micro, z * @micro},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: material,
      external_domain: true,
      external_writable: writable?
    }

    if heat_node?(state, foot), do: {:ok, foot, state}, else: {:error, :no_footing, state}
  end

  defp external_foot_target(state, _actor, _cell), do: {:error, :no_footing, state}

  @doc "目录材质是否有热容量。"
  def heat_node?(%{properties: nil}, %{material: m}), do: is_integer(m) and m != 0

  def heat_node?(state, target),
    do: is_number(state.properties.materials[target.material]["heat_capacity_per_macro"])

  @doc "燃烧与燃料计算用的目标体积（宏格按有限数量折算）。"
  def combustion_volume(state, %{granularity: 4} = target),
    do: VoxelRegion.ThermalAttachments.volume(Attachments.slot(target), state.properties)

  def combustion_volume(state, target),
    do: Damage.volume(target.granularity) * finite_volume(state, target) * Map.get(target, :mass_fraction, 1.0)

  @doc "材质是否启用相态。"
  def phase_material?(s,m), do: s.properties != nil and Phase.enabled?(s.properties.materials[m])

  @doc "目标是否为相态宏格。"
  def phase_target?(s,t), do: t.granularity == 0 and phase_material?(s,t.material)

  # 格所在气候区的环境温度：未记录格的默认温度、相变天然温度、静止判据与显热参考（VoxelRegion.Climate.air_k/2）。
  @doc "宏格所在气候区的空气温度。"
  def ambient_at(s, cell), do: VoxelRegion.Climate.air_k(s.thermal.config, cell)

  # R8-07 散体：目录 loose_threshold_units 即可倾倒；格有数量记录（liquid_units 条目）才是散体，天然地形与建造格静止。
  @doc "材质是否为可倾倒散体。"
  def loose_material?(s,m), do: s.properties != nil and Map.has_key?(Map.get(s.properties.materials,m,%{}),"loose_threshold_units")

  @doc "目标是否为带数量记录的散体宏格。"
  def loose_cell?(s,t), do: t.granularity == 0 and loose_material?(s,t.material) and Map.has_key?(s.liquid_units,Damage.macro(t))

  # 数量记录决定实占用高度（射线、热几何按填充高度截断）的材料。
  @doc "材质的实占用高度是否由数量记录决定。"
  def finite_material?(s,m), do: phase_material?(s,m) or loose_material?(s,m)

  # 有限宏格：相态宏格与有数量记录的散体；其能量、完整度、燃料随数量搬运。
  @doc "目标是否为有限宏格（相态宏格或带数量记录的散体）。"
  def finite_target?(s,t), do: phase_target?(s,t) or loose_cell?(s,t)

  # 唯一的有限体积：宏格有数量记录时为 q / 单格容量，其余（无记录的满宏格、微格、附件）为 1；
  # 用于最大 HP、热采样、燃烧燃料与功率、转化体积和回收。数量按宏格存储（与液体相同），refined 宏格不带数量。
  @doc "目标的有限体积比例（有数量记录的宏格为 q / 单格容量，其余为 1）。"
  def finite_volume(s,%{granularity: 0}=t),
    do: Map.get(s.liquid_units,Damage.macro(t),liquid_capacity(s))/liquid_capacity(s)

  def finite_volume(_s,_t), do: 1.0

  @doc "单个宏格的数量容量。"
  def liquid_capacity(state), do: state.material_units_per_micro * @micro * @micro * @micro

  # ---- 灵炁场有效聚灵系数 μ_eff 与静息移位（唯一实现，决策稿 §2.1、§2.3）

  @doc "宏格有效聚灵系数 μ_eff：细化宏格或无属性目录取 1.0，未细分整宏格取材料 `anima_capacity`（缺省 1.0）。"
  def anima_mu(%{properties: nil} = state, _cell), do: {1.0, state}

  def anima_mu(state, cell) do
    if Map.has_key?(state.refined, cell) do
      {1.0, state}
    else
      with {:ok, {material, _}, state} <- cell_value(state, 0, cell) do
        {Damage.anima_capacity(state.properties, material), state}
      end
    end
  end

  @doc "批量求宏格有效聚灵系数 `%{cell => mu}`（去重遍历，保留基线解码缓存）。"
  def anima_mu_map(state, cells) do
    case fetch_anima_mu_map(state, cells) do
      {:ok, map, state} -> {map, state}
      {:error, reason} -> raise ArgumentError, "anima_mu_unavailable reason=#{inspect(reason)}"
    end
  end

  @doc "跨页取能时返回缺失格与源错误，由事务调用者决定是否提交。"
  def fetch_anima_mu_map(state, cells) do
    Enum.reduce_while(Enum.uniq(cells), {:ok, %{}, state}, fn cell, {:ok, acc, s} ->
      case anima_mu(s, cell) do
        {mu, s} -> {:cont, {:ok, Map.put(acc, cell, mu), s}}
        {:error, reason, _} -> {:halt, {:error, {:anima_cell, cell, reason}}}
      end
    end)
  end

  @doc """
  提交前核对变动宏格的 `μ_eff` 变化并应用静息移位（灵炁归空间格不归材料实例，保持 A 不变）。
  未启用灵炁场、无变动格或全部格 `μ_eff` 未变（普通 μ = 1 材料互换）时零开销，不写记录、返回 `{state, %{}}`。
  """
  def apply_anima_rest_shifts(_before, %{magic: nil} = state, _cells), do: {state, %{}}
  def apply_anima_rest_shifts(_before, %{magic: %{anima: nil}} = state, _cells), do: {state, %{}}
  def apply_anima_rest_shifts(_before, state, []), do: {state, %{}}

  def apply_anima_rest_shifts(before, state, cells) do
    # 借用本笔已解码的不可变源基线，避免对提交前状态重复解码。
    before_read = %{before | decoded: Map.merge(state.decoded, before.decoded)}

    {shifts, _before_read, state} =
      cells
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reduce({[], before_read, state}, fn cell, {shifts, b, s} ->
        {old_mu, b} = anima_mu(b, cell)
        {new_mu, s} = anima_mu(s, cell)
        if old_mu == new_mu, do: {shifts, b, s}, else: {[{cell, old_mu, new_mu} | shifts], b, s}
      end)

    case shifts do
      [] ->
        {state, %{}}

      shifts ->
        now_us = MmoContracts.ServerTime.server_us(state.server_clock)

        change =
          VoxelRegion.AnimaField.shift_rest(
            state.anima,
            Enum.reverse(shifts),
            state.magic.anima,
            now_us
          )

        ledger =
          Map.merge(state.anima_ledger, %{
            field_background_j:
              Map.get(state.anima_ledger, :field_background_j, 0.0) + change.background_j,
            anima_rest_shift_j:
              Map.get(state.anima_ledger, :anima_rest_shift_j, 0.0) + change.rest_shift_j
          })

        next = %{
          state
          | anima: VoxelRegion.AnimaField.apply_delta(state.anima, change.delta),
            anima_ledger: ledger
        }

        {next, %{anima: change.delta, anima_ledger: ledger}}
    end
  end
end
