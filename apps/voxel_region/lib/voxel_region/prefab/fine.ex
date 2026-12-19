defmodule VoxelRegion.Prefab.Fine do
  @moduledoc "官方 1/64 m 精细叶（Decor 与 Solid）。启动时固定目录与编译结果，运行时只读取轻描述。"
  alias MmoContracts.{Voxel.Fine, VoxelMaterialCatalog}

  @decor_asset Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/fine64_decor.vxpd", __DIR__)
  @solid_asset Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/fine64_solid.vxpd", __DIR__)
  @solid_alt_asset Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/fine64_solid_alt.vxpd", __DIR__)
  @belfry_files [
    "fine64_belfry_corner_y0.vxpd",
    "fine64_belfry_corner_y1.vxpd",
    "fine64_belfry_corner_y2.vxpd",
    "fine64_belfry_arch_y2.vxpd",
    "fine64_belfry_astral_y2.vxpd",
    "fine64_belfry_corner_y3.vxpd",
    "fine64_belfry_dome_y3.vxpd",
    "fine64_belfry_spire_y3.vxpd",
    "fine64_alchemist_lectern.vxpd",
    "fine64_equatorial_sundial.vxpd",
    "fine64_griffin_pedestal.vxpd",
    "fine64_griffin_statue.vxpd"
  ]
  @belfry_assets Enum.map(@belfry_files, &Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/#{&1}", __DIR__))
  @external_resource @decor_asset
  @external_resource @solid_asset
  @external_resource @solid_alt_asset
  for path <- @belfry_assets do
    @external_resource path
  end

  @decor_id :crypto.hash(:sha256, File.read!(@decor_asset))
  @solid_id :crypto.hash(:sha256, File.read!(@solid_asset))
  @solid_alt_id :crypto.hash(:sha256, File.read!(@solid_alt_asset))
  @belfry_ids Map.new(@belfry_files, fn file ->
    path = Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/#{file}", __DIR__)
    {file, :crypto.hash(:sha256, File.read!(path))}
  end)
  @official_ids Enum.sort([@decor_id, @solid_id, @solid_alt_id | Map.values(@belfry_ids)])
  @official_set MapSet.new(@official_ids)
  @source_digest :crypto.hash(:sha256, IO.iodata_to_binary(@official_ids))

  @doc "Phase 1 兼容：官方 Decor 原文身份。"
  def id, do: @decor_id

  @doc "官方 Solid 主件原文身份。"
  def solid_id, do: @solid_id

  @doc "官方 Solid 替换件原文身份。"
  def solid_alt_id, do: @solid_alt_id

  @doc "按文件名读取官方星盘玫瑰钟亭分叶原文身份。"
  def belfry_id(file), do: Map.fetch!(@belfry_ids, file)

  @doc "本次构建冻结的全部官方 Fine 原文身份列表（有序）。"
  def ids, do: @official_ids

  @doc "本次构建冻结的官方 Fine 目录摘要（写入 page_format=6 globals）。"
  def source_digest, do: @source_digest

  @doc "判定给定定义身份是否属于本次构建冻结的官方 Fine 集合。"
  def official?(id), do: MapSet.member?(@official_set, id)

  @doc "从规范原文接纳叶。保留原字节供作者无损写回。"
  def decode(<<"VXPD",11::32-little,1::16-little,1::32-little,k,0,n::32-little,
      table::binary-size(k*2),raw::binary-size(n)>> = bytes) when k>0 do
    ids=for <<m::16-little <- table>>,do: m
    with true <- Enum.all?(ids, &VoxelMaterialCatalog.valid_id?/1),
         {:ok, {flags, volumes, reps, cost, brick_entries}} <- VoxelRegion.ProjectionNative.compile_fine(raw, ids),
         :ok <- validate_category_materials(flags, ids) do
      brick_volumes = Enum.map(brick_entries, &elem(&1, 0))
      brick_counts = Enum.map(brick_entries, fn {_tot, pairs} -> Map.new(pairs) end)

      fine = %{
        flags: flags,
        mask: :binary.copy(binary_part(raw, 8, 64)),
        representatives: reps,
        counts: Map.new(Enum.zip(ids, volumes)),
        brick_volumes: brick_volumes,
        brick_counts: brick_counts,
        quads: cost,
        rule: 1,
        dictionary: 1
      }

      {:ok, %{fine: fine, raw: bytes, cells: [], macro_cells: [], children: []}}
    else
      false -> {:error,:invalid_definition}
      error -> error
    end
  end
  def decode(_),do: {:error,:invalid_definition}

  # Phase 3 Solid 仅接纳不透明、非相变、非液体、非达温转化、非导电的批准结构材质（决策稿 §3.2）。
  defp validate_category_materials(1, _ids), do: :ok

  defp validate_category_materials(0, ids) do
    if Enum.all?(ids, fn m ->
         VoxelMaterialCatalog.blocks_movement?(m) and
           VoxelMaterialCatalog.surface_class(m) > 0 and
           not VoxelRegion.Phase.liquid?(m) and
           m not in [20, 44, 50]
       end) do
      :ok
    else
      {:error, :fine_unsupported}
    end
  end

  @doc "世界边界按已发布属性目录核查 Solid 材质白名单（拒相变、达温转化与导电材质）。"
  def validate_solid_properties(ids, %{materials: materials}) do
    if Enum.all?(ids, fn id ->
         case Map.get(materials, id) do
           nil ->
             false

           m ->
             not VoxelRegion.Phase.enabled?(m) and
               not VoxelRegion.Transform.enabled?(m) and
               Map.get(m, "electrical_conductivity", 0) == 0
         end
       end) do
      :ok
    else
      {:error, :fine_unsupported}
    end
  end

  def validate_solid_properties(_ids, _properties), do: :ok

  @doc "唯一根的微格半开盒，不将精细掩码转成普通物质槽。"
  def compile(%{fine: fine}=definition) do
    points=Fine.bricks(fine.mask)
    lo=List.to_tuple(for i<-0..2,do: Enum.min(Enum.map(points,&elem(&1,i))))
    hi=List.to_tuple(for i<-0..2,do: Enum.max(Enum.map(points,&elem(&1,i)))+1)
    summary=%{fine: fine,bounds: {lo,hi},nodes: 1,depth: 1,micro_cells: 0,macro_cells: 0,attachment_slots: 0}
    {:ok,%{definition: definition,summary: summary,child_ids: [],has_macro_cells: false,
      material_counts: %{},presentation_bindings: %{},nodes: []}}
  end

  @doc "禁止由运行时目录、未列入清单的文件或额外作者根授权 Fine。"
  def allow_roots(definitions,roots) do
    fine_ids = for({id, %{fine: _}} <- definitions, do: id)
    root_ids = MapSet.new(roots, & &1.id)
    cond do
      fine_ids == [] -> :ok
      Enum.all?(fine_ids, &(official?(&1) and MapSet.member?(root_ids, &1))) -> :ok
      true -> {:error, :fine_unsupported}
    end
  end
end
