defmodule VoxelRegion.World.Pages do
  @moduledoc """
  全局系统功能（M2a 页表 + M2b 按需装页，`docs/10-active/voxel-authority/2026-10-24-world-region-paging/m2a-page-store.md`、
  `m2b-on-demand-pages.md`）：页的归属、页索引、脏单元判定与装页接纳。只派生，不持久，不是第二真值。

  **单元**（写回与抽取的最小粒度）：
  - `{:chunk, 段, 子块}`：L0 逐格段按 16³ 子块（`CollisionSource.chunk_coord/1`）——overlay、refined、attachments（按锚点宏格）、
    liquid_units、liquid_active、epochs、placed_by、macro_owners、sources、damage（g=0/1/4，按 `Damage.macro/1`）、
    anima（灵炁场 S1：偏离静息的宏格记录）；
  - `{:page, 段, {level, region}}`：`:base`（`region_bases`）、`:coarse_overlay`（L1+ 稀疏格）、`:identity`（L0 页：home 在本页的实例、
    有主附件 id 与 g=2/3 属性行）、`:covers`（M2b：home 在本页的根实例的整树覆盖页集合）、`:activity`（M2b：本页是否有进行中的过程）；
  - `{:fragment, 段, {level, L0 页}}`（M2b，拆分稿 §5 e 的 `(level, L0 页)` 行键）：`:structure`（L1–L5 structure 中格落在该 L0 页的项）、
    `:canopy`（该 L0 页的树冠片段，`Canopy.fragments/2`）；
  - `{:locator, {kind, a, b}}`（M2b）：身份定位行（实例 kind 1、有主附件 kind 2 → 根与根 home），只插入。
  - `{:world_state, 域, 实体键}`：每角色的库存与装备、每作品的授权各自成行，不参与空间页驻留。
  全局账每个切点整行写，不进脏集。

  **判脏**分三类，在线提交与启动回放同一规则：
  1. 唯一写入口登记：`Edits.put_overlay`、`Canonical.put_refined / put_attachments / drop_attachments / put_liquid / put_macro_owner / put_structure`、
     `Log.rebase_region`、`Canopy.refresh` 各自调用 `mark/2`（失败意图的 state 被丢弃，登记随之丢弃）；
  2. 事务自带的键（`remember/2`）：epochs、placed_by、property_states、anima、物品、装备与授权——日志回放本来就要求事务完整描述它们；
  3. 整表值与上次记住的值按引用比较（`remember/2`）：instances、attachment_owners、liquid_active、thermal.sources。
     `append_log` 只在日志副本里写实例 / 归属增量，在线事务不带，所以不按事务字段判（评审 R1）。
  覆盖页集合由写入口登记的“碰过的身份”（`touch/2`）在 `remember/2` 里按根重算，变了才判脏；活动单元在开切点时按本批涉及的页补入（`with_activity/1`）。
  热步在消息间写回的逐格属性先经 `index_live_damage/2` 补齐同一查询索引，让窗口按键取当前值；
  不提前登记脏单元，正式提交仍经 `remember/2` 判脏与删除成员。

  **装页**（M2b `adopt/4`）：接纳的页经同一写入口装入、恢复 `snapshots`、增量补页索引与 `remembered`，不判脏；
  再按“驻留闭合”（实例树完整）给出后续要装的页与要定位的身份。
  """
  alias VoxelRegion.{
    Attachments,
    CollisionSource,
    Combustion,
    Damage,
    LogProjection,
    Prefab,
    ThermalWork
  }

  alias VoxelRegion.World.{Canonical, Edits, Items, PageCodec, Payloads}
  import VoxelRegion.World.Canonical, only: [region_of: 1]
  import MmoContracts.Economy, only: [is_character_id: 1, valid_stack?: 1]
  import Bitwise

  @remembered [:instances, :attachment_owners, :liquid_active, :sources]
  @max_level VoxelRegion.Spatial.max_level()
  true = VoxelRegion.Spatial.region_size() == 64 and VoxelRegion.Spatial.chunk_size() == 16

  @doc "空索引：World 构造时放入；回放经 `remember/2` 增量建满。"
  def new,
    do: %{
      damage_home: %{},
      unit_damage: %{},
      instance_home: %{},
      home_instances: %{},
      aid_home: %{},
      home_aids: %{},
      children: %{},
      covers: %{},
      fine_refs: %{},
      fine: VoxelRegion.World.Fine.empty_index(),
      char_item_stacks: %{},
      legacy_world_state: false,
      remembered: Map.new(@remembered, &{&1, nil})
    }

  @doc "热步写回后补齐逐格属性的查询索引；不提前判脏，提交仍由 remember/2 登记。整件属性直接按身份查找。"
  def index_live_damage(state, keys) do
    unit_damage =
      Enum.reduce(keys, state.pages.unit_damage, fn
        {g, {mx, my, mz}, _, _, _} = key, acc when g in [0, 1, 4] ->
          # 逐格键含完整空间身份，单元由微格坐标静态唯一决定（bsr 7 = 8 微格 × 16 宏格），不再冗余写入 damage_home。
          if Map.has_key?(state.damage, key) do
            unit = {:chunk, :damage, {bsr(mx, 7), bsr(my, 7), bsr(mz, 7)}}

            case acc do
              %{^unit => set} ->
                if MapSet.member?(set, key),
                  do: acc,
                  else: Map.put(acc, unit, MapSet.put(set, key))

              _ ->
                Map.put(acc, unit, MapSet.new([key]))
            end
          else
            acc
          end

        _, acc ->
          acc
      end)

    %{state | pages: %{state.pages | unit_damage: unit_damage}}
  end

  @doc "登记一个脏单元（写入口调用）。缺 `page_dirty` 的局部 state（单测夹具）也可用。"
  def mark(state, unit),
    do: Map.update(state, :page_dirty, MapSet.new([unit]), &MapSet.put(&1, unit))

  @doc """
  登记本笔写到的 L0 宏格：授权写集，提交时由 `VoxelRegion.Access.authorize_writes/3` 判定。
  与 `mark/2` 由同一批写入口调用；每笔提交后清空（`Log.remember_entry/2`），装页接纳不算写（`install/3` 恢复原值）。
  """
  def wrote(state, cell),
    do: Map.update(state, :written, MapSet.new([cell]), &MapSet.put(&1, cell))

  @doc "登记本笔碰过的身份（实例 id 或 `{:aid, aid}`）：`remember/2` 按根重算覆盖页集合。"
  def touch(state, id),
    do: Map.update(state, :owners_touched, MapSet.new([id]), &MapSet.put(&1, id))

  @doc "宏格所在逐格段子块。"
  def cell_unit(segment, cell), do: {:chunk, segment, CollisionSource.chunk_coord(cell)}

  @doc "附件槽归锚点宏格的子块（`attachments.ex:34`：事实归 anchor 所在 core）。"
  def slot_unit(slot), do: cell_unit(:attachments, slot_cell(slot))

  @doc "附件槽的锚点宏格。"
  def slot_cell(slot), do: elem(Prefab.macro_slot(elem(slot, 2)), 0)

  @doc "某级稀疏格的单元：L0 进逐格子块，L1+ 进该级页。"
  def overlay_unit(0, cell), do: cell_unit(:overlay, cell)
  def overlay_unit(level, cell), do: {:page, :coarse_overlay, {level, region_of(cell)}}

  @doc "L1–L5 一格（该级坐标）所在的 L0 页：粗层片段的行键 `(level, L0 页)`。"
  def fragment_page(level, {x, y, z}), do: region_of({x <<< level, y <<< level, z <<< level})

  @doc "L0 页在 `level` 级所属的粗层页区域。"
  def coarse_region(level, {x, y, z}), do: {x >>> level, y >>> level, z >>> level}

  @doc "structure 项 `{level, cell}` 的片段单元。"
  def structure_unit({level, cell}),
    do: {:fragment, :structure, {level, fragment_page(level, cell)}}

  @doc "实例的 home：anchor（微格）所在宏格的 L0 区域。"
  def instance_home(%{anchor: anchor}), do: region_of(elem(Prefab.macro_slot(anchor), 0))

  @doc "定位行的身份键：实例 `{1, birth, occurrence}`，附件 `{2, aid, 0}`。"
  def locator_key({:aid, aid}), do: {2, aid, 0}
  def locator_key({birth, occurrence}), do: {1, birth, occurrence}

  # ---- 驻留（M2b）

  @doc "页是否驻留（`:all` = 内存即全部真值）。"
  def resident?(%{resident: :all}, _key), do: true
  def resident?(%{resident: resident}, key), do: MapSet.member?(resident, key)

  @doc "粗层片段 `(level, L0 页)` 是否驻留：L0 页或该级粗层页之一驻留。"
  def fragment_resident?(state, level, page),
    do: resident?(state, {0, page}) or resident?(state, {level, coarse_region(level, page)})

  @doc "L0 区域键连同它们在 L1–L5 的粗层祖页（与 `Edits.edit_keys/1` 同一归属）：会做几何提交的入口，逐级归约读写这些粗层页。"
  def with_ancestors(keys),
    do:
      Enum.uniq(
        for(
          {0, page} = key <- keys,
          level <- 0..@max_level,
          do: if(level == 0, do: key, else: {level, coarse_region(level, page)})
        ) ++
          Enum.reject(keys, &match?({0, _}, &1))
      )

  @doc """
  身份在内存且所在实例树闭合（父链到根都在、根的覆盖页都已驻留）；附件 id 看其 owner。不闭合的（孤儿）仍要定位补根。
  """
  def tree_complete?(state, {:aid, aid}) do
    case Map.get(state.attachment_owners, aid) do
      {owner, _} -> tree_complete?(state, owner)
      nil -> false
    end
  end

  def tree_complete?(state, id) do
    case chain_root(state.instances, id) do
      nil ->
        false

      root ->
        Enum.all?(Map.get(state.pages.covers, root, MapSet.new()), &resident?(state, {0, &1}))
    end
  end

  @doc """
  装页任务按已读的 PG 行求树闭包（纯函数，任务进程里用）：`closure_add/2` 只并入本轮新读的单元（增量，评审后统筹第四轮），
  `closure_next/4` 给出还缺的 `{页, 身份}`。身份 = 页上引用的实例 / 附件 id 与已读实例的父 id，去掉已读到记录的与已问过的；
  页 = 定位到的根 home 与已读根记录的覆盖页，去掉已读的页。World 的 `need` 再滤掉内存里已闭合的身份与已驻留页。
  """
  def closure_new,
    do: %{
      records: MapSet.new(),
      aids: MapSet.new(),
      covers: MapSet.new(),
      referenced: MapSet.new()
    }

  def closure_add(c, units) do
    Enum.reduce(units, c, fn
      {{:page, :identity, _}, v}, c ->
        parents =
          for {_, record} <- v.instances,
              (p = Map.get(record, :parent_id, {0, 0})) != {0, 0},
              do: p

        fine_refs = Map.get(v, :fine_refs, [])

        %{
          c
          | records: Enum.into(Map.keys(v.instances), c.records),
            aids: Enum.into(Map.keys(v.attachment_owners), c.aids),
            referenced: Enum.into(parents, Enum.into(fine_refs, c.referenced))
        }

      {{:page, :covers, _}, v}, c ->
        %{
          c
          | covers: Enum.reduce(v, c.covers, fn {_, pages}, acc -> MapSet.union(acc, pages) end)
        }

      {{:chunk, :refined, _}, cells}, c ->
        %{
          c
          | referenced:
              Enum.reduce(cells, c.referenced, fn {_, slots}, acc ->
                VoxelRegion.RefinedSlots.owners_into(slots, acc)
              end)
        }

      {{:chunk, :macro_owners, _}, cells}, c ->
        %{c | referenced: Enum.into(Map.values(cells), c.referenced)}

      {{:chunk, :attachments, _}, slots}, c ->
        %{c | referenced: Enum.into(for({_, {aid, _}} <- slots, do: {:aid, aid}), c.referenced)}

      _, c ->
        c
    end)
  end

  def closure_next(c, located, have, asked) do
    ids = for id <- c.referenced, not known_in(c, id), not MapSet.member?(asked, id), do: id
    homes = for {_, %{home: home}} <- located, do: home

    pages =
      for page <- Enum.uniq(MapSet.to_list(c.covers) ++ homes),
          not MapSet.member?(have, {0, page}),
          do: {0, page}

    {pages, ids}
  end

  defp known_in(c, {:aid, aid}), do: MapSet.member?(c.aids, aid)
  defp known_in(c, id), do: MapSet.member?(c.records, id)

  @doc "同级 27 邻页（含自身）：区域载荷的 core 与 ring 读这些页。先对输入去重，避免多窗口重叠造成 27× 重复枚举。"
  def expand(keys) do
    for {level, {x, y, z}} <- Enum.uniq(keys),
        dx <- -1..1,
        dy <- -1..1,
        dz <- -1..1,
        uniq: true,
        do: {level, {x + dx, y + dy, z + dz}}
  end

  @doc "驻留需求按既有整树/附件归属闭合；未知身份显式失败，不能把半棵树当空。"
  def residency_closure(state, keys, ids),
    do: close_residency(state, MapSet.new(keys), MapSet.new(), MapSet.new(), ids)

  defp close_residency(state, keys, seen_pages, seen_ids, extra_ids) do
    fresh = MapSet.difference(keys, seen_pages)

    # 每页只读 O(唯一归属数) 的派生索引，并跳过前轮已闭合的身份，不再对单页十万级宏格做列表展开与 Enum.uniq。
    candidates =
      Enum.reduce(
        fresh,
        Enum.reduce(extra_ids, MapSet.new(), &maybe_put_unseen(&2, &1, seen_ids)),
        fn
          {0, page}, acc ->
            acc
            |> put_unseen_enum(Map.get(state.pages.home_instances, page, []), seen_ids)
            |> put_unseen_enum(Map.get(Map.get(state.pages, :fine_refs, %{}), page, []), seen_ids)
            |> put_unseen_enum(
              Map.keys(Map.get(state.refined_region_owners, page, %{})),
              seen_ids
            )
            |> put_unseen_enum(page_macro_owners(state, page), seen_ids)
            |> put_unseen_attachment_aids(state, page, seen_ids)

          _, acc ->
            acc
        end
      )

    roots_result =
      Enum.reduce_while(candidates, {:ok, MapSet.new()}, fn id, {:ok, roots} ->
        instance =
          case id do
            {:aid, aid} ->
              case state.attachment_owners[aid] do
                {owner, _} -> owner
                nil -> nil
              end

            id ->
              id
          end

        case instance && chain_root(state.instances, instance) do
          nil -> {:halt, {:error, {:identity_not_resident, id}}}
          root -> {:cont, {:ok, MapSet.put(roots, root)}}
        end
      end)

    with {:ok, roots} <- roots_result do
      seen_ids = MapSet.union(seen_ids, candidates)

      keys =
        Enum.reduce(roots, keys, fn root, acc ->
          Enum.reduce(Map.get(state.pages.covers, root, []), acc, &MapSet.put(&2, {0, &1}))
        end)

      seen_pages = MapSet.union(seen_pages, fresh)

      if MapSet.subset?(keys, seen_pages),
        do: {:ok, keys},
        else: close_residency(state, keys, seen_pages, seen_ids, [])
    end
  end

  defp maybe_put_unseen(acc, id, seen_ids) do
    if MapSet.member?(seen_ids, id), do: acc, else: MapSet.put(acc, id)
  end

  defp put_unseen_enum(acc, enum, seen_ids) do
    Enum.reduce(enum, acc, &maybe_put_unseen(&2, &1, seen_ids))
  end

  defp put_unseen_attachment_aids(acc, state, page, seen_ids) do
    Enum.reduce(page_attachment_aids(state, page), acc, fn aid, a ->
      case state.attachment_owners[aid] do
        {owner, _} ->
          if MapSet.member?(seen_ids, owner) or MapSet.member?(a, owner),
            do: a,
            else: maybe_put_unseen(a, {:aid, aid}, seen_ids)

        nil ->
          a
      end
    end)
  end

  defp page_macro_owners(state, page) do
    case Map.fetch(state, :macro_region_owners) do
      {:ok, index} -> Map.keys(Map.get(index, page, %{}))
      :error -> state.macro_owner_regions |> Map.get(page, %{}) |> Map.values()
    end
  end

  defp page_attachment_aids(state, page) do
    case Map.fetch(state, :attachment_region_aids) do
      {:ok, index} -> Map.keys(Map.get(index, page, %{}))
      :error -> for {_, {aid, _}} <- Map.get(state.attachment_regions, page, %{}), do: aid
    end
  end

  @doc "脏/冻结单元对页的投影；共享粗层片段同时阻止两个表示owner退休。"
  def units_pages(state, units) do
    Enum.flat_map(units, fn
      {:world_state, _, _} ->
        []

      {:chunk, _, chunk} ->
        [{0, chunk_region(chunk)}]

      {:page, _, key} ->
        [key]

      {:fragment, _, {level, page}} ->
        [{0, page}, {level, coarse_region(level, page)}]

      {:locator, _} = unit ->
        case extract(state, unit) do
          nil -> []
          %{home: home} -> [{0, home}]
        end
    end)
    |> Enum.uniq()
  end

  @doc "全量迁移首次发布后的有限驻留页；只在:all转有限表示时枚举一次。"
  def loaded_keys(state) do
    (units_pages(state, units(state)) ++
       Map.keys(state.decoded) ++
       MapSet.to_list(state.snapshots) ++
       Map.keys(state.served_headers) ++ Enum.map(Map.keys(state.liquid_adopted), &{0, &1}))
    |> MapSet.new()
  end

  @doc "持久存储全部可见行键（`backend.page_keys/1`）映射到可读页键集合，与 `PageStore.read_pages/4` 选行规则一一对应。"
  def persisted_keys(raw_keys) do
    fragments = MapSet.new(fragment_codes())

    Enum.reduce(raw_keys, MapSet.new(), fn
      {0, region, _segment}, acc ->
        MapSet.put(acc, {0, region})

      {level, region, segment}, acc ->
        if MapSet.member?(fragments, segment) do
          acc |> MapSet.put({0, region}) |> MapSet.put({level, coarse_region(level, region)})
        else
          MapSet.put(acc, {level, region})
        end
    end)
  end

  @doc "批量退休已证明可退的内存表示；不走业务删除、不判脏、不删除持久页或定位行。"
  def retire(state, keys) do
    resident = MapSet.difference(state.resident, keys)
    l0 = for {0, page} <- keys, into: MapSet.new(), do: page
    region_keys = MapSet.to_list(keys)

    cells =
      for page <- l0,
          cell <- Map.keys(Map.get(state.refined_regions, page, %{})),
          into: MapSet.new(),
          do: cell

    refined_ids =
      for page <- l0,
          owner <- Map.keys(Map.get(state.refined_region_owners, page, %{})),
          into: MapSet.new(),
          do: owner

    macros =
      for page <- l0,
          cell <- Map.keys(Map.get(state.macro_owner_regions, page, %{})),
          into: MapSet.new(),
          do: cell

    macro_ids =
      for page <- l0, owner <- page_macro_owners(state, page), into: MapSet.new(), do: owner

    liquids = for page <- l0, cell <- Map.keys(Map.get(state.liquid_regions, page, %{})), do: cell

    slots =
      for page <- l0, slot <- Map.keys(Map.get(state.attachment_regions, page, %{})), do: slot

    slot_aids =
      for page <- l0, aid <- page_attachment_aids(state, page), into: MapSet.new(), do: aid

    instances =
      for page <- l0, id <- Map.get(state.pages.home_instances, page, MapSet.new()), do: id

    aids = for page <- l0, aid <- Map.get(state.pages.home_aids, page, MapSet.new()), do: aid

    # overlay_regions同时索引邻页ring；只退休core归本页的值，邻页索引仍由存活core拥有。
    overlay =
      for {level, page} = key <- keys,
          cell <- Map.get(state.overlay_regions, key, MapSet.new()),
          region_of(cell) == page,
          do: {level, cell}

    dropped_overlay =
      Enum.group_by(overlay, &elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {level, cells} -> {level, MapSet.new(cells)} end)

    overlay_neighbors =
      overlay
      |> Enum.map(fn {level, cell} -> {level, region_of(cell)} end)
      |> Enum.uniq()
      |> expand()

    overlay_regions =
      Enum.reduce(
        Map.take(state.overlay_regions, overlay_neighbors),
        state.overlay_regions,
        fn {{level, _} = key, cells}, index ->
          remaining = MapSet.difference(cells, Map.get(dropped_overlay, level, MapSet.new()))

          if MapSet.size(remaining) == 0,
            do: Map.delete(index, key),
            else: Map.put(index, key, remaining)
        end
      )

    chunks =
      for {x, y, z} <- l0,
          dx <- 0..3,
          dy <- 0..3,
          dz <- 0..3,
          do: {x * 4 + dx, y * 4 + dy, z * 4 + dz}

    damage_units =
      (Enum.map(chunks, &{:chunk, :damage, &1}) ++ Enum.map(l0, &{:page, :identity, {0, &1}}))
      |> Enum.filter(&Map.has_key?(state.pages.unit_damage, &1))

    damage = for unit <- damage_units, id <- Map.fetch!(state.pages.unit_damage, unit), do: id
    owners = subtract_cells(state.refined_owners, cells, refined_ids)
    macro_owners = subtract_cells(state.macro_owner_cells, macros, macro_ids)

    aid_regions =
      Enum.reduce(slot_aids, state.aid_regions, fn aid, index ->
        remaining = Map.drop(Map.fetch!(index, aid), MapSet.to_list(l0))

        if map_size(remaining) == 0,
          do: Map.delete(index, aid),
          else: Map.put(index, aid, remaining)
      end)

    fragments =
      (Map.keys(state.structure_pages) ++ Map.keys(state.canopy))
      |> Enum.uniq()
      |> Enum.filter(fn {level, page} ->
        not MapSet.member?(resident, {0, page}) and
          not MapSet.member?(resident, {level, coarse_region(level, page)})
      end)

    structure =
      for {level, _} = key <- fragments,
          cell <- Map.get(state.structure_pages, key, MapSet.new()),
          do: {level, cell}

    index = state.pages
    remembered = index.remembered

    fine_index =
      Enum.reduce(instances, Map.get(index, :fine, VoxelRegion.World.Fine.empty_index()), fn id,
                                                                                             acc ->
        VoxelRegion.World.Fine.index_delete(acc, id)
      end)

    identity_damage =
      for {:page, :identity, _} = unit <- damage_units,
          id <- Map.fetch!(state.pages.unit_damage, unit),
          do: id

    index = %{
      index
      | instance_home: Map.drop(index.instance_home, instances),
        home_instances: Map.drop(index.home_instances, MapSet.to_list(l0)),
        aid_home: Map.drop(index.aid_home, aids),
        home_aids: Map.drop(index.home_aids, MapSet.to_list(l0)),
        children: Map.drop(index.children, instances),
        covers: Map.drop(index.covers, instances),
        fine_refs: Map.drop(Map.get(index, :fine_refs, %{}), MapSet.to_list(l0)),
        fine: fine_index,
        damage_home: Map.drop(index.damage_home, identity_damage),
        unit_damage: Map.drop(index.unit_damage, damage_units),
        remembered: %{
          remembered
          | instances: Map.drop(remembered.instances || %{}, instances),
            attachment_owners: Map.drop(remembered.attachment_owners || %{}, aids),
            liquid_active:
              MapSet.reject(
                remembered.liquid_active || MapSet.new(),
                &MapSet.member?(l0, region_of(&1))
              ),
            sources:
              Map.reject(remembered.sources || %{}, fn {cell, _} ->
                MapSet.member?(l0, region_of(cell))
              end)
        }
    }

    state = %{
      state
      | resident: resident,
        page_load: %{state.page_load | staged: MapSet.difference(state.page_load.staged, keys)},
        retire_epoch:
          Map.get(state, :retire_epoch, 0) + if(MapSet.size(keys) > 0, do: 1, else: 0),
        region_bases: Map.drop(state.region_bases, region_keys),
        snapshots: MapSet.difference(state.snapshots, keys),
        served_headers: Map.drop(state.served_headers, region_keys),
        liquid_adopted: Map.drop(state.liquid_adopted, MapSet.to_list(l0)),
        overlay: Map.drop(state.overlay, overlay),
        overlay_regions: overlay_regions,
        refined: Map.drop(state.refined, MapSet.to_list(cells)),
        refined_regions: Map.drop(state.refined_regions, MapSet.to_list(l0)),
        refined_owners: owners,
        refined_region_owners: Map.drop(state.refined_region_owners, MapSet.to_list(l0)),
        macro_owners: Map.drop(state.macro_owners, MapSet.to_list(macros)),
        macro_owner_cells: macro_owners,
        macro_owner_regions: Map.drop(state.macro_owner_regions, MapSet.to_list(l0)),
        liquid_units: Map.drop(state.liquid_units, liquids),
        liquid_regions: Map.drop(state.liquid_regions, MapSet.to_list(l0)),
        attachments: Map.drop(state.attachments, slots),
        attachment_regions: Map.drop(state.attachment_regions, MapSet.to_list(l0)),
        aid_regions: aid_regions,
        instances: Map.drop(state.instances, instances),
        attachment_owners: Map.drop(state.attachment_owners, aids),
        epochs: Map.drop(state.epochs, chunks),
        placed_by: Map.drop(state.placed_by, chunks),
        damage: Map.drop(state.damage, damage),
        pages: index,
        anima: Map.reject(state.anima, fn {cell, _} -> MapSet.member?(l0, region_of(cell)) end),
        structure: Map.drop(state.structure, structure),
        structure_pages: Map.drop(state.structure_pages, fragments),
        canopy: Map.drop(state.canopy, fragments)
    }

    state = VoxelRegion.World.DecodedCache.drop(state, region_keys)
    l0_list = MapSet.to_list(l0)

    state =
      if Map.has_key?(state, :macro_region_owners),
        do: Map.update!(state, :macro_region_owners, &Map.drop(&1, l0_list)),
        else: state

    state =
      if Map.has_key?(state, :attachment_region_aids),
        do: Map.update!(state, :attachment_region_aids, &Map.drop(&1, l0_list)),
        else: state

    dead = Enum.reject(refined_ids, &Map.has_key?(owners, &1))
    state = Map.update(state, :component_cache, %{}, &Map.drop(&1, dead))
    state
  end

  defp subtract_cells(index, cells, owners) do
    Enum.reduce(owners, index, fn owner, index ->
      remaining = MapSet.difference(Map.fetch!(index, owner), cells)

      if MapSet.size(remaining) == 0,
        do: Map.delete(index, owner),
        else: Map.put(index, owner, remaining)
    end)
  end

  @doc """
  一笔事务的读写页（启动重放后缀前装入；按事务内容静态求出，不需当时的状态）：`{页键, 要定位的身份}`。
  后缀里新建身份的 home 由 anchor 直接得出；引用的旧身份查定位表。整表实例格式（M2a 之前的日志）不能在分页重放里出现。
  """
  def txn_needs(txn) do
    if Map.has_key?(txn, :prefab_instances) or Map.has_key?(txn, :attachment_owners) do
      raise "voxel page replay: seq #{txn.seq} carries a whole-table instance / attachment-owner map (pre-M2b log format); restore from the log dump and re-migrate"
    end

    l0 = fn cells -> Enum.map(cells, &{0, region_of(&1)}) end
    coarse = fn rows -> Enum.map(rows, &{&1.level, region_of(&1.cell)}) end

    # 旧单格入口的裸条目（文件后端原样存帧）本身就是一个 kind0 条目。
    entries = if Map.has_key?(txn, :entries), do: txn.entries, else: [txn]

    entry_keys =
      Enum.flat_map(entries, fn
        %{payload: bytes} ->
          {:ok, h} = MmoContracts.Voxel.Codec.decode_payload_header(bytes)
          [{h.level, h.region}]

        %{structure: _, level: level, cell: cell} ->
          [{level, region_of(cell)}]

        %{coord: cell} = entry ->
          [{0, region_of(cell)} | coarse.(Map.get(entry, :coarse, []))]
      end)

    rows = Map.get(txn, :property_states, [])
    deltas = Map.get(txn, :instances_delta, %{})
    owners = Map.get(txn, :attachment_owners_delta, %{})

    keys =
      Enum.concat([
        entry_keys,
        coarse.(Map.get(txn, :coarse, [])),
        l0.(Map.keys(Map.get(txn, :liquid_units, %{}))),
        l0.(for(%{granularity: g} = t <- rows, g in [0, 1, 3, 4], do: Damage.macro(t))),
        l0.(Map.keys(Map.get(txn, :epochs, %{}))),
        l0.(Map.keys(Map.get(txn, :placed_by, %{}))),
        l0.(Map.keys(Map.get(txn, :macro_owners, %{}))),
        l0.(Map.get(txn, :liquid_active, [])),
        l0.(if(thermal = Map.get(txn, :thermal), do: Map.keys(thermal.sources), else: [])),
        l0.(Map.keys(Map.get(txn, :anima, %{}))),
        for({_, %{} = i} <- deltas, do: {0, instance_home(i)})
      ])

    ids =
      Enum.concat([
        for(%{granularity: 2, owner: owner} <- rows, do: owner),
        for(%{granularity: 3, incarnation: aid} <- rows, do: {:aid, aid}),
        for({_, owner} <- Map.get(txn, :macro_owners, %{}), owner != nil, do: owner),
        for(
          {id, i} <- deltas,
          id <- [id | if(i, do: [Map.get(i, :parent_id, {0, 0})], else: [])],
          id != {0, 0},
          do: id
        ),
        for({aid, v} <- owners, id <- [{:aid, aid} | if(v, do: [elem(v, 0)], else: [])], do: id)
      ])

    {Enum.uniq(keys), Enum.uniq(ids)}
  end

  @doc """
  一笔已成功提交（或回放）的事务之后：按事务键与整表比较登记脏单元，维护页索引。`state` 是提交后的状态。
  """
  def remember(state, txn) do
    index = state.pages
    dirty = Map.get(state, :page_dirty, MapSet.new())

    {stacks, dirty} =
      Enum.reduce(Map.get(txn, :item_balances, %{}), {index.char_item_stacks, dirty}, fn
        {{cid, stack}, count}, {stacks, dirty} ->
          {index_stack(stacks, cid, stack, count),
           MapSet.put(dirty, {:world_state, :character_items, cid})}
      end)

    index = %{index | char_item_stacks: stacks}

    dirty =
      Enum.reduce(Map.get(txn, :equipped_loadouts, %{}), dirty, fn {cid, _}, acc ->
        MapSet.put(acc, {:world_state, :character_items, cid})
      end)

    dirty =
      Enum.reduce(Map.get(txn, :prefab_licenses, %{}), dirty, fn {id, _}, acc ->
        MapSet.put(acc, {:world_state, :prefab_license, id})
      end)

    dirty =
      Enum.reduce(
        Map.keys(Map.get(txn, :epochs, %{})),
        dirty,
        &MapSet.put(&2, cell_unit(:epochs, &1))
      )

    dirty =
      Enum.reduce(
        Map.keys(Map.get(txn, :placed_by, %{})),
        dirty,
        &MapSet.put(&2, cell_unit(:placed_by, &1))
      )

    dirty =
      Enum.reduce(
        Map.keys(Map.get(txn, :anima, %{})),
        dirty,
        &MapSet.put(&2, cell_unit(:anima, &1))
      )

    old_instances = index.remembered.instances || %{}
    old_owners = index.remembered.attachment_owners || %{}

    # 整表：实例与附件归属先于属性行，g=2/3 行的 home 读更新后的归属。
    {index, dirty, changed_ids} = instances(index, dirty, state.instances)
    {index, dirty, changed_aids} = aids(index, dirty, state.attachment_owners)
    {index, dirty} = cells(index, dirty, :liquid_active, state.liquid_active, &MapSet.to_list/1)
    sources = if state.thermal, do: state.thermal.sources, else: %{}
    {index, dirty} = cells(index, dirty, :sources, sources, &Map.keys/1)

    {index, dirty} =
      Enum.reduce(Map.get(txn, :property_states, []), {index, dirty}, fn t, acc ->
        damage(acc, Damage.key(t), Map.get(state.damage, Damage.key(t)))
      end)

    touched =
      Map.get(state, :owners_touched, MapSet.new())
      |> Enum.concat(changed_ids)
      |> Enum.concat(Enum.map(changed_aids, &{:aid, &1}))

    {index, dirty} = covers(state, index, dirty, touched, old_instances, old_owners)

    Map.merge(state, %{pages: index, page_dirty: dirty, owners_touched: MapSet.new()})
  end

  defp index_stack(index, cid, stack, 0), do: drop_member(index, cid, stack)

  defp index_stack(index, cid, stack, count) when count > 0,
    do: Map.update(index, cid, MapSet.new([stack]), &MapSet.put(&1, stack))

  defp rebuild_stacks(state) do
    stacks =
      Enum.reduce(state.item_balances, %{}, fn {{cid, stack}, count}, acc ->
        index_stack(acc, Items.stored_character_id!(cid), stack, count)
      end)

    %{state | pages: %{state.pages | char_item_stacks: stacks}}
  end

  defp instances(%{remembered: %{instances: same}} = index, dirty, same), do: {index, dirty, []}

  defp instances(index, dirty, now) do
    old = index.remembered.instances || %{}
    changed = for {id, _} <- Map.merge(old, now), Map.get(old, id) != Map.get(now, id), do: id

    {homes, members, children, fine_refs, fine_index, dirty} =
      Enum.reduce(
        changed,
        {index.instance_home, index.home_instances, index.children,
         Map.get(index, :fine_refs, %{}),
         Map.get(index, :fine, VoxelRegion.World.Fine.empty_index()), dirty},
        fn id, {homes, members, children, fine_refs, fine_index, dirty} ->
          {homes, members, dirty} = unhome(homes, members, dirty, id)

          {children, fine_refs, fine_index, dirty} =
            case Map.fetch(old, id) do
              {:ok, i} ->
                {fine_refs, dirty} = drop_fine_refs(fine_refs, dirty, id, i)

                fine_index =
                  if Map.has_key?(now, id),
                    do: fine_index,
                    else: VoxelRegion.World.Fine.index_delete(fine_index, id)

                {unlink(children, Map.get(i, :parent_id, {0, 0}), id), fine_refs, fine_index,
                 dirty}

              :error ->
                {children, fine_refs, fine_index, dirty}
            end

          # 新身份写定位行（根与根 home 自创建起不变，只插入）。
          dirty =
            if Map.has_key?(old, id),
              do: dirty,
              else: MapSet.put(dirty, {:locator, locator_key(id)})

          case Map.fetch(now, id) do
            {:ok, instance} ->
              {homes, members, dirty} = home(homes, members, dirty, id, instance_home(instance))
              {fine_refs, dirty} = add_fine_refs(fine_refs, dirty, id, instance)
              fine_index = VoxelRegion.World.Fine.index_put(fine_index, id, instance)

              {homes, members, link(children, Map.get(instance, :parent_id, {0, 0}), id),
               fine_refs, fine_index, dirty}

            :error ->
              {homes, members, children, fine_refs, fine_index, dirty}
          end
        end
      )

    {%{
       index
       | instance_home: homes,
         home_instances: members,
         children: children,
         fine_refs: fine_refs,
         fine: fine_index,
         remembered: %{index.remembered | instances: now}
     }, dirty, changed}
  end

  defp add_fine_refs(refs, dirty, id, %{fine: _} = row) do
    home = instance_home(row)

    Enum.reduce(VoxelRegion.World.Fine.regions(row), {refs, dirty}, fn r, {acc, d} ->
      if r == home,
        do: {acc, d},
        else:
          {Map.update(acc, r, MapSet.new([id]), &MapSet.put(&1, id)),
           MapSet.put(d, {:page, :identity, {0, r}})}
    end)
  end

  defp add_fine_refs(refs, dirty, _id, _row), do: {refs, dirty}

  defp drop_fine_refs(refs, dirty, id, %{fine: _} = row) do
    home = instance_home(row)

    Enum.reduce(VoxelRegion.World.Fine.regions(row), {refs, dirty}, fn r, {acc, d} ->
      if r == home,
        do: {acc, d},
        else: {drop_member(acc, r, id), MapSet.put(d, {:page, :identity, {0, r}})}
    end)
  end

  defp drop_fine_refs(refs, dirty, _id, _row), do: {refs, dirty}

  defp link(children, {0, 0}, _id), do: children

  defp link(children, parent, id),
    do: Map.update(children, parent, MapSet.new([id]), &MapSet.put(&1, id))

  defp unlink(children, {0, 0}, _id), do: children
  defp unlink(children, parent, id), do: drop_member(children, parent, id)

  # 有主附件 id 的 home = owner 实例的 home（m2a §3，对父稿 P1 的修订）。
  defp aids(%{remembered: %{attachment_owners: same}} = index, dirty, same),
    do: {index, dirty, []}

  defp aids(index, dirty, now) do
    old = index.remembered.attachment_owners || %{}
    changed = for {aid, _} <- Map.merge(old, now), Map.get(old, aid) != Map.get(now, aid), do: aid

    {homes, members, dirty} =
      Enum.reduce(changed, {index.aid_home, index.home_aids, dirty}, fn aid,
                                                                        {homes, members, dirty} ->
        {homes, members, dirty} = unhome(homes, members, dirty, aid)

        dirty =
          if Map.has_key?(old, aid),
            do: dirty,
            else: MapSet.put(dirty, {:locator, locator_key({:aid, aid})})

        case Map.fetch(now, aid) do
          {:ok, {owner, _}} ->
            home(homes, members, dirty, aid, Map.fetch!(index.instance_home, owner))

          :error ->
            {homes, members, dirty}
        end
      end)

    {%{
       index
       | aid_home: homes,
         home_aids: members,
         remembered: %{index.remembered | attachment_owners: now}
     }, dirty, changed}
  end

  defp unhome(homes, members, dirty, id) do
    case Map.pop(homes, id) do
      {nil, homes} ->
        {homes, members, dirty}

      {region, homes} ->
        {homes, drop_member(members, region, id),
         MapSet.put(dirty, {:page, :identity, {0, region}})}
    end
  end

  defp home(homes, members, dirty, id, region),
    do:
      {Map.put(homes, id, region),
       Map.update(members, region, MapSet.new([id]), &MapSet.put(&1, id)),
       MapSet.put(dirty, {:page, :identity, {0, region}})}

  defp drop_member(members, key, id) do
    rest = MapSet.delete(Map.get(members, key, MapSet.new()), id)
    if MapSet.size(rest) == 0, do: Map.delete(members, key), else: Map.put(members, key, rest)
  end

  # 逐格整值（活动液体、热源）：与上次记住的值不同的格所在子块。
  defp cells(index, dirty, key, now, keys) do
    case Map.fetch!(index.remembered, key) do
      ^now ->
        {index, dirty}

      old ->
        old_keys = if old == nil, do: [], else: keys.(old)

        changed =
          for cell <- Enum.uniq(old_keys ++ keys.(now)),
              member(old, cell) != member(now, cell),
              do: cell

        {%{index | remembered: Map.put(index.remembered, key, now)},
         Enum.reduce(changed, dirty, &MapSet.put(&2, cell_unit(key, &1)))}
    end
  end

  defp member(nil, _cell), do: nil
  defp member(%MapSet{} = set, cell), do: MapSet.member?(set, cell)
  defp member(map, cell), do: Map.get(map, cell)

  # 属性行：g=0/1/4 的单元由微格坐标静态唯一决定，直接维护 unit_damage（不入 damage_home）；
  # g=2/3 的归属依赖实例/附件 home（且 micro 随命中改变），旧单元由 damage_home 追踪。
  defp damage({index, dirty}, {g, {mx, my, mz}, _, _, _} = key, nil) when g in [0, 1, 4] do
    unit = {:chunk, :damage, {bsr(mx, 7), bsr(my, 7), bsr(mz, 7)}}

    case index.unit_damage do
      %{^unit => set} ->
        if MapSet.member?(set, key) do
          rest = MapSet.delete(set, key)

          members =
            if MapSet.size(rest) == 0,
              do: Map.delete(index.unit_damage, unit),
              else: Map.put(index.unit_damage, unit, rest)

          {%{index | unit_damage: members}, MapSet.put(dirty, unit)}
        else
          {index, dirty}
        end

      _ ->
        {index, dirty}
    end
  end

  defp damage({index, dirty}, {g, {mx, my, mz}, _, _, _} = key, _row) when g in [0, 1, 4] do
    unit = {:chunk, :damage, {bsr(mx, 7), bsr(my, 7), bsr(mz, 7)}}

    {%{
       index
       | unit_damage: Map.update(index.unit_damage, unit, MapSet.new([key]), &MapSet.put(&1, key))
     }, MapSet.put(dirty, unit)}
  end

  defp damage({index, dirty}, key, row) do
    {old, homes} = Map.pop(index.damage_home, key)
    members = if old, do: drop_member(index.unit_damage, old, key), else: index.unit_damage
    dirty = if old, do: MapSet.put(dirty, old), else: dirty

    if row == nil do
      {%{index | damage_home: homes, unit_damage: members}, dirty}
    else
      unit = damage_unit(index, row)

      {%{
         index
         | damage_home: Map.put(homes, key, unit),
           unit_damage: Map.update(members, unit, MapSet.new([key]), &MapSet.put(&1, key))
       }, MapSet.put(dirty, unit)}
    end
  end

  @doc "属性行的单元：g=0/1/4 按所在宏格子块；g=2 按部件 owner 的 home；g=3 有主按 owner 的 home、无主按槽所在页（同一附件的槽都在一个宏格内）。"
  def damage_unit(_index, %{granularity: g} = row) when g in [0, 1, 4],
    do: cell_unit(:damage, Damage.macro(row))

  def damage_unit(index, %{granularity: 2, owner: owner}),
    do: {:page, :identity, {0, Map.fetch!(index.instance_home, owner)}}

  def damage_unit(index, %{granularity: 3, incarnation: aid} = row),
    do:
      {:page, :identity,
       {0, Map.get_lazy(index.aid_home, aid, fn -> region_of(Damage.macro(row)) end)}}

  # ---- 覆盖页集合（M2b home 汇总）：根实例 => 整树的成员 home 页、细化格 / 归属格所在页、有主附件槽所在页。

  defp covers(state, index, dirty, touched, old_instances, old_owners) do
    roots =
      touched
      |> Enum.map(fn
        {:aid, aid} ->
          case Map.get(state.attachment_owners, aid) || Map.get(old_owners, aid) do
            {owner, _} -> root(owner, state.instances, old_instances)
            nil -> nil
          end

        id ->
          root(id, state.instances, old_instances)
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce(roots, {index, dirty}, fn root, {index, dirty} ->
      case Map.fetch(state.instances, root) do
        {:ok, record} ->
          pages = tree_pages(state, index, root)

          if Map.get(index.covers, root) == pages,
            do: {index, dirty},
            else:
              {%{index | covers: Map.put(index.covers, root, pages)},
               MapSet.put(dirty, {:page, :covers, {0, instance_home(record)}})}

        :error ->
          case Map.fetch(old_instances, root) do
            {:ok, record} ->
              {%{index | covers: Map.delete(index.covers, root)},
               MapSet.put(dirty, {:page, :covers, {0, instance_home(record)}})}

            :error ->
              {%{index | covers: Map.delete(index.covers, root)}, dirty}
          end
      end
    end)
  end

  # 沿父链到根；删除的身份用提交前的实例表。链断（不该发生：驻留闭合）返回 nil。
  defp root(id, now, old) do
    case Map.get(now, id) || Map.get(old, id) do
      nil ->
        nil

      record ->
        case Map.get(record, :parent_id, {0, 0}) do
          {0, 0} -> id
          parent -> root(parent, now, old)
        end
    end
  end

  @doc "根实例整树当前覆盖的 L0 页（成员 home、细化格 / 归属格、有主附件槽）。"
  def tree_pages(state, index, root) do
    members = descendants(index.children, [root], MapSet.new())

    Enum.reduce(members, MapSet.new(), fn m, acc ->
      record = Map.fetch!(state.instances, m)
      home = instance_home(record)

      cells =
        MapSet.union(
          Map.get(state.refined_owners, m, MapSet.new()),
          Map.get(state.macro_owner_cells, m, MapSet.new())
        )

      acc =
        MapSet.put(acc, home)
        |> then(&Enum.reduce(cells, &1, fn cell, acc -> MapSet.put(acc, region_of(cell)) end))

      acc =
        if Map.has_key?(record, :fine),
          do: Enum.into(VoxelRegion.World.Fine.regions(record), acc),
          else: acc

      for aid <- Map.get(index.home_aids, home, MapSet.new()),
          match?({^m, _}, Map.get(state.attachment_owners, aid)),
          region <- Map.keys(Map.get(Map.get(state, :aid_regions, %{}), aid, %{})),
          reduce: acc,
          do: (acc -> MapSet.put(acc, region))
    end)
  end

  defp descendants(_, [], ids), do: ids

  defp descendants(children, [id | rest], ids),
    do:
      descendants(
        children,
        MapSet.to_list(Map.get(children, id, MapSet.new())) ++ rest,
        MapSet.put(ids, id)
      )

  # ---- 活动索引（M2b §2.5）

  @doc "开切点时：本批涉及液体活动集、热源、属性行的页补上活动单元（值在抽取时按冻结状态判）。"
  def with_activity(units) do
    activity =
      for unit <- units,
          page = activity_page(unit),
          page != nil,
          uniq: true,
          do: {:page, :activity, {0, page}}

    Enum.uniq(units ++ activity)
  end

  defp activity_page({:chunk, segment, chunk})
       when segment in [:liquid_active, :sources, :damage], do: chunk_region(chunk)

  defp activity_page({:page, :identity, {0, page}}), do: page
  defp activity_page(_unit), do: nil

  # 有活动液体格、有限热源或热行（燃烧 / 偏离环境 / 燃料耗尽待结算 / 电路候选）的页：启动后要恢复模拟的页。
  defp active?(state, page) do
    in_page = &(region_of(&1) == page)
    sources = if state.thermal, do: Map.keys(state.thermal.sources), else: []

    Enum.any?(state.liquid_active, in_page) or Enum.any?(sources, in_page) or
      (state.thermal != nil and
         (
           rows = page_damage(state, page)

           map_size(ThermalWork.hot_rows(rows, state.thermal.config)) > 0 or
             Enum.any?(rows, fn {_, row} ->
               Combustion.exhausted?(row) or
                 VoxelRegion.Circuit.active_row?(row, state.properties)
             end)
         ))
  end

  defp page_damage(state, {px, py, pz} = page) do
    units = [
      {:page, :identity, {0, page}}
      | for(
          x <- 0..3,
          y <- 0..3,
          z <- 0..3,
          do: {:chunk, :damage, {px * 4 + x, py * 4 + y, pz * 4 + z}}
        )
    ]

    keys =
      Enum.flat_map(units, &MapSet.to_list(Map.get(state.pages.unit_damage, &1, MapSet.new())))

    Map.take(state.damage, keys)
  end

  # ---- 抽取（写回与测试共用）：只读给定 state（切点冻结的引用），单元的值 O(单元内容)。

  @doc "单元当前的值（空单元为空 map / 空集合；已删除的身份的定位行为 nil，不写）。"
  def extract(state, {:world_state, :character_items, cid}) do
    balances =
      Map.new(Map.get(state.pages.char_item_stacks, cid, []), fn stack ->
        {stack, Map.fetch!(state.item_balances, {cid, stack})}
      end)

    %{balances: balances, equipped_loadouts: Map.get(state.equipped_loadouts, cid, %{})}
  end

  def extract(state, {:world_state, :prefab_license, id}), do: Map.get(state.prefab_licenses, id)

  def extract(state, {:chunk, segment, chunk}) do
    region = chunk_region(chunk)
    in_chunk = fn cell -> CollisionSource.chunk_coord(cell) == chunk end

    case segment do
      :overlay ->
        for {_, cell} = key <-
              Map.get(state.overlay_regions, {0, region}, MapSet.new()) |> Enum.map(&{0, &1}),
            in_chunk.(cell),
            {:ok, value} <- [Map.fetch(state.overlay, key)],
            into: %{},
            do: {cell, value}

      :refined ->
        sub(state.refined_regions, region, in_chunk)

      :liquid_units ->
        sub(state.liquid_regions, region, in_chunk)

      :macro_owners ->
        sub(state.macro_owner_regions, region, in_chunk)

      :attachments ->
        for {slot, value} <- Map.get(state.attachment_regions, region, %{}),
            slot_unit(slot) == {:chunk, :attachments, chunk},
            into: %{},
            do: {slot, value}

      :liquid_active ->
        MapSet.filter(state.liquid_active, in_chunk)

      :sources ->
        if state.thermal,
          do: Map.filter(state.thermal.sources, fn {cell, _} -> in_chunk.(cell) end),
          else: %{}

      :anima ->
        Map.filter(state.anima, fn {cell, _} -> in_chunk.(cell) end)

      :epochs ->
        Map.get(state.epochs, chunk, VoxelRegion.EpochChunk.empty(chunk))

      :placed_by ->
        Map.get(state.placed_by, chunk, %{})

      :damage ->
        Map.take(
          state.damage,
          MapSet.to_list(Map.get(state.pages.unit_damage, {:chunk, :damage, chunk}, MapSet.new()))
        )
    end
  end

  def extract(state, {:page, :base, key}), do: Map.get(state.region_bases, key)

  def extract(state, {:page, :coarse_overlay, {level, region} = key}),
    do:
      for(
        cell <- Map.get(state.overlay_regions, key, MapSet.new()),
        region_of(cell) == region,
        {:ok, value} <- [Map.fetch(state.overlay, {level, cell})],
        into: %{},
        do: {cell, value}
      )

  def extract(state, {:page, :identity, {0, region}} = unit) do
    base = %{
      instances:
        Map.take(
          state.instances,
          MapSet.to_list(Map.get(state.pages.home_instances, region, MapSet.new()))
        ),
      attachment_owners:
        Map.take(
          state.attachment_owners,
          MapSet.to_list(Map.get(state.pages.home_aids, region, MapSet.new()))
        ),
      damage:
        Map.take(
          state.damage,
          MapSet.to_list(Map.get(state.pages.unit_damage, unit, MapSet.new()))
        )
    }

    refs = Map.get(Map.get(state.pages, :fine_refs, %{}), region, MapSet.new())
    if MapSet.size(refs) == 0, do: base, else: Map.put(base, :fine_refs, refs)
  end

  def extract(state, {:page, :covers, {0, region}}),
    do:
      for(
        id <- Map.get(state.pages.home_instances, region, MapSet.new()),
        {:ok, pages} <- [Map.fetch(state.pages.covers, id)],
        into: %{},
        do: {id, pages}
      )

  def extract(state, {:page, :activity, {0, page}}), do: active?(state, page)

  def extract(state, {:fragment, :structure, key}),
    do:
      Map.take(
        state.structure,
        Enum.map(Map.get(state.structure_pages, key, MapSet.new()), &{elem(key, 0), &1})
      )

  def extract(state, {:fragment, :canopy, key}), do: Map.get(state.canopy, key)

  def extract(state, {:locator, {kind, a, b}}) do
    owner =
      if kind == 1,
        do: {a, b},
        else:
          (case Map.get(state.attachment_owners, a) do
             {owner, _} -> owner
             nil -> nil
           end)

    with true <- owner != nil,
         root when root != nil <- root(owner, state.instances, %{}),
         {:ok, record} <- Map.fetch(state.instances, root) do
      %{root: root, home: instance_home(record)}
    else
      _ -> nil
    end
  end

  defp sub(index, region, in_chunk),
    do: index |> Map.get(region, %{}) |> Map.filter(fn {cell, _} -> in_chunk.(cell) end)

  defp chunk_region({x, y, z}),
    do: {Integer.floor_div(x, 4), Integer.floor_div(y, 4), Integer.floor_div(z, 4)}

  @doc """
  state 里全部非空单元（全量枚举：迁移时“全部页标脏”与测试判定器用；O(世界)，不在提交路径上）。
  """
  def units(state) do
    l0 = fn segment, cells -> Enum.map(cells, &cell_unit(segment, &1)) end

    [
      entity_units(state),
      for({0, cell} <- Map.keys(state.overlay), do: cell_unit(:overlay, cell)),
      for({level, cell} <- Map.keys(state.overlay), level > 0, do: overlay_unit(level, cell)),
      l0.(:refined, Map.keys(state.refined)),
      l0.(:liquid_units, Map.keys(state.liquid_units)),
      l0.(:macro_owners, Map.keys(state.macro_owners)),
      Enum.map(Map.keys(state.attachments), &slot_unit/1),
      l0.(:liquid_active, MapSet.to_list(state.liquid_active)),
      l0.(:sources, if(state.thermal, do: Map.keys(state.thermal.sources), else: [])),
      l0.(:anima, Map.keys(state.anima)),
      for({chunk, _} <- state.epochs, do: {:chunk, :epochs, chunk}),
      for({chunk, _} <- state.placed_by, do: {:chunk, :placed_by, chunk}),
      Map.keys(state.pages.unit_damage),
      for({region, _} <- state.pages.home_instances, do: {:page, :identity, {0, region}}),
      for(
        {region, _} <- Map.get(state.pages, :fine_refs, %{}),
        do: {:page, :identity, {0, region}}
      ),
      for({region, _} <- state.pages.home_aids, do: {:page, :identity, {0, region}}),
      for(
        {root, _} <- state.pages.covers,
        do: {:page, :covers, {0, Map.fetch!(state.pages.instance_home, root)}}
      ),
      for(key <- Map.keys(state.region_bases), do: {:page, :base, key}),
      for(key <- Map.keys(state.structure_pages), do: {:fragment, :structure, key}),
      for(key <- Map.keys(state.canopy), do: {:fragment, :canopy, key}),
      for(id <- Map.keys(state.instances), do: {:locator, locator_key(id)}),
      for(aid <- Map.keys(state.attachment_owners), do: {:locator, locator_key({:aid, aid})})
    ]
    |> Enum.concat()
    |> with_activity()
    |> MapSet.new()
  end

  defp entity_units(state) do
    Enum.map(Map.keys(state.pages.char_item_stacks), &{:world_state, :character_items, &1}) ++
      Enum.map(
        Map.keys(state.equipped_loadouts),
        &{:world_state, :character_items, Items.stored_character_id!(&1)}
      ) ++
      Enum.map(Map.keys(state.prefab_licenses), &{:world_state, :prefab_license, &1})
  end

  @doc "攒下的脏单元。"
  def dirty(state), do: Map.get(state, :page_dirty, MapSet.new())

  @doc "构造一个写回自然单元并冻结其非空ETF列表上界；过大由产生端显式拒绝，不交消费者另路处理。"
  def write_unit(state, unit, maximum) do
    value = {unit, extract(state, unit)}
    bytes = :erlang.external_size([value])

    if maximum == :infinity or bytes <= maximum,
      do: {value, bytes},
      else:
        raise(
          ArgumentError,
          "voxel write unit #{inspect(unit)} exceeds declared ETF budget: #{bytes} > #{maximum}; refine the upstream natural unit"
        )
  end

  # ---- 存储行（段编码的唯一定义；后端只存取行）

  # anima 11（灵炁场 S1）：旧库没有该段即没有记录（处处静息），不升页格式；回滚到不认识 11 的旧版本时读行显式失败。
  @segment_codes %{
    overlay: 1,
    refined: 2,
    attachments: 3,
    liquid_units: 4,
    liquid_active: 5,
    epochs: 6,
    placed_by: 7,
    macro_owners: 8,
    sources: 9,
    damage: 10,
    anima: 11,
    base: 20,
    coarse_overlay: 21,
    identity: 22,
    covers: 23,
    activity: 24,
    structure: 30,
    canopy: 31
  }
  @segments Map.new(@segment_codes, fn {k, v} -> {v, k} end)
  @fragment_segments [:structure, :canopy]

  @doc "活动索引段的存储编码（启动按它读活动页）。"
  def activity_code, do: @segment_codes.activity

  @doc "粗层片段段的存储编码（装页时按 `(level, L0 页)` 选行）。"
  def fragment_codes, do: Enum.map(@fragment_segments, &Map.fetch!(@segment_codes, &1))

  # 2 = M2b 旧行，3 = VXP3 压缩，4 = 实体独立存放，5 = 角色实体内的八槽装备。
  # M2a（format 1）缺覆盖页 / 活动 / 片段 / 定位段，读到即显式失败。
  @page_format 5
  @supported_page_formats [2, 3, 4, 5, 6, 7]

  # 全局账：每个切点一行（m2a §3）；thermal 去掉逐格的 sources（进页）。灵炁场账在这里，逐格记录进页（段 anima）。
  # 旧库的全局行没有 anima_ledger / trade_receipts：装入时保留构造时的空账。
  @entity_fields [:item_balances, :equipped_loadouts, :prefab_licenses]
  @globals [
    :seq,
    :movable_parts,
    :mechanism_ledger,
    :mechanisms,
    :material_balances,
    :caster_energy,
    :anima_ledger,
    :material_supplies,
    :craft_ledger,
    :food_ledger,
    :food_receipts,
    :beacons,
    :beacon_attunements,
    :service_anchors,
    :phase_inventory,
    :attachment_serial,
    :material_units_per_micro,
    :interaction_history,
    :interaction_floor
  ]

  @doc "单元与值 → 存储行（`VXP3` Zstd 紧凑编码；空值也写，表示该单元已清空，不以缺行表示）。已删除身份的定位单元返回 nil（不写）。"
  def row({:world_state, :character_items, cid}, value),
    do: %{
      world_state: {1, <<Items.stored_character_id!(cid)::64-big>>},
      payload: PageCodec.encode_term(value)
    }

  def row({:world_state, :prefab_license, id}, value) when is_binary(id) and byte_size(id) == 32,
    do: %{world_state: {2, id}, payload: PageCodec.encode_term(value)}

  def row({:chunk, :refined, chunk}, value) do
    %{
      level: 0,
      region: chunk_region(chunk),
      segment: Map.fetch!(@segment_codes, :refined),
      chunk: chunk,
      payload: VoxelRegion.World.PageCodec.encode_refined(chunk, value)
    }
  end

  def row({:chunk, :epochs, chunk}, value),
    do: %{
      level: 0,
      region: chunk_region(chunk),
      segment: Map.fetch!(@segment_codes, :epochs),
      chunk: chunk,
      payload: VoxelRegion.World.PageCodec.encode_epochs(chunk, value)
    }

  def row({:chunk, segment, chunk} = _unit, value),
    do: %{
      level: 0,
      region: chunk_region(chunk),
      segment: Map.fetch!(@segment_codes, segment),
      chunk: chunk,
      payload: VoxelRegion.World.PageCodec.encode_term(value)
    }

  def row({:page, :base, {level, region}}, %MmoContracts.Voxel.Payload{} = value),
    do: %{
      level: level,
      region: region,
      segment: Map.fetch!(@segment_codes, :base),
      chunk: {0, 0, 0},
      payload: VoxelRegion.World.PageCodec.encode_base({level, region}, value)
    }

  def row({:page, segment, {level, region}}, value),
    do: %{
      level: level,
      region: region,
      segment: Map.fetch!(@segment_codes, segment),
      chunk: {0, 0, 0},
      payload: VoxelRegion.World.PageCodec.encode_term(value)
    }

  def row({:fragment, segment, {level, page}}, value),
    do: %{
      level: level,
      region: page,
      segment: Map.fetch!(@segment_codes, segment),
      chunk: {0, 0, 0},
      payload: VoxelRegion.World.PageCodec.encode_term(value)
    }

  def row({:locator, _key}, nil), do: nil
  def row({:locator, key}, %{root: root, home: home}), do: %{locator: key, root: root, home: home}

  @doc "存储行 → `{单元, 值}`。"
  def unit_value(%{level: level, region: region, segment: code, chunk: chunk, payload: payload}) do
    unit =
      case Map.fetch!(@segments, code) do
        segment when code < 20 -> {:chunk, segment, chunk}
        segment when segment in @fragment_segments -> {:fragment, segment, {level, region}}
        segment -> {:page, segment, {level, region}}
      end

    {unit, VoxelRegion.World.PageCodec.decode_unit(unit, payload)}
  end

  @doc "切点冻结的持久字段引用（同进程零拷贝；不钉住订阅、保留历史与任务，评审 A4.1）。"
  def frozen(state),
    do:
      Map.take(state, [
        :caster_mode,
        :fine_source,
        :overlay,
        :overlay_regions,
        :refined_regions,
        :liquid_regions,
        :macro_owner_regions,
        :attachment_regions,
        :liquid_active,
        :thermal,
        :anima,
        :epochs,
        :placed_by,
        :damage,
        :pages,
        :region_bases,
        :instances,
        :attachment_owners,
        :protection,
        :structure,
        :structure_pages,
        :canopy,
        :properties | @entity_fields ++ @globals
      ])

  @doc "冻结状态的全局账行。"
  def globals(state) do
    VoxelRegion.World.PageCodec.encode_term(
      state
      |> Map.take(@globals)
      |> VoxelRegion.World.CasterAccount.strip(state)
      |> Map.put(
        :mechanisms,
        VoxelRegion.World.Mechanisms.persisted(Map.get(state, :mechanisms, %{}))
      )
      |> Map.put(:protection, state.protection.regions)
      |> Map.put(
        :thermal,
        state.thermal &&
          VoxelRegion.World.Structures.persisted_thermal(Map.delete(state.thermal, :sources))
      )
      |> Map.merge(
        if state[:fine_source],
          do: %{page_format: 7, fine_source: state.fine_source},
          else: %{page_format: @page_format}
      )
    )
  end

  @doc "通用存储行载荷解码（支持 `VXP3` 通用项与旧 format 2 ETF）。"
  def decode(bytes), do: VoxelRegion.World.PageCodec.decode_term(bytes)

  @doc "全局行装入（启动读头部之后）：接受 format 2/3/4/5/6（前向兼容升级），M2a（format 1）或未知版本显式失败。"
  def install_globals(state, globals) do
    g =
      globals
      |> decode()
      |> Items.upgrade_equipment()
      |> VoxelRegion.World.CasterAccount.strip(state)

    format = Map.get(g, :page_format)

    if (format in [6, 7] and (is_nil(state[:fine_source]) or state.fine_source != g[:fine_source])) or
         (format not in [6, 7] and not is_nil(state[:fine_source])) do
      raise "fine_definition_unavailable: 必须使用匹配的发布源和独立内容版本"
    end

    if format not in @supported_page_formats do
      raise "voxel page store format #{inspect(Map.get(g, :page_format, 1))} not in #{inspect(@supported_page_formats)}: restore from the log dump and re-migrate"
    end

    state = %{
      Map.merge(state, Map.take(g, @globals))
      | protection: VoxelRegion.Protection.apply(state.protection, g.protection),
        thermal: g.thermal && Map.put(g.thermal, :sources, %{})
    }

    # 旧切点尚无独立实体行。首次发布新格式前即使只改体素，也必须写齐迁入的全部实体。
    case Map.take(g, @entity_fields) do
      old when map_size(old) == 0 ->
        state

      old ->
        licenses =
          Items.merge_prefab_licenses(state.prefab_licenses, Map.get(old, :prefab_licenses, %{}))

        loadouts = Items.merge_loadouts(%{}, Map.get(old, :equipped_loadouts, %{}))

        state =
          state |> Map.merge(old) |> Map.put(:equipped_loadouts, loadouts) |> rebuild_stacks()

        state = %{
          state
          | prefab_licenses: licenses,
            pages: %{state.pages | legacy_world_state: true}
        }

        Enum.reduce(entity_units(state), state, &mark(&2, &1))
    end
  end

  @doc "按已发布前缀装入非空间实体；每行完整替换旧全局行中对应实体，墓碑同样生效。"
  def install_world_state(state, rows), do: Enum.reduce(rows, state, &install_entity/2)

  defp install_entity(%{domain: 1, entity_key: <<cid::64-big>>, payload: payload}, state)
       when is_character_id(cid) do
    with %{balances: balances} = row when is_map(balances) <- decode(payload),
         {loadout, state} <- install_loadout(row, cid, state),
         true <-
           is_map(loadout) and
             Enum.all?(loadout, fn {slot, stack} ->
               slot in MmoContracts.Equipment.slots() and valid_stack?(stack)
             end) do
      old = Map.get(state.pages.char_item_stacks, cid, [])
      items = Enum.reduce(old, state.item_balances, &Map.delete(&2, {cid, &1}))
      stacks = Map.delete(state.pages.char_item_stacks, cid)

      {items, stacks} =
        Enum.reduce(balances, {items, stacks}, fn {stack, count}, {items, stacks} ->
          unless is_integer(count) and count > 0 and valid_stack?(stack),
            do: raise(ArgumentError, "物品堆叠非法 domain=1 cid=#{cid}")

          {Map.put(items, {cid, stack}, count), index_stack(stacks, cid, stack, count)}
        end)

      %{
        state
        | item_balances: items,
          pages: %{state.pages | char_item_stacks: stacks},
          equipped_loadouts: Items.merge_loadouts(state.equipped_loadouts, %{cid => loadout})
      }
    else
      _ -> raise ArgumentError, "物品载荷非法 domain=1 cid=#{cid}"
    end
  end

  defp install_entity(%{domain: 2, entity_key: <<id::binary-size(32)>>, payload: payload}, state) do
    %{
      state
      | prefab_licenses:
          Items.merge_prefab_licenses(state.prefab_licenses, %{id => decode(payload)})
    }
  end

  defp install_entity(row, _state),
    do: raise(ArgumentError, "非法世界实体行 #{inspect(Map.take(row, [:domain, :entity_key]))}")

  defp install_loadout(%{equipped_loadouts: slots}, _, state), do: {slots, state}

  # 无后缀的 format 4 也须推进切点，避免未再操作的角色一直保留旧行。
  defp install_loadout(%{equipped: stack}, cid, state) do
    state = mark(state, {:world_state, :character_items, cid})
    {Items.legacy_loadout(stack), put_in(state.pages.legacy_world_state, true)}
  end

  defp install_loadout(_, _, _), do: :error

  # ---- 装页接纳（M2b）

  @doc """
  接纳装页结果：只收令牌代数仍匹配且仍未驻留的页（父稿 P4 装页令牌；P1退休同回合推进代数）。行按 PageStore 选行规则归属到页；
  已驻留的粗层片段跳过（内存为准）。返回 `{state, {后续页, 要定位的身份}, 装入的属性行}`：后续页 = 定位到的根 home 页、
  新驻留根的覆盖页中未驻留者；要定位的 = 新页上引用、内存里没有记录的实例 / 附件 id。
  """
  def adopt(state, tokens, rows, located) do
    epoch = Map.get(state, :retire_epoch, 0)
    keys = for {key, gen} <- tokens, not resident?(state, key), gen == epoch, uniq: true, do: key

    {state, new_instances, loaded_rows} =
      install(state, MapSet.new(keys), Enum.map(rows, &unit_value/1))

    state = mark_resident(state, keys)
    {state, follow_ups(state, keys, new_instances, located), loaded_rows}
  end

  @doc """
  分批接纳（M2b 统筹第四轮）：装页任务把已解码的单元按固定规模分批交来，World 每批只装入、不标驻留（`wanted` = 该任务暂存中的页）；
  整树闭合后由 `commit_missing/2` 复核、`mark_resident/2` 一次标记驻留。暂存页不驻留，别的请求过闸时仍要等它（不放行半棵树，评审必改 2）。
  返回 `{state, 装入的属性行}`。
  """
  def stage(state, wanted, units) do
    {state, _new_instances, loaded_rows} = install(state, wanted, units)
    {state, loaded_rows}
  end

  @tree_segments [:identity, :covers, :refined, :macro_owners, :attachments]

  @doc """
  分批暂存时可以随批标驻留的页（统筹第五轮 / 评审 Fable §2.4）：粗层页，以及本轮读到的单元里不带任何树身份 / 引用
  （identity、covers、refined、macro_owners、attachments）的 L0 页——它们的闭包是平凡的，不必等整树闭合。按批给出：
  页的最后一个单元所在的批（没有单元的页在第一批）装完即可标驻留。带树身份或覆盖关系的页仍等 `:page_commit`。
  """
  def ready_batches(keys, batches) do
    wanted = MapSet.new(keys)

    tree =
      for batch <- batches,
          {{_, segment, _} = unit, _} <- batch,
          segment in @tree_segments,
          into: MapSet.new(),
          do: unit_key(unit)

    last =
      batches
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {batch, i}, acc ->
        Enum.reduce(batch, acc, fn {unit, _}, acc ->
          Enum.reduce(unit_owners(unit, wanted), acc, &Map.put(&2, &1, i))
        end)
      end)

    for i <- 0..(length(batches) - 1)//1,
        do: for(key <- keys, not MapSet.member?(tree, key), Map.get(last, key, 0) == i, do: key)
  end

  defp unit_owners({:fragment, _, {level, page}}, wanted),
    do: Enum.filter([{0, page}, {level, coarse_region(level, page)}], &MapSet.member?(wanted, &1))

  defp unit_owners(unit, wanted), do: Enum.filter([unit_key(unit)], &MapSet.member?(wanted, &1))

  @doc "一次标记驻留（闭包已闭合的整批页）。"
  def mark_resident(%{resident: :all} = state, _keys), do: state
  def mark_resident(state, keys), do: %{state | resident: Enum.into(keys, state.resident)}

  @doc """
  提交前复核暂存页的树闭包：home 在这些页的实例，其根的覆盖页都已驻留或在本批里；缺的页返回（任务继续读）。
  不重扫页内引用（引用的身份已由任务按 PG 行求闭包时定位过）。
  """
  def commit_missing(state, keys) do
    pending = MapSet.new(keys)

    for {0, page} <- keys,
        id <- Map.get(state.pages.home_instances, page, MapSet.new()),
        root = chain_root(state.instances, id),
        root != nil,
        cover <- Map.get(state.pages.covers, root, MapSet.new()),
        key = {0, cover},
        not resident?(state, key),
        not MapSet.member?(pending, key),
        uniq: true,
        do: key
  end

  # 装入单元（只装 `wanted` 里的页的单元，已驻留的粗层片段跳过）：经同一写入口、不判脏，补页索引与 `remembered`。
  defp install(state, wanted, all_units) do
    units =
      for {unit, value} <- all_units, adopt_unit?(state, wanted, unit) do
        case unit do
          {:chunk, :damage, _} ->
            {unit, VoxelRegion.World.Catalogs.restore_rows(state.properties, value)}

          {:page, :identity, _} ->
            {unit,
             %{
               value
               | damage: VoxelRegion.World.Catalogs.restore_rows(state.properties, value.damage)
             }}

          _ ->
            {unit, value}
        end
      end

    dirty = Map.get(state, :page_dirty, MapSet.new())
    touched = Map.get(state, :owners_touched, MapSet.new())
    written = Map.get(state, :written, MapSet.new())
    before_instances = state.instances
    before_owners = state.attachment_owners

    # 身份先于属性行（g=2/3 行的单元读 owner 的 home）；逐格 damage 子块按批归并一次并入 state.damage，减少大表反复路径复制。
    {identity, rest} =
      Enum.split_with(units, fn {unit, _} ->
        match?({:page, segment, _} when segment in [:identity, :covers], unit)
      end)

    {chunk_damage, other_rest} =
      Enum.split_with(rest, fn {unit, _} -> match?({:chunk, :damage, _}, unit) end)

    state =
      Enum.reduce(identity ++ other_rest, state, fn {unit, value}, s ->
        put_unit(s, unit, value)
      end)

    state =
      case chunk_damage do
        [] ->
          state

        [{_, rows}] ->
          if map_size(rows) == 0,
            do: state,
            else: %{state | damage: Map.merge(state.damage, rows)}

        many ->
          batch =
            Enum.reduce(many, %{}, fn {_, rows}, acc ->
              if map_size(rows) == 0, do: acc, else: Map.merge(acc, rows)
            end)

          if map_size(batch) == 0,
            do: state,
            else: %{state | damage: Map.merge(state.damage, batch)}
      end

    # 仅 `:identity` 单元会新增 instances / attachment_owners；按增量提取 O(|delta|)，避免每批对全世界做 Map.drop。
    {new_instances, new_aids} =
      if identity == [] do
        {%{}, %{}}
      else
        {
          for(
            {{:page, :identity, _}, v} <- identity,
            {id, rec} <- v.instances,
            not Map.has_key?(before_instances, id),
            into: %{},
            do: {id, rec}
          ),
          for(
            {{:page, :identity, _}, v} <- identity,
            {aid, rec} <- v.attachment_owners,
            not Map.has_key?(before_owners, aid),
            into: %{},
            do: {aid, rec}
          )
        }
      end

    identity_damage_rows =
      for {{:page, :identity, _}, v} <- identity, row <- Map.values(v.damage), do: row

    loaded_rows =
      Enum.reduce(chunk_damage, identity_damage_rows, fn {_, rows}, acc ->
        Enum.reduce(rows, acc, fn {_, row}, a -> [row | a] end)
      end)

    state = index_loaded(state, new_instances, new_aids, chunk_damage, identity_damage_rows)

    fine_keys =
      for {_, %{fine: _} = row} <- new_instances,
          r <- VoxelRegion.World.Fine.regions(row),
          do: {0, r}

    state =
      if fine_keys == [],
        do: state,
        else: %{state | snapshots: Enum.into(fine_keys, state.snapshots)}

    loaded = %{
      instances: new_instances,
      attachment_owners: new_aids,
      liquid_active:
        for(
          {{:chunk, :liquid_active, _}, cells} <- units,
          cell <- cells,
          into: MapSet.new(),
          do: cell
        ),
      sources: for({{:chunk, :sources, _}, cells} <- units, kv <- cells, into: %{}, do: kv)
    }

    state = %{state | pages: remember_loaded(state.pages, loaded)}

    # 只有真装入了影响区域载荷字节的单元才可能让此前按缺页物化的缓存过时：
    # L0 几何/覆写/液体/身份只失效 L0；粗层片段与覆写只失效对应单层级；纯属性/元数据块零失效。
    filled =
      Enum.reduce(units, MapSet.new(fine_keys), fn {unit, _}, acc ->
        case payload_invalidation_key(unit) do
          nil -> acc
          key -> MapSet.put(acc, key)
        end
      end)
      |> MapSet.to_list()

    state = invalidate_keys(state, filled)

    {Map.merge(state, %{page_dirty: dirty, owners_touched: touched, written: written}),
     new_instances, loaded_rows}
  end

  defp adopt_unit?(state, wanted, {:fragment, _, {level, page}}),
    do:
      not fragment_resident?(state, level, page) and
        (MapSet.member?(wanted, {0, page}) or
           MapSet.member?(wanted, {level, coarse_region(level, page)}))

  defp adopt_unit?(_state, wanted, {:chunk, _, chunk}),
    do: MapSet.member?(wanted, {0, chunk_region(chunk)})

  defp adopt_unit?(_state, wanted, {:page, _, key}), do: MapSet.member?(wanted, key)

  defp payload_invalidation_key({:chunk, seg, chunk})
       when seg in [:overlay, :refined, :attachments, :liquid_units, :macro_owners],
       do: {0, chunk_region(chunk)}

  defp payload_invalidation_key({:page, :identity, {0, region}}), do: {0, region}
  defp payload_invalidation_key({:page, :base, key}), do: key
  defp payload_invalidation_key({:page, :coarse_overlay, key}), do: key

  defp payload_invalidation_key({:fragment, _, {level, page}}),
    do: {level, coarse_region(level, page)}

  defp payload_invalidation_key(_unit), do: nil

  defp unit_key({:chunk, _, chunk}), do: {0, chunk_region(chunk)}
  defp unit_key({:fragment, _, {_, page}}), do: {0, page}
  defp unit_key({:page, _, key}), do: key

  # 装入的身份与属性行进页索引（与 `remember/2` 同一归属规则，不判脏）；`remembered` 换成装入后的整表，下一笔提交只比较其后的改动。
  defp index_loaded(state, instances, aids, chunk_damage, identity_rows) do
    index = state.pages

    {homes, members, children, fine_refs, fine_index} =
      Enum.reduce(
        instances,
        {index.instance_home, index.home_instances, index.children,
         Map.get(index, :fine_refs, %{}),
         Map.get(index, :fine, VoxelRegion.World.Fine.empty_index())},
        fn {id, i}, {homes, members, children, fine_refs, fine_index} ->
          region = instance_home(i)
          {fine_refs, _} = add_fine_refs(fine_refs, MapSet.new(), id, i)
          fine_index = VoxelRegion.World.Fine.index_put(fine_index, id, i)

          {Map.put(homes, id, region),
           Map.update(members, region, MapSet.new([id]), &MapSet.put(&1, id)),
           link(children, Map.get(i, :parent_id, {0, 0}), id), fine_refs, fine_index}
        end
      )

    index = %{
      index
      | instance_home: homes,
        home_instances: members,
        children: children,
        fine_refs: fine_refs,
        fine: fine_index
    }

    {homes, members} =
      Enum.reduce(aids, {index.aid_home, index.home_aids}, fn {aid, {owner, _}},
                                                              {homes, members} ->
        region = Map.fetch!(index.instance_home, owner)

        {Map.put(homes, aid, region),
         Map.update(members, region, MapSet.new([aid]), &MapSet.put(&1, aid))}
      end)

    unit_damage =
      Enum.reduce(chunk_damage, index.unit_damage, fn {unit, rows}, acc ->
        if map_size(rows) == 0 do
          acc
        else
          set = MapSet.new(Map.keys(rows))
          Map.update(acc, unit, set, &MapSet.union(&1, set))
        end
      end)

    index = %{index | aid_home: homes, home_aids: members, unit_damage: unit_damage}
    index = index_loaded_damage(index, identity_rows)

    %{state | pages: index}
  end

  defp index_loaded_damage(index, []), do: index

  defp index_loaded_damage(index, rows) do
    existing = index.damage_home

    {fresh_homes, by_unit, overwrites} =
      Enum.reduce(rows, {%{}, %{}, []}, fn row, {fh, bu, ov} ->
        key = Damage.key(row)

        if is_map_key(existing, key) do
          {fh, bu, [{key, row} | ov]}
        else
          unit = damage_unit(index, row)
          {Map.put(fh, key, unit), Map.update(bu, unit, [key], &[key | &1]), ov}
        end
      end)

    index =
      if map_size(fresh_homes) == 0 do
        index
      else
        unit_damage =
          Enum.reduce(by_unit, index.unit_damage, fn {unit, keys}, acc ->
            set = MapSet.new(keys)
            Map.update(acc, unit, set, &MapSet.union(&1, set))
          end)

        %{index | damage_home: Map.merge(existing, fresh_homes), unit_damage: unit_damage}
      end

    case overwrites do
      [] ->
        index

      list ->
        {index, _} =
          Enum.reduce(Enum.reverse(list), {index, MapSet.new()}, fn {key, row}, acc ->
            damage(acc, key, row)
          end)

        index
    end
  end

  # 装入的键并入 `remembered`（评审 A3 / F5）：只加本次接纳的页带来的键，不把别处自上次记住以来、尚未提交的差异（如热步中途耗尽的热源）
  # 一起抹成“已记住”——否则那笔提交收尾时比较不出差异、漏判脏，重启会复活旧值。
  defp remember_loaded(index, loaded) do
    r = index.remembered

    %{
      index
      | remembered: %{
          r
          | instances: Map.merge(r.instances || %{}, loaded.instances),
            attachment_owners: Map.merge(r.attachment_owners || %{}, loaded.attachment_owners),
            liquid_active: MapSet.union(r.liquid_active || MapSet.new(), loaded.liquid_active),
            sources: Map.merge(r.sources || %{}, loaded.sources)
        }
    }
  end

  # 新驻留页及其同层 1 格 ring 邻页的载荷缓存可能是装页前按缺页物化的：按真实层级精确失效，绝不跨层误清 L1–L5。
  defp invalidate_keys(state, []), do: state

  defp invalidate_keys(state, keys) do
    has_cache = VoxelRegion.World.Cache.stats(state.cache).namespaces.payload.entries > 0

    has_inflight =
      map_size(get_in(state, [:page_load, :preparations]) || %{}) > 0 or
        map_size(Map.get(state, :canonical_snapshots, %{})) > 0

    has_liquid = map_size(state.liquid_adopted) > 0

    cond do
      not has_cache and not has_inflight and not has_liquid ->
        state

      not has_cache and not has_inflight ->
        l0 = for {0, _} = key <- keys, do: key

        if l0 == [] do
          state
        else
          regions = for {0, coord} <- expand(l0), do: coord
          %{state | liquid_adopted: Map.drop(state.liquid_adopted, regions)}
        end

      true ->
        expanded = expand(keys)
        state = Enum.reduce(expanded, state, &Payloads.cache_delete(&2, &1))

        if has_liquid do
          liquid_regions = for {0, coord} <- expanded, do: coord

          if liquid_regions == [] do
            state
          else
            %{state | liquid_adopted: Map.drop(state.liquid_adopted, liquid_regions)}
          end
        else
          state
        end
    end
  end

  defp follow_ups(state, keys, new_instances, located) do
    homes = for {_, %{home: home}} <- located, not resident?(state, {0, home}), do: {0, home}

    # 新页上引用的身份：按页级唯一归属索引读取（O(唯一归属数)），不再逐微格/逐宏格扫描。
    l0 = for {0, page} <- keys, do: page

    referenced =
      Enum.reduce(l0, MapSet.new(), fn page, acc ->
        acc = Enum.into(Map.keys(Map.get(state.refined_region_owners, page, %{})), acc)
        acc = Enum.into(page_macro_owners(state, page), acc)
        acc = Enum.into(Map.get(Map.get(state.pages, :fine_refs, %{}), page, MapSet.new()), acc)
        Enum.reduce(page_attachment_aids(state, page), acc, &MapSet.put(&2, {:aid, &1}))
      end)

    unknown = for id <- referenced, not known?(state, id), do: id

    # 新装入的实例：整树要完整——父链走到根且根的覆盖页都驻留；链断（父在别页）就按该实例定位根。
    {orphans, roots} =
      Enum.reduce(new_instances, {[], MapSet.new()}, fn {id, _}, {orphans, roots} ->
        case chain_root(state.instances, id) do
          nil -> {[id | orphans], roots}
          root -> {orphans, MapSet.put(roots, root)}
        end
      end)

    covered =
      for root <- roots,
          page <- Map.get(state.pages.covers, root, MapSet.new()),
          not resident?(state, {0, page}),
          do: {0, page}

    {Enum.uniq(homes ++ covered), Enum.uniq(unknown ++ orphans)}
  end

  defp known?(state, {:aid, aid}), do: Map.has_key?(state.attachment_owners, aid)
  defp known?(state, id), do: Map.has_key?(state.instances, id)

  defp chain_root(instances, id) do
    case Map.fetch(instances, id) do
      :error ->
        nil

      {:ok, record} ->
        case Map.get(record, :parent_id, {0, 0}) do
          {0, 0} -> id
          parent -> chain_root(instances, parent)
        end
    end
  end

  defp put_unit(s, _unit, nil), do: s
  defp put_unit(s, {:chunk, :overlay, _}, cells), do: Edits.put_overlay_loaded(s, 0, cells)

  defp put_unit(s, {:page, :coarse_overlay, {level, _}}, cells),
    do: Edits.put_overlay_loaded(s, level, cells)

  defp put_unit(s, {:chunk, :refined, chunk}, cells),
    do: s |> Canonical.put_refined_loaded(cells) |> snapshot_chunk(chunk, cells)

  defp put_unit(s, {:chunk, :attachments, chunk}, slots),
    do: s |> Canonical.put_attachments_loaded(slots) |> snapshot_attachments_chunk(chunk, slots)

  defp put_unit(s, {:chunk, :liquid_units, chunk}, cells),
    do: s |> Canonical.put_liquid_loaded(cells) |> snapshot_chunk(chunk, cells)

  defp put_unit(s, {:chunk, :macro_owners, chunk}, cells),
    do: s |> Canonical.put_macro_owners_loaded(chunk, cells) |> snapshot_chunk(chunk, cells)

  defp put_unit(s, {:chunk, :liquid_active, _}, cells),
    do: %{s | liquid_active: MapSet.union(s.liquid_active, cells)}

  defp put_unit(s, {:chunk, :sources, _}, cells),
    do: %{s | thermal: %{s.thermal | sources: Map.merge(s.thermal.sources, cells)}}

  defp put_unit(s, {:chunk, :anima, _}, cells), do: %{s | anima: Map.merge(s.anima, cells)}

  defp put_unit(s, {:chunk, :epochs, chunk}, %VoxelRegion.EpochChunk{count: count} = cells)
       when count > 0,
       do: %{s | epochs: Map.put(s.epochs, chunk, cells)}

  defp put_unit(s, {:chunk, :placed_by, chunk}, cells) when map_size(cells) > 0,
    do: %{s | placed_by: Map.put(s.placed_by, chunk, cells)}

  defp put_unit(s, {:chunk, segment, _}, _empty) when segment in [:epochs, :placed_by], do: s

  defp put_unit(s, {:page, :identity, {0, region}}, v) do
    s =
      case Map.get(v, :fine_refs) do
        %MapSet{} = refs ->
          if MapSet.size(refs) == 0 do
            s
          else
            fine_refs =
              Map.update(Map.get(s.pages, :fine_refs, %{}), region, refs, &MapSet.union(&1, refs))

            %{s | pages: Map.put(s.pages, :fine_refs, fine_refs)}
          end

        _ ->
          s
      end

    %{
      s
      | instances: Map.merge(s.instances, v.instances),
        attachment_owners: Map.merge(s.attachment_owners, v.attachment_owners),
        damage: Map.merge(s.damage, v.damage)
    }
  end

  defp put_unit(s, {:page, :covers, _}, covers),
    do: %{s | pages: %{s.pages | covers: Map.merge(s.pages.covers, covers)}}

  defp put_unit(s, {:page, :activity, _}, _active), do: s

  # 地形基底与旧检查点换基底同一语义（`Log.rebase_region/2`）：进 `region_bases`、记为完整快照、丢源解码与缓存。
  defp put_unit(s, {:page, :base, key}, base) do
    s = s |> Payloads.cache_delete(key) |> VoxelRegion.World.DecodedCache.delete(key)

    %{
      s
      | region_bases: Map.put(s.region_bases, key, base),
        snapshots: MapSet.put(s.snapshots, key)
    }
  end

  # 粗层片段：structure 项经批量装页写入口装入（不判脏）；有 structure 或树冠的粗层区域（含 ring）按完整快照物化（与回放 structure 条目同一规则）。
  defp put_unit(s, {:fragment, :structure, key}, entries) do
    s = Canonical.put_structure_loaded(s, key, entries)
    %{s | snapshots: Enum.into(LogProjection.region_keys(Map.keys(entries)), s.snapshots)}
  end

  defp put_unit(s, {:fragment, :canopy, {level, _} = key}, fragment) do
    cells =
      for {cell, _} <- fragment.anchors,
          uniq: true,
          do: {level, VoxelRegion.World.Canopy.at_level(cell, level)}

    %{
      s
      | canopy: Map.put(s.canopy, key, fragment),
        snapshots: Enum.into(LogProjection.region_keys(cells), s.snapshots)
    }
  end

  # 有细节的格所在及以其为 ring 的 L0 区域都按完整快照物化（与回放区域后像、液体数量增量同一规则）。
  defp snapshot(s, cells),
    do: %{
      s
      | snapshots: Enum.into(LogProjection.region_keys(Enum.map(cells, &{0, &1})), s.snapshots)
    }

  # 16³ 附件子块快照范围：附件支撑最多向负侧延伸 1 微格（≤1 宏格），内部子块 [16..47] 的支撑严格落在本区 [15..47] 内 O(1)；
  # 边界子块沿原 Attachments.macros 精确求邻区，保证与逐槽写严格等价。
  defp snapshot_attachments_chunk(s, _chunk, slots) when map_size(slots) == 0, do: s

  defp snapshot_attachments_chunk(s, {cx, cy, cz}, slots) do
    if band(cx, 3) in [1, 2] and band(cy, 3) in [1, 2] and band(cz, 3) in [1, 2] do
      %{s | snapshots: MapSet.put(s.snapshots, {0, {bsr(cx, 2), bsr(cy, 2), bsr(cz, 2)}})}
    else
      snapshot(s, Attachments.macros(Map.keys(slots)))
    end
  end

  # 16³ 子块装页专用快照范围：不贴近 64³ 区域 1 格边界的内部子块只影响自身所在区域 O(1)；边界子块直接按位算邻区，免去中间列表分配。
  defp snapshot_chunk(s, _chunk, cells) when map_size(cells) == 0, do: s

  defp snapshot_chunk(s, {cx, cy, cz}, cells) do
    region_key = {0, {bsr(cx, 2), bsr(cy, 2), bsr(cz, 2)}}

    if band(cx, 3) in [1, 2] and band(cy, 3) in [1, 2] and band(cz, 3) in [1, 2] do
      %{s | snapshots: MapSet.put(s.snapshots, region_key)}
    else
      snapshots =
        Enum.reduce(cells, MapSet.put(s.snapshots, region_key), fn {{x, y, z}, _}, acc ->
          lx = band(x, 63)
          ly = band(y, 63)
          lz = band(z, 63)

          if lx > 0 and lx < 63 and ly > 0 and ly < 63 and lz > 0 and lz < 63 do
            acc
          else
            Enum.reduce(bsr(x - 1, 6)..bsr(x + 1, 6), acc, fn rxi, a1 ->
              Enum.reduce(bsr(y - 1, 6)..bsr(y + 1, 6), a1, fn ryi, a2 ->
                Enum.reduce(bsr(z - 1, 6)..bsr(z + 1, 6), a2, fn rzi, a3 ->
                  MapSet.put(a3, {0, {rxi, ryi, rzi}})
                end)
              end)
            end)
          end
        end)

      %{s | snapshots: snapshots}
    end
  end

  @doc "从全量状态重建页索引与覆盖页集合并清空脏集（迁移与全新世界启动；O(世界)，只在启动）。"
  def rebuild(state) do
    state =
      remember(Map.merge(state, %{pages: new(), owners_touched: MapSet.new()}), %{
        property_states: Map.values(state.damage)
      })

    rebuild_stacks(%{state | page_dirty: MapSet.new()})
  end
end
