defmodule MmoContracts.Voxel.Fine do
  @moduledoc "VXRE/14 的独立装饰根。线表只携带可交互的最低展示摘要，不携带结算来源。"
  alias MmoContracts.Voxel.Refined

  @doc "掩码依次对应 X 最快的局部微格，低位在先。"
  def bricks(<<bits::little-512>>) do
    for {bit, i} <- Enum.with_index(Integer.digits(bits, 2) |> Enum.reverse()), bit == 1,
        do: {rem(i, 8), rem(div(i, 8), 8), div(i, 64)}
  end

  @doc "按规范旋转计算实际微格与代表材质。"
  def cells(%{anchor: a, orientation: o, fine: f}) do
    Refined.footprint(Enum.zip(bricks(f.mask), f.representatives), a, o)
  end

  @doc "完整三轴的微格分桶，负坐标向下取整。"
  def bucket({x,y,z}, s), do: {Integer.floor_div(x,s),Integer.floor_div(y,s),Integer.floor_div(z,s)}

  @doc "类别标志：0=Solid，1=Decor（缺省兼容 Phase 1 测试按 Decor）。"
  def flags(%{fine: fine}), do: Map.get(fine, :flags, 1)
  def flags(fine) when is_map(fine), do: Map.get(fine, :flags, 1)

  @doc "是否为 Solid 阻挡精细件。"
  def solid?(item), do: flags(item) == 0

  @doc "编码有序摘要与实例，Fine 不占用旧 Refined 行。"
  def encode(rows) do
    defs = rows |> Map.values() |> Enum.uniq_by(& &1.definition_id) |> Enum.sort_by(& &1.definition_id)
    indices = Map.new(Enum.with_index(defs),fn {r,i} -> {r.definition_id,i} end)
    [<<1,length(defs)::16-little>>,
     for r <- defs do
       [<<r.definition_id::binary-size(32),flags(r),r.fine.mask::binary-size(64)>>,
        for(m <- r.fine.representatives,do: <<m::16-little>>)]
     end,
     <<map_size(rows)::16-little>>,
     for {{b,i}, r} <- Enum.sort(rows) do
       {x,y,z}=r.anchor
       <<b::64-little,i::32-little,Map.fetch!(indices,r.definition_id)::16-little,
         x::signed-little-64,y::signed-little-64,z::signed-little-64,r.orientation>>
     end]
  end

  @doc "在边界一次核对计数、顺序、定义与旧身份冲突。"
  def decode(<<1,d::16-little,rest::binary>>,base) when d in 1..256 do
    definitions(rest,d,nil,[],base)
  end
  def decode(_, _),do: :error

  defp definitions(<<i::16-little,rows::binary>>,0,_,defs,base)
    when i in 1..1024 and byte_size(rows)==i*39 do
    table=List.to_tuple(Enum.reverse(defs))
    instances(rows,table,base,{0,0},MapSet.new(),%{})
  end
  defp definitions(<<id::binary-size(32),f,mask::binary-size(64),tail::binary>>,n,prev,defs,base)
       when n>0 and f in 0..1 and (is_nil(prev) or id>prev) do
    count=length(bricks(mask))
    with true <- count>0,
         <<raw::binary-size(^count*2),rest::binary>> <- tail,
         mats=for(<<m::16-little <- raw>>,do: m),
         true <- Enum.all?(mats, fn m ->
           m > 0 and MmoContracts.VoxelMaterialCatalog.valid_id?(m) and
             (f == 1 or MmoContracts.VoxelMaterialCatalog.blocks_movement?(m))
         end) do
      definitions(rest,n-1,id,[{id,%{flags: f, mask: mask, representatives: mats}}|defs],base)
    else
      _ -> :error
    end
  end
  defp definitions(_,_,_,_,_),do: :error

  defp instances(<<>>,defs,_,_,used,acc) do
    if MapSet.size(used)==tuple_size(defs),do: {:ok,acc},else: :error
  end
  defp instances(<<b::64-little,i::32-little,index::16-little,x::signed-little-64,
          y::signed-little-64,z::signed-little-64,o,rest::binary>>,defs,base,prev,used,acc)
      when b>0 and {b,i}>prev and index<tuple_size(defs) and o<24 and not is_map_key(base,{b,i}) do
    {id,fine}=elem(defs,index)
    row=%{definition_id: id, anchor: {x,y,z},orientation: o,parent_id: {0,0},component_slot: 0,fine: fine}
    instances(rest,defs,base,{b,i},MapSet.put(used,index),Map.put(acc,{b,i},row))
  end
  defp instances(_,_,_,_,_,_),do: :error

  @doc "核对 L0 区域内 Fine 实例：每件须与本区 core 相交、累计覆盖不超区域预算、同类不冲突。"
  def valid?(instances, %{level: 0,region: region,seq: seq}) do
    Enum.reduce_while(instances, {0, MapSet.new(), MapSet.new()}, fn
      {{birth,_},%{fine: _}=r}, {total, decor_seen, solid_macros} ->
        points = Enum.map(cells(r), &elem(&1, 0))
        in_region = Enum.filter(points, &(bucket(&1, 512) == region))
        next_total = total + length(in_region)
        cond do
          birth > seq or in_region == [] or next_total > 32_768 ->
            {:halt, false}

          solid?(r) ->
            macros = in_region |> Enum.map(&bucket(&1, 8)) |> Enum.uniq()
            if Enum.any?(macros, &MapSet.member?(solid_macros, &1)),
              do: {:halt, false},
              else: {:cont, {next_total, decor_seen, Enum.into(macros, solid_macros)}}

          true ->
            if Enum.any?(in_region, &MapSet.member?(decor_seen, &1)),
              do: {:halt, false},
              else: {:cont, {next_total, Enum.into(in_region, decor_seen), solid_macros}}
        end
      _, acc -> {:cont, acc}
    end) != false
  end
  def valid?(_,_),do: false
end
