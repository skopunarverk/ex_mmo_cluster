defmodule VoxelRegion.Prefab do
  @moduledoc "全局系统功能：VXPD v1–v10 发布 DAG（含 v10 单 occurrence 局部动作绑定）、v11 独立精细叶和 v13 可动关节；micro、宏格和初始附件共用 preorder occurrence，实际状态归 World。"
  alias MmoContracts.{BlueprintActions, VoxelMaterialCatalog}
  alias VoxelRegion.Prefab.MechanismCodec
  @max_macro MmoContracts.MovableParts.macro_limit()
  @max_micro MmoContracts.MovableParts.micro_limit()
  @runtime_limits [
    macro_cells: {@max_macro, :macro_cell_limit},
    micro_cells: {@max_micro, :micro_cell_limit},
    nodes: {128, :node_limit},
    depth: {8, :depth_limit},
    attachment_slots: {8192, :attachment_slot_limit}
  ]
  @tree_micro_limit 262_144
  @runtime_bytes 24 +
                   14 *
                     (elem(@runtime_limits[:macro_cells], 0) +
                        elem(@runtime_limits[:micro_cells], 0)) +
                   49 * (elem(@runtime_limits[:nodes], 0) - 1) +
                   21 * elem(@runtime_limits[:attachment_slots], 0) +
                   4 + 4 * 256 + BlueprintActions.max_section_bytes()
  @runtime_height 828 * VoxelRegion.Spatial.micro_resolution()

  @doc "工作台与发布入口共用的运行时预算；作者目录不受这些预算限制。"
  def limits,
    do:
      Map.new(@runtime_limits, fn {key, {limit, _}} -> {key, limit} end)
      |> Map.merge(%{
        tree_micro_cells: @tree_micro_limit,
        height_micro: @runtime_height,
        bytes: @runtime_bytes
      })

  @doc "已编译完整几何包围盒转到目标坐标；含全部子件与附件，沿用正交旋转的八角点变换。"
  def bounds(compiled, anchor, orientation),
    do: transform_bounds(compiled.summary.bounds, anchor, orientation)

  def load(path), do: load(path, nil)

  def load(path, runtime_path) do
    runtime =
      if runtime_path != nil and File.exists?(runtime_path),
        do: read_definitions(runtime_path),
        else: %{}

    {:ok, catalog} = publish(Map.merge(read_definitions(path), runtime))
    catalog
  end

  @doc "D3-2 运行时发布记录：<hex>.pub = <<序号::32, cid::64, 名称::binary>>（Hello18 前的 12 字节记录即空名），按序号排列，字节取同名 .vxpd。"
  def load_published(dir) do
    # expand 统一分隔符：wildcard 把 Windows 反斜杠当转义。
    Path.wildcard(Path.expand("*.pub", dir))
    |> Enum.map(fn path ->
      <<ordinal::32, cid::64, name::binary>> = File.read!(path)
      bytes = VoxelRegion.Prefab.DiskCodec.read_file!(Path.rootname(path) <> ".vxpd")
      {ordinal, %{id: :crypto.hash(:sha256, bytes), publisher: cid, name: name, bytes: bytes}}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc "玩家发布名称的信任边界：合法 UTF-8、无控制字符（Unicode Cc）、至多 48 字节；空名合法。"
  def check_name(name) do
    if byte_size(name) <= 48 and String.valid?(name) and not String.match?(name, ~r/\p{Cc}/u),
      do: :ok,
      else: {:error, :invalid_name}
  end

  defp read_definitions(nil), do: %{}

  defp read_definitions(path) do
    File.ls!(path)
    |> Enum.filter(&(Path.extname(&1) == ".vxpd"))
    |> Map.new(fn name ->
      bytes = VoxelRegion.Prefab.DiskCodec.read_file!(Path.join(path, name))
      {:ok, definition} = decode(bytes)
      {:crypto.hash(:sha256, bytes), definition}
    end)
  end

  @doc "草稿排序后按内容寻址。普通定义无绑定 v3、有绑定 v4、含显式作业绑定 v10；机构定义格心 v5、选面 v6、术式面灯 v7、固定热板 v8、固定指示灯 v9；独立精细叶 v11；可动关节 v13。"
  def encode(%{fine: _, raw: bytes}), do: bytes

  def encode(definition) do
    cells = Enum.sort(definition.cells)
    macros = Enum.sort(Map.get(definition, :macro_cells, []))
    children = Enum.sort_by(definition.children, & &1.slot)
    attachments = Enum.sort_by(Map.get(definition, :attachments, []), & &1.slot)
    bindings = Enum.sort(Map.get(definition, :presentation_bindings, %{}))
    mechanism = Map.get(definition, :mechanism)
    actions = Map.get(definition, :action_bindings, [])

    if mechanism != nil and actions != [],
      do: raise(ArgumentError, "mechanism definition cannot carry action_bindings")

    if actions != [] and not valid_action_triggers?(actions, cells, macros),
      do:
        raise(ArgumentError, "action_bindings triggers must reference occupied definition cells")

    joints = Map.get(definition, :movable_joints, [])

    if joints != [] and (mechanism != nil or actions != []),
      do: raise(ArgumentError, "关节与机构、作业绑定互斥")

    {version, tail} =
      cond do
        joints != [] -> {13, MmoContracts.MovableParts.encode_section(joints)}
        mechanism != nil -> MechanismCodec.encode(mechanism, cells, macros)
        actions != [] -> {10, BlueprintActions.encode_section(actions)}
        bindings == [] -> {3, []}
        true -> {4, []}
      end

    IO.iodata_to_binary([
      <<"VXPD", version::32-little, length(cells)::32-little>>,
      encode_cells(cells),
      <<length(children)::32-little>>,
      for(
        %{slot: slot, definition_id: id, anchor: {x, y, z}, orientation: o} <- children,
        do:
          <<slot::32-little, id::binary-size(32), x::signed-little-32, y::signed-little-32,
            z::signed-little-32, o>>
      ),
      <<length(attachments)::32-little>>,
      for(
        %{slot: slot, kind: kind, axis: axis, anchor: {x, y, z}, size: size, material: m} <-
          attachments,
        do:
          <<slot::32-little, kind, axis, x::signed-little-32, y::signed-little-32,
            z::signed-little-32, size, m::16-little>>
      ),
      <<length(macros)::32-little>>,
      encode_cells(macros),
      if(version >= 4,
        do: [
          <<length(bindings)::32-little>>,
          for({m, p} <- bindings, do: <<m::16-little, p::16-little>>)
        ],
        else: []
      ),
      tail
    ])
  end

  defp encode_cells(cells),
    do:
      for(
        {{x, y, z}, m} <- cells,
        do: <<x::signed-little-32, y::signed-little-32, z::signed-little-32, m::16-little>>
      )

  def decode(<<"VXPD", 11::32-little, _::binary>> = bytes), do: __MODULE__.Fine.decode(bytes)
  def decode(bytes), do: decode_definition(bytes, false)

  defp decode_definition(
         <<"VXPD", mechanism_version::32-little, n::32-little, cells::binary-size(n * 14), 0::32,
           0::32, m::32-little, macros::binary-size(m * 14), b::32-little,
           bindings::binary-size(b * 4), tail::binary>>,
         bounded
       )
       when mechanism_version in 5..9 and (n + m) in 1..128 and b <= m do
    version = if b == 0, do: 3, else: 4
    suffix = if b == 0, do: <<>>, else: <<b::32-little, bindings::binary>>

    base =
      <<"VXPD", version::32-little, n::32-little, cells::binary, 0::64, m::32-little,
        macros::binary, suffix::binary>>

    with {:ok, d} <- decode_definition(base, bounded),
         %{macro_micro: []} <- overlaps(d.cells, d.macro_cells),
         {:ok, meta} <- MechanismCodec.decode(mechanism_version, tail, d.cells, d.macro_cells) do
      {:ok, Map.put(d, :mechanism, meta)}
    else
      _ -> {:error, :invalid_definition}
    end
  end

  defp decode_definition(
         <<"VXPD", version::32-little, n::32-little, cells::binary-size(n * 14), count::32-little,
           children::binary-size(count * 49), a::32-little, attachments::binary-size(a * 21),
           m::32-little, macros::binary-size(m * 14), b::32-little, bindings::binary-size(b * 4),
           action_tail::binary>>,
         bounded
       )
       when version in [10, 13] and b <= 65535 do
    base =
      <<"VXPD", 3::32-little, n::32-little, cells::binary, count::32-little, children::binary,
        a::32-little, attachments::binary, m::32-little, macros::binary>>

    pairs =
      for <<material::16-little, presentation::16-little <- bindings>>,
        do: {material, presentation}

    materials = Enum.map(pairs, &elem(&1, 0))

    with {:ok, definition} <- decode_definition(base, bounded),
         true <- materials == Enum.sort(Enum.uniq(materials)),
         true <-
           Enum.all?(pairs, fn {material, presentation} ->
             presentation > 0 and
               Enum.any?(definition.macro_cells, fn {_, m} -> m == material end)
           end),
         {:ok, key, actions} <- extensions(version, action_tail, definition) do
      definition =
        if b > 0,
          do: Map.put(definition, :presentation_bindings, Map.new(pairs)),
          else: definition

      {:ok, Map.put(definition, key, actions)}
    else
      _ -> {:error, :invalid_definition}
    end
  end

  defp decode_definition(
         <<"VXPD", 4::32-little, n::32-little, cells::binary-size(n * 14), count::32-little,
           children::binary-size(count * 49), a::32-little, attachments::binary-size(a * 21),
           m::32-little, macros::binary-size(m * 14), b::32-little, bindings::binary>>,
         bounded
       )
       when b > 0 and b <= 65535 and byte_size(bindings) == b * 4 do
    base =
      <<"VXPD", 3::32-little, n::32-little, cells::binary, count::32-little, children::binary,
        a::32-little, attachments::binary, m::32-little, macros::binary>>

    pairs =
      for <<material::16-little, presentation::16-little <- bindings>>,
        do: {material, presentation}

    materials = Enum.map(pairs, &elem(&1, 0))

    with {:ok, definition} <- decode_definition(base, bounded),
         true <- materials == Enum.sort(Enum.uniq(materials)),
         true <-
           Enum.all?(pairs, fn {material, presentation} ->
             presentation > 0 and
               Enum.any?(definition.macro_cells, fn {_, m} -> m == material end)
           end) do
      {:ok, Map.put(definition, :presentation_bindings, Map.new(pairs))}
    else
      _ -> {:error, :invalid_definition}
    end
  end

  defp decode_definition(
         <<"VXPD", version::32-little, n::32-little, body::binary-size(n * 14), count::32-little,
           children::binary-size(count * 49), tail::binary>>,
         bounded
       )
       when version in [1, 2, 3] do
    with :ok <- count_limit(:micro_cells, n, bounded),
         :ok <- count_limit(:nodes, count + 1, bounded),
         {:ok, attachments, macro_cells} <- decode_tail(version, tail, bounded) do
      cells = decode_cells(body)

      refs =
        for <<slot::32-little, id::binary-size(32), x::signed-little-32, y::signed-little-32,
              z::signed-little-32, o::8 <- children>>,
            do: %{slot: slot, definition_id: id, anchor: {x, y, z}, orientation: o}

      slots = Enum.map(refs, & &1.slot)

      with true <-
             n + count + length(attachments) + length(macro_cells) > 0 and valid_cells?(cells) and
               valid_cells?(macro_cells) and
               slots == Enum.sort(Enum.uniq(slots)) and Enum.all?(refs, &(&1.orientation < 24)),
           do:
             {:ok,
              %{cells: cells, macro_cells: macro_cells, children: refs, attachments: attachments}},
           else: (_ -> {:error, :invalid_definition})
    end
  end

  defp decode_definition(_, _), do: {:error, :invalid_definition}

  defp decode_cells(body),
    do:
      for(<<x::signed-little-32, y::signed-little-32, z::signed-little-32, m::16-little <- body>>,
        do: {{x, y, z}, m}
      )

  defp valid_cells?(cells) do
    coords = Enum.map(cells, &elem(&1, 0))

    coords == Enum.sort(Enum.uniq(coords)) and
      Enum.all?(cells, fn {_, m} -> m != 0 and VoxelMaterialCatalog.valid_id?(m) end)
  end

  # 每条作业绑定的挂载块必须落在定义自身实际占用的宏格或微格所在宏格内，禁止绑在空气上。
  defp valid_action_triggers?(actions, cells, macros) do
    occupied =
      MapSet.new(
        Enum.map(macros, &elem(&1, 0)) ++
          Enum.map(cells, fn {micro, _} -> elem(macro_slot(micro), 0) end)
      )

    Enum.all?(actions, fn
      %{triggers: triggers} when is_list(triggers) and triggers != [] ->
        Enum.all?(triggers, &MapSet.member?(occupied, &1))

      _ ->
        false
    end)
  end

  defp decode_tail(1, <<>>, _), do: {:ok, [], []}

  defp decode_tail(version, <<n::32-little, body::binary-size(n * 21), tail::binary>>, bounded)
       when version in [2, 3] do
    with :ok <- count_limit(:attachment_slots, n, bounded),
         {:ok, attachments} <- decode_attachments(body),
         {:ok, macro_cells} <- decode_macros(version, tail, bounded),
         do: {:ok, attachments, macro_cells}
  end

  defp decode_tail(_, _, _), do: {:error, :invalid_definition}
  defp decode_macros(2, <<>>, _), do: {:ok, []}

  defp decode_macros(3, <<n::32-little, body::binary>>, bounded) when byte_size(body) == n * 14 do
    with :ok <- count_limit(:macro_cells, n, bounded), do: {:ok, decode_cells(body)}
  end

  defp decode_macros(_, _, _), do: {:error, :invalid_definition}

  defp decode_attachments(body) do
    groups =
      for <<slot::32-little, kind, axis, x::signed-little-32, y::signed-little-32,
            z::signed-little-32, size, material::16-little <- body>>,
          do: %{
            slot: slot,
            kind: kind,
            axis: axis,
            anchor: {x, y, z},
            size: size,
            material: material
          }

    slots = Enum.map(groups, & &1.slot)

    if slots == Enum.sort(Enum.uniq(slots)) and
         Enum.all?(groups, fn g ->
           g.kind in [0, 1] and g.axis in 0..2 and
             g.size in [1, VoxelRegion.Spatial.micro_resolution()] and
             MmoContracts.Voxel.Attachments.material?(g.material)
         end), do: {:ok, groups}, else: {:error, :invalid_definition}
  end

  def publish(definitions) do
    # 多个定义不合法时报告的是 id 序首个（不取 map 遍历次序）。
    Enum.reduce_while(Enum.sort(Map.keys(definitions)), {:ok, %{}}, fn id, {:ok, catalog} ->
      case publish_one(definitions, id) do
        {:ok, compiled} -> {:cont, {:ok, Map.put(catalog, id, compiled)}}
        error -> {:halt, error}
      end
    end)
  end

  defp publish_one(definitions, id) do
    case Map.get(definitions, id) do
      %{fine: _} = leaf -> __MODULE__.Fine.compile(leaf)
      _ -> ordinary(definitions, id)
    end
  end

  defp ordinary(definitions, id) do
    with {:ok, geometry, diagnostics} <- definition_geometry(definitions, id) do
      if diagnostics.publishable, do: {:ok, geometry}, else: {:error, diagnostics.error}
    end
  end

  defp definition_geometry(definitions, id) do
    with {:ok, macro_aligned} <- references(definitions, id, MapSet.new()),
         nodes = expand_definition(definitions, id, {0, 0, 0}, 0, nil, 0, []) |> elem(0),
         cells = Enum.flat_map(nodes, & &1.cells),
         macros = Enum.flat_map(nodes, & &1.macro_cells) do
      fine_solid_cells =
        for node <- nodes,
            node.fine != nil and MmoContracts.Voxel.Fine.solid?(node.fine),
            c <-
              MmoContracts.Voxel.Fine.cells(%{
                fine: node.fine,
                anchor: node.anchor,
                orientation: node.orientation
              }),
            do: c

      fine_decor_cells =
        for node <- nodes,
            node.fine != nil and not MmoContracts.Voxel.Fine.solid?(node.fine),
            c <-
              MmoContracts.Voxel.Fine.cells(%{
                fine: node.fine,
                anchor: node.anchor,
                orientation: node.orientation
              }),
            do: c

      base_overlaps = overlaps(cells ++ fine_solid_cells, macros)
      decor_dups = duplicate_coords(fine_decor_cells)

      overlaps =
        if decor_dups == [],
          do: base_overlaps,
          else: Map.update!(base_overlaps, :micro_cells, &Enum.sort(Enum.uniq(&1 ++ decor_dups)))

      error =
        if Enum.any?(overlaps, fn {_, points} -> points != [] end) do
          :overlapping_definition
        else
          case attachment_definition(nodes, cells, macros, fine_solid_cells) do
            :ok -> nil
            {:error, reason} -> reason
          end
        end

      # 发布目录长期不变；节点体素保存为二进制，避免每次世界 GC 扫描展开坐标。
      summary = compiled_summary(nodes)
      material_counts = material_counts(nodes, cells, macros)

      nodes =
        Enum.map(nodes, fn node ->
          %{
            node
            | cells: :erlang.term_to_binary(node.cells),
              macro_cells: :erlang.term_to_binary(node.macro_cells)
          }
        end)

      definition = Map.fetch!(definitions, id)

      {:ok,
       %{
         nodes: nodes,
         has_macro_cells: macro_aligned,
         definition: definition,
         summary: summary,
         material_counts: material_counts,
         child_ids: Enum.map(definition.children, &:binary.copy(&1.definition_id)),
         presentation_bindings: Map.get(definition, :presentation_bindings, %{}),
         action_bindings: Map.get(definition, :action_bindings, [])
       }, %{publishable: error == nil, error: error, overlaps: overlaps}}
    end
  end

  defp material_counts(nodes, cells, macros) do
    count = fn values -> values |> Map.new() |> Map.values() |> Enum.frequencies() end

    attachments =
      for node <- nodes, g <- node.attachments, {kind, _, _} <- g.slots, do: {kind, g.material}

    fine =
      Enum.reduce(nodes, %{}, fn
        %{fine: %{counts: counts}}, acc -> Map.merge(acc, counts, fn _, a, b -> a + b end)
        _, acc -> acc
      end)

    %{
      micro: count.(cells),
      macro: count.(macros),
      attachments: Enum.frequencies(attachments),
      fine: fine
    }
  end

  @doc "已接纳不可变定义闭包的指定根几何；不重新套用玩家草稿预算，不重编码改变旧版身份。"
  def compile_id(definitions, id), do: publish_one(definitions, id)

  @doc "运行时单根发布边界：先按每次引用合并预算与包围盒，再展开和验证实际几何。"
  def compile(bytes, catalog) do
    with {:ok, id, definitions} <- runtime_definition(bytes, catalog),
         {:ok, compiled} <- publish_one(definitions, id),
         do: {:ok, id, compiled}
  end

  @doc "有界草稿预览：复用发布展开与几何判据，冲突坐标完整保留。geometry 仅供查看，不能作为发布凭证。"
  def preview(bytes, catalog) do
    with {:ok, id, definitions} <- runtime_definition(bytes, catalog),
         {:ok, geometry, diagnostics} <- definition_geometry(definitions, id),
         do: {:ok, id, geometry, diagnostics}
  end

  @doc "玩家草稿的唯一解码接纳边界，供异步准备先确定子id闭包。"
  def runtime_input(bytes) when is_binary(bytes) and byte_size(bytes) > @runtime_bytes,
    do: {:error, :definition_bytes_limit}

  def runtime_input(<<"VXPD", 11::32-little, _::binary>>), do: {:error, :fine_unsupported}

  def runtime_input(bytes) when is_binary(bytes) do
    with {:ok, definition} <- decode_definition(bytes, true),
         do: {:ok, :crypto.hash(:sha256, bytes), definition}
  end

  def runtime_input(_), do: {:error, :invalid_definition}

  @doc "已解码草稿与本请求子闭包沿原预算和几何判据编译。"
  def compile_input(id, definition, descriptors, definitions, kind)
      when kind in [:compile, :preview] do
    with {:ok, _summary} <- runtime_summary(definition, descriptors) do
      definitions = Map.put(definitions, id, definition)

      case if(kind == :compile,
             do: publish_one(definitions, id),
             else: definition_geometry(definitions, id)
           ) do
        {:ok, geometry} -> {:ok, id, geometry}
        {:ok, geometry, diagnostics} -> {:ok, id, geometry, diagnostics}
        error -> error
      end
    end
  end

  defp runtime_definition(bytes, catalog) when is_binary(bytes) do
    with {:ok, id, definition} <- runtime_input(bytes),
         {:ok, _summary} <- runtime_summary(definition, catalog),
         definitions =
           Map.new(catalog, fn {key, value} -> {key, value.definition} end)
           |> Map.put(id, definition),
         do: {:ok, id, definitions}
  end

  defp runtime_definition(_, _), do: {:error, :invalid_definition}

  defp count_limit(_, _, false), do: :ok

  defp count_limit(field, count, true) do
    {limit, reason} = Keyword.fetch!(@runtime_limits, field)
    if count <= limit, do: :ok, else: {:error, reason}
  end

  defp summary_limit(summary, tree?) do
    result =
      Enum.reduce_while(@runtime_limits, :ok, fn
        {:micro_cells, _}, :ok when tree? ->
          if Map.fetch!(summary, :micro_cells) <= @tree_micro_limit,
            do: {:cont, :ok},
            else: {:halt, {:error, :micro_cell_limit}}

        {key, _}, :ok ->
          case count_limit(key, Map.fetch!(summary, key), true) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
      end)

    case {result, summary.bounds} do
      {:ok, {lo, hi}} ->
        if elem(hi, 1) - elem(lo, 1) <= @runtime_height, do: :ok, else: {:error, :bounds_limit}

      _ ->
        result
    end
  end

  defp runtime_summary(definition, catalog) do
    summary = local_summary(definition)

    with :ok <- summary_limit(summary, false) do
      Enum.reduce_while(definition.children, {:ok, summary}, fn child, {:ok, summary} ->
        case Map.fetch(catalog, child.definition_id) do
          :error ->
            {:halt, {:error, :definition_not_found}}

          {:ok, compiled} ->
            summary = merge_summary(summary, compiled.summary, child.anchor, child.orientation)

            case summary_limit(summary, true) do
              :ok -> {:cont, {:ok, summary}}
              error -> {:halt, error}
            end
        end
      end)
    end
  end

  defp local_summary(definition) do
    macros = Map.get(definition, :macro_cells, [])
    attachments = Map.get(definition, :attachments, [])

    bounds =
      Enum.reduce(attachments, volume_bounds(definition.cells, macros), fn g, bounds ->
        union_bounds(bounds, slot_bounds(g.kind, g.axis, g.anchor, g.size))
      end)

    %{
      macro_cells: length(macros),
      micro_cells: length(definition.cells),
      nodes: 1,
      depth: 1,
      bounds: bounds,
      attachment_slots:
        Enum.sum(
          Enum.map(attachments, fn g -> if g.kind == 0, do: g.size * g.size, else: g.size end)
        )
    }
  end

  defp merge_summary(parent, child, anchor, orientation) do
    merged =
      Enum.reduce([:macro_cells, :micro_cells, :nodes, :attachment_slots], parent, fn key, s ->
        Map.update!(s, key, &(&1 + Map.fetch!(child, key)))
      end)

    %{
      merged
      | depth: max(parent.depth, child.depth + 1),
        bounds: union_bounds(parent.bounds, transform_bounds(child.bounds, anchor, orientation))
    }
  end

  defp compiled_summary(nodes) do
    {summary, _depths} =
      Enum.with_index(nodes)
      |> Enum.reduce(
        {%{
           macro_cells: 0,
           micro_cells: 0,
           nodes: length(nodes),
           depth: 0,
           bounds: nil,
           attachment_slots: 0
         }, %{}},
        fn {node, index}, {s, depths} ->
          depth = if node.parent == nil, do: 1, else: Map.fetch!(depths, node.parent) + 1
          slots = for g <- node.attachments, slot <- g.slots, do: slot

          fine_cells =
            if node.fine != nil,
              do:
                MmoContracts.Voxel.Fine.cells(%{
                  fine: node.fine,
                  anchor: node.anchor,
                  orientation: node.orientation
                }),
              else: []

          bounds =
            Enum.reduce(
              slots,
              volume_bounds(node.cells ++ fine_cells, node.macro_cells),
              fn {kind, axis, p}, b -> union_bounds(b, slot_bounds(kind, axis, p, 1)) end
            )

          {%{
             s
             | macro_cells: s.macro_cells + length(node.macro_cells),
               micro_cells: s.micro_cells + length(node.cells),
               depth: max(s.depth, depth),
               bounds: union_bounds(s.bounds, bounds),
               attachment_slots: s.attachment_slots + length(slots)
           }, Map.put(depths, index, depth)}
        end
      )

    summary
  end

  defp volume_bounds(cells, macros) do
    Enum.reduce([{cells, 1}, {macros, VoxelRegion.Spatial.micro_resolution()}], nil, fn {cells,
                                                                                         scale},
                                                                                        bounds ->
      Enum.reduce(cells, bounds, fn {p, _}, bounds ->
        lo = for i <- 0..2, do: elem(p, i) * scale
        hi = Enum.map(lo, &(&1 + scale))
        union_bounds(bounds, {List.to_tuple(lo), List.to_tuple(hi)})
      end)
    end)
  end

  defp slot_bounds(kind, axis, p, size) do
    hi =
      for i <- 0..2,
          do:
            elem(p, i) +
              if((kind == 0 and i != axis) or (kind == 1 and i == axis), do: size, else: 0)

    {p, List.to_tuple(hi)}
  end

  defp transform_bounds(nil, _, _), do: nil

  defp transform_bounds({lo, hi}, anchor, orientation) do
    for x <- [elem(lo, 0), elem(hi, 0)],
        y <- [elem(lo, 1), elem(hi, 1)],
        z <- [elem(lo, 2), elem(hi, 2)],
        reduce: nil do
      bounds ->
        p = point({x, y, z}, anchor, orientation)
        union_bounds(bounds, {p, p})
    end
  end

  defp union_bounds(nil, b), do: b
  defp union_bounds(a, nil), do: a

  defp union_bounds({a, b}, {c, d}),
    do:
      {List.to_tuple(for i <- 0..2, do: min(elem(a, i), elem(c, i))),
       List.to_tuple(for i <- 0..2, do: max(elem(b, i), elem(d, i)))}

  defp overlaps(cells, macros) do
    macro_coords = MapSet.new(macros, &elem(&1, 0))

    macro_micro =
      for {micro, _} <- cells,
          macro = elem(macro_slot(micro), 0),
          MapSet.member?(macro_coords, macro),
          do: macro

    %{
      micro_cells: duplicate_coords(cells),
      macro_cells: duplicate_coords(macros),
      macro_micro: Enum.sort(Enum.uniq(macro_micro))
    }
  end

  defp duplicate_coords(cells) do
    {_, dups} =
      Enum.reduce(cells, {MapSet.new(), MapSet.new()}, fn {point, _}, {seen, dup} ->
        if MapSet.member?(seen, point),
          do: {seen, MapSet.put(dup, point)},
          else: {MapSet.put(seen, point), dup}
      end)

    dups |> MapSet.to_list() |> Enum.sort()
  end

  defp extensions(10, tail, d) do
    with {:ok, actions} <- BlueprintActions.decode_section(tail),
         true <- valid_action_triggers?(actions, d.cells, d.macro_cells),
         do: {:ok, :action_bindings, actions}
  end

  defp extensions(13, tail, d) do
    with {:ok, joints} <- MmoContracts.MovableParts.decode_section(tail),
         true <- Enum.all?(joints, fn j -> Enum.any?(d.children, &(&1.slot == j.child_slot)) end),
         do: {:ok, :movable_joints, joints}
  end

  defp valid_joints?(%{movable_joints: joints} = d, defs) do
    children = Map.new(d.children, &{&1.slot, &1})

    valid =
      Enum.all?(joints, fn j ->
        with %{definition_id: id} <- children[j.child_slot], %{} = leaf <- defs[id] do
          Map.get(leaf, :children, []) == [] and leaf[:mechanism] == nil and
            length(Map.get(leaf, :cells, [])) <= @max_micro and
            length(Map.get(leaf, :macro_cells, [])) <= @max_macro and
            leaf[:movable_joints] == nil and
            if leaf[:fine],
              do: MmoContracts.Voxel.Fine.solid?(leaf),
              else: leaf.cells != [] or Map.get(leaf, :macro_cells, []) != []
        else
          _ -> false
        end
      end)

    valid and MmoContracts.MovableParts.valid_groups?(joints) and
      Enum.all?([:closed, :open], fn phase ->
        Enum.group_by(joints, fn j ->
          if phase == :closed,
            do: :all,
            else: if(j.group_id == 0, do: {:solo, j.child_slot}, else: j.group_id)
        end)
        |> Enum.all?(fn {_, group} ->
          poses =
            for j <- group do
              pose = __MODULE__.Joints.pose(children[j.child_slot], j, phase)
              {pose, defs[pose.definition_id]}
            end

          cells =
            d.cells ++
              Enum.flat_map(poses, fn {p, l} ->
                if l[:fine],
                  do: MmoContracts.Voxel.Fine.cells(Map.put(p, :fine, l.fine)),
                  else: footprint(l.cells, p.anchor, p.orientation)
              end)

          macros =
            Map.get(d, :macro_cells, []) ++
              Enum.flat_map(poses, fn {p, l} ->
                transform_macros(Map.get(l, :macro_cells, []), p.anchor, p.orientation)
              end)

          Enum.all?(poses, fn {p, l} ->
            Map.get(l, :macro_cells, []) == [] or
              Enum.all?(
                Tuple.to_list(p.anchor),
                &(rem(&1, VoxelRegion.Spatial.micro_resolution()) == 0)
              )
          end) and
            Enum.all?(overlaps(cells, macros), fn {_, v} -> v == [] end) and
            joint_bounds?(volume_bounds(cells, macros))
        end)
      end)
  end

  defp valid_joints?(_, _), do: true

  defp joint_bounds?({lo, hi}) do
    elem(hi, 1) - elem(lo, 1) <= @runtime_height and
      Enum.all?(0..2, fn i -> elem(lo, i) >= -2_147_483_648 and elem(hi, i) <= 2_147_483_648 end)
  end

  defp references(definitions, id, path) do
    cond do
      MapSet.member?(path, id) ->
        {:error, :definition_cycle}

      not Map.has_key?(definitions, id) ->
        {:error, :definition_not_found}

      not valid_joints?(definitions[id], definitions) ->
        {:error, :invalid_definition}

      MapSet.size(path) > 0 and Map.get(definitions[id], :mechanism) != nil ->
        {:error, :nested_mechanism}

      true ->
        own_aligned =
          Map.get(definitions[id], :macro_cells, []) != [] or
            Map.get(definitions[id], :action_bindings, []) != []

        Enum.reduce_while(Map.get(definitions[id], :children, []), {:ok, own_aligned}, fn child,
                                                                                          {:ok,
                                                                                           has_macros} ->
          case references(definitions, child.definition_id, MapSet.put(path, id)) do
            {:ok, child_macros} ->
              if child_macros and
                   not Enum.all?(
                     Tuple.to_list(child.anchor),
                     &(rem(&1, VoxelRegion.Spatial.micro_resolution()) == 0)
                   ),
                 do: {:halt, {:error, :misaligned}},
                 else: {:cont, {:ok, has_macros or child_macros}}

            error ->
              {:halt, error}
          end
        end)
    end
  end

  defp expand_definition(definitions, id, anchor, orientation, parent, slot, nodes) do
    index = length(nodes)
    definition = Map.fetch!(definitions, id)

    node = %{
      definition_id: id,
      anchor: anchor,
      orientation: orientation,
      parent: parent,
      component_slot: slot,
      fine: Map.get(definition, :fine),
      cells: footprint(Map.get(definition, :cells, []), anchor, orientation),
      macro_cells: transform_macros(Map.get(definition, :macro_cells, []), anchor, orientation),
      attachments:
        Enum.map(Map.get(definition, :attachments, []), fn g ->
          %{
            slot: g.slot,
            material: g.material,
            slots:
              VoxelRegion.Attachments.footprint(g.kind, g.axis, g.anchor, g.size)
              |> Enum.map(&attachment_slot(&1, anchor, orientation))
          }
        end)
    }

    Enum.reduce(Map.get(definition, :children, []), {nodes ++ [node], index}, fn child,
                                                                                 {nodes, _} ->
      {nodes, _} =
        expand_definition(
          definitions,
          child.definition_id,
          point(child.anchor, anchor, orientation),
          compose(orientation, child.orientation),
          index,
          child.slot,
          nodes
        )

      {nodes, index}
    end)
  end

  # 用几何端点的包围盒变换面／棱，负轴只偏移有长度的轴；不套用体积格的三轴 -1。
  defp attachment_slot({kind, axis, p}, anchor, orientation) do
    endpoint =
      for d <- 0..2,
          into: [],
          do:
            elem(p, d) +
              if((kind == 0 and d != axis) or (kind == 1 and d == axis), do: 1, else: 0)

    a = point(p, anchor, orientation)
    b = point(List.to_tuple(endpoint), anchor, orientation)
    vector = point(put_elem({0, 0, 0}, axis, 1), {0, 0, 0}, orientation)
    axis = Enum.find(0..2, &(elem(vector, &1) != 0))
    {kind, axis, List.to_tuple(for d <- 0..2, do: min(elem(a, d), elem(b, d)))}
  end

  defp attachment_definition(nodes, cells, macros, fine_solid_cells) do
    slots = for node <- nodes, g <- node.attachments, s <- g.slots, do: s
    samples = Map.new(cells)
    macro_samples = Map.new(macros)
    fine_solid_macros = MapSet.new(fine_solid_cells, fn {m, _} -> elem(macro_slot(m), 0) end)

    cond do
      length(slots) != MapSet.size(MapSet.new(slots)) ->
        {:error, :overlapping_attachments}

      Enum.any?(slots, fn slot ->
        Enum.any?(VoxelRegion.Attachments.macros([slot]), &MapSet.member?(fine_solid_macros, &1))
      end) ->
        {:error, :overlapping_definition}

      not Enum.all?(slots, fn slot ->
        Enum.any?(
          VoxelRegion.Attachments.neighbors(slot),
          &VoxelMaterialCatalog.supports_attachments?(
            Map.get(samples, &1, Map.get(macro_samples, elem(macro_slot(&1), 0), 0))
          )
        )
      end) ->
        {:error, :unsupported_attachment}

      true ->
        :ok
    end
  end

  @doc "定义仅在首次放置展开；绑定到同一 preorder occurrence，恢复不得调用它重建附件。"
  def attachments(%{nodes: nodes}, anchor, orientation, birth) do
    for {node, index} <- Enum.with_index(nodes),
        g <- node.attachments,
        do: %{
          owner: {birth, index},
          slot: g.slot,
          material: g.material,
          slots: Enum.map(g.slots, &attachment_slot(&1, anchor, orientation))
        }
  end

  def occurrences(definition, anchor, orientation, birth, parent_id \\ {0, 0}, slot \\ 0),
    do: occurrence_rows(definition, anchor, orientation, birth, parent_id, slot, :cells)

  @doc "宏格与 micro 共用实例身份；返回宏格地址，不展开成微格。放置锚点由 World 检查对齐。"
  def macro_occurrences(definition, anchor, orientation, birth, parent_id \\ {0, 0}, slot \\ 0),
    do: occurrence_rows(definition, anchor, orientation, birth, parent_id, slot, :macro_cells)

  @doc "复合树内全部 Fine64 叶节点的展开实例元数据（共享同一 preorder occurrence 编号）。"
  def fine_occurrences(
        %{nodes: nodes},
        anchor,
        orientation,
        birth,
        parent_id \\ {0, 0},
        slot \\ 0
      ) do
    for {node, index} <- Enum.with_index(nodes), Map.get(node, :fine) != nil do
      parent = if node.parent == nil, do: parent_id, else: {birth, node.parent}

      row = %{
        definition_id: node.definition_id,
        anchor: point(node.anchor, anchor, orientation),
        orientation: compose(orientation, node.orientation),
        parent_id: parent,
        component_slot: if(node.parent == nil, do: slot, else: node.component_slot),
        fine: node.fine
      }

      {{birth, index}, row}
    end
  end

  defp occurrence_rows(%{nodes: nodes}, anchor, orientation, birth, parent_id, slot, field) do
    for {node, index} <- Enum.with_index(nodes), Map.get(node, :fine) == nil do
      parent = if node.parent == nil, do: parent_id, else: {birth, node.parent}

      metadata = %{
        definition_id: node.definition_id,
        anchor: point(node.anchor, anchor, orientation),
        orientation: compose(orientation, node.orientation),
        parent_id: parent,
        component_slot: if(node.parent == nil, do: slot, else: node.component_slot)
      }

      cells =
        if field == :cells,
          do: footprint(node.cells, anchor, orientation),
          else: transform_macros(node.macro_cells, anchor, orientation)

      {{birth, index}, metadata, cells}
    end
  end

  def macro_footprint(%{nodes: nodes}, anchor, orientation),
    do: Enum.flat_map(nodes, &transform_macros(&1.macro_cells, anchor, orientation))

  @doc "按已 8 对齐的实例锚点与 24 向朝向将局部宏格坐标列表变换为世界宏格坐标，保持声明顺序。"
  def transform_macro_coords(local_cells, anchor, orientation)
      when is_list(local_cells) and orientation in 0..23 do
    macro_anchor =
      anchor
      |> Tuple.to_list()
      |> Enum.map(&div(&1, VoxelRegion.Spatial.micro_resolution()))
      |> List.to_tuple()

    local_cells
    |> Enum.map(&{&1, 0})
    |> footprint(macro_anchor, orientation)
    |> Enum.map(&elem(&1, 0))
  end

  defp transform_macros(cells, anchor, orientation) do
    macro_anchor =
      anchor
      |> Tuple.to_list()
      |> Enum.map(&div(&1, VoxelRegion.Spatial.micro_resolution()))
      |> List.to_tuple()

    footprint(cells, macro_anchor, orientation)
  end

  def footprint(%{nodes: nodes}, anchor, orientation),
    do: Enum.flat_map(nodes, &footprint(&1.cells, anchor, orientation))

  def footprint(cells, anchor, orientation) when is_binary(cells),
    do: footprint(:erlang.binary_to_term(cells), anchor, orientation)

  def footprint(%{cells: cells}, anchor, orientation), do: footprint(cells, anchor, orientation)
  defdelegate footprint(cells, anchor, orientation), to: MmoContracts.Voxel.Refined

  def point({x, y, z}, anchor, orientation) do
    rotation(orientation)
    |> Enum.with_index()
    |> Enum.map(fn {{a, b, c}, i} -> elem(anchor, i) + a * x + b * y + c * z end)
    |> List.to_tuple()
  end

  def compose(parent, child) do
    rows =
      for {a, b, c} <- rotation(parent) do
        cols = rotation(child)

        for(
          i <- 0..2,
          do:
            a * elem(Enum.at(cols, 0), i) + b * elem(Enum.at(cols, 1), i) +
              c * elem(Enum.at(cols, 2), i)
        )
        |> List.to_tuple()
      end

    Enum.find(0..23, &(rotation(&1) == rows))
  end

  defp rotation(o), do: MmoContracts.Voxel.Refined.rotation(o)
  @doc "全局系统功能：宏格与 slot 转回 canonical 微格地址。"
  def micro_coord({x, y, z}, slot) do
    n = VoxelRegion.Spatial.micro_resolution()
    {x * n + rem(slot, n), y * n + rem(div(slot, n), n), z * n + div(slot, n * n)}
  end

  def macro_slot({x, y, z}) do
    n = VoxelRegion.Spatial.micro_resolution()
    macro = {Integer.floor_div(x, n), Integer.floor_div(y, n), Integer.floor_div(z, n)}
    slot = Integer.mod(x, n) + n * (Integer.mod(y, n) + n * Integer.mod(z, n))
    {macro, slot}
  end
end
