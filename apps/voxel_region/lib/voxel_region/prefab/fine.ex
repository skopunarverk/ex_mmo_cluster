defmodule VoxelRegion.Prefab.Fine do
  @moduledoc "官方独立装饰叶。启动时固定目录与编译结果，运行时只读取轻描述。"
  alias MmoContracts.{Voxel.Fine, VoxelMaterialCatalog}

  @asset Path.expand("../../../../../deploy/gameplay/qinglan/prefabs/fine64_decor.vxpd", __DIR__)
  @external_resource @asset
  @official :crypto.hash(:sha256,File.read!(@asset))

  @doc "本次构建绑定的官方原文身份。"
  def id, do: @official

  @doc "从规范原文接纳叶。保留原字节供作者无损写回。"
  def decode(<<"VXPD",10::32-little,1::16-little,1::32-little,k,0,n::32-little,
      table::binary-size(k*2),raw::binary-size(n)>> = bytes) when k>0 do
    ids=for <<m::16-little <- table>>,do: m
    with true <- Enum.all?(ids,&VoxelMaterialCatalog.valid_id?/1),
         {:ok,{volumes,reps,cost}} <- VoxelRegion.ProjectionNative.compile_fine(raw,ids) do
      fine=%{mask: :binary.copy(binary_part(raw,8,64)),representatives: reps,
        counts: Map.new(Enum.zip(ids,volumes)),quads: cost,rule: 1,dictionary: 1}
      {:ok,%{fine: fine,raw: bytes,cells: [],macro_cells: [],children: []}}
    else
      false -> {:error,:invalid_definition}
      error -> error
    end
  end
  def decode(_),do: {:error,:invalid_definition}

  @doc "唯一根的微格半开盒，不将装饰掩码转成实际物质。"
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
    case for({id,%{fine: _}} <- definitions,do: id) do
      [] -> :ok
      [@official] -> if Enum.any?(roots,&(&1.id==@official)),do: :ok,else: {:error,:fine_unsupported}
      _ -> {:error,:fine_unsupported}
    end
  end
end
