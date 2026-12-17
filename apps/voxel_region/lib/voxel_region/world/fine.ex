defmodule VoxelRegion.World.Fine do
  @moduledoc "独立装饰根的空间准入、整件交易与只读投影。唯一在世记录在 World.instances。"
  require Logger
  alias MmoContracts.Voxel.Fine, as: Wire
  alias VoxelRegion.{Access,Prefab,Spatial}
  alias VoxelRegion.World.{Edits,Interactions,Observation,Pages,Prefabs,Production,Tools}
  @chunk Spatial.chunk_size()*Spatial.micro_resolution()
  @region Spatial.region_size()*Spatial.micro_resolution()

  @doc "世界级互斥保障冷页和后续换泊不覆盖已确认的实例。"
  def seam(state),do: if(enabled?(state),do: {:error,:fine_unsupported},else: :ok)

  @doc "从本轮正式目录判定是否为 Fine 世界。"
  def enabled?(state),do: state.fine_source != nil

  @doc "只为归属页选取独立根，快照冻结后使用已裁剪的实例集合。"
  def ids(%{pages: pages}=state,regions) do
    keys=Enum.flat_map(regions,&Map.get(pages.home_instances,&1,MapSet.new()) |> Enum.to_list())
    candidates=Enum.into(Map.get(state,:owners_touched,MapSet.new()),MapSet.new(keys))
    for id<-candidates, %{fine: _}=row <- [state.instances[id]], Pages.instance_home(row) in regions, do: id
  end
  def ids(state,regions),do: for({id,%{fine: _}=row}<-state.instances, Pages.instance_home(row) in regions,do: id)

  @doc "查询、装页和授权的宏格集，绝不据此清除普通物质。"
  def macros(row),do: Prefabs.footprint_macros(Wire.cells(row))

  @doc "规范姿态与实际非空覆盖。"
  def footprint(fine,anchor,o) when o in 0..23 do
    cells=Wire.cells(%{fine: fine,anchor: anchor,orientation: o})
    macros=Prefabs.footprint_macros(cells)
    home=Wire.bucket(anchor,@chunk)
    cond do
      not Enum.all?([elem(Prefab.macro_slot(anchor),0)|macros],&Edits.valid_edit_coord?/1) -> {:error,:invalid_coordinate}
      not Enum.all?(cells,fn {p,_}-> Wire.bucket(p,@chunk)==home end) -> {:error,:footprint_outside_chunk}
      true -> {:ok,cells,macros}
    end
  end
  def footprint(_,_,_),do: {:error,:invalid_orientation}

  @doc "仅开放本次官方单材质叶，按精格体积结算。"
  def quantity(%{counts: counts},u) do
    [{m,n}]=Map.to_list(counts)
    if u>0 and rem(n*u,512)==0,do: {:ok,m,div(n*u,512)},else: {:error,:fine_unsupported}
  end

  @doc "正式玩家和显式作者入口共享放置准入。"
  def place(state,%{id: id,summary: %{fine: fine}},anchor,o,source) do
    row=%{definition_id: id,anchor: anchor,orientation: o,parent_id: {0,0},component_slot: 0,
      placed_by: if(source==:author,do: nil,else: source.cid),fine: fine,units_per_micro: state.material_units_per_micro}
    with true <- state.fine_source==id || {:error,:fine_unsupported},
         {:ok,cells,_}<-footprint(fine,anchor,o),
         :ok<-admit(state,[row],MapSet.new()),
         {:ok,m,q}<-quantity(fine,row.units_per_micro) do
      key={state.seq+1,0}
      next=%{state|instances: Map.put(state.instances,key,row)}
      commit(state,next,key,row,cells,source,m,-q)
    else
      {:error,_}=e->{:reply,e,state}
    end
  end

  @doc "按旧身份直接删除，日志将差集记为墓碑，存活裁剪在其后。"
  def remove(state,key,row,actor) do
    with true<-row.placed_by==actor.cid || {:error,:forbidden},
         {:ok,m,q}<-quantity(row.fine,row.units_per_micro) do
      next=%{state|instances: Map.delete(state.instances,key)}
      commit(state,next,key,row,Wire.cells(row),actor,m,q)
    else
      {:error,_}=e->{:reply,e,state}
    end
  end

  defp commit(before,next,key,row,cells,source,m,delta) do
    with {:ok,next,principal,settlement}<-settle(before,next,key,cells,source,m,delta) do
      {next,keys}=view(next,[{key,row}])
      # 已知未落盘的存储错误对外收口为 :fine_commit_failed，同时在日志保留原始底因（决策稿 §3.2）。
      case Prefabs.prefab_reply(before,next,principal,[],Map.put(settlement,:fine_keys,keys)) do
        {:reply,{:error,reason},state} when reason not in [:protected_region,:protected_region_frozen] ->
          Logger.error("fine_commit_failed instance=#{inspect(key)} reason=#{inspect(reason)}")
          {:reply,{:error,:fine_commit_failed},state}
        reply -> reply
      end
    else
      {:error,_}=e->{:reply,e,before}
    end
  end

  defp settle(_,next,_,_,:author,_,_),do: {:ok,next,:operator,%{}}
  defp settle(before,next,key,cells,actor,m,delta) do
    with true <- m in before.production_materials || {:error,:unknown_resource},
         {:ok,micro} <- visible(before,actor.eye,cells),
         true <- Production.balance_state(before,actor.cid,m).balance+delta>=0 || {:error,:insufficient_material} do
      {next,paid}=Production.settle_material(next,actor.cid,m,delta)
      target=%{micro: micro,material: m,owner: key,granularity: 1}
      kind=actor.operation_kind
      feedback=%{operation: Observation.operation(actor,actor.operation_request,kind,target),
        interaction: Interactions.capture(before,actor,kind,target,if(delta>0,do: before,else: next))}
      {:ok,next,Access.character_principal(actor),Map.merge(paid,feedback)}
    end
  end

  defp visible(state,eye,cells) do
    range=state.properties.tools[1]["range_macro"]
    n=Spatial.micro_resolution()
    candidates=for {micro,_}<-cells,
      offset=for(i<-0..2,do: (elem(micro,i)+0.5)/n-elem(eye,i)),
      d=:math.sqrt(Enum.sum(Enum.map(offset,&(&1*&1)))),d<=range,do: {d,micro,offset}
    Enum.find_value(Enum.sort(candidates),{:error,:out_of_reach},fn {d,micro,offset}->
      dir=if d==0,do: {1.0,0.0,0.0},else: List.to_tuple(Enum.map(offset,&(&1/d)))
      {blocked,_}=Tools.body_occluded?(state,eye,dir,d)
      if not blocked, do: {:ok,micro}
    end)
  end

  @doc "从本次变更推导授权写集与视图后像，普通物质与阻挡集独立。"
  def view(state,changes) do
    Enum.reduce(changes,{state,[]},fn {id,row},{s,keys}->
      s=Enum.reduce(macros(row),Pages.touch(s,id),&Pages.wrote(&2,&1))
      {s,[{0,Pages.instance_home(row)}|keys]}
    end)
  end

  @doc "先扣旧后加新。首期全世界只有一个官方定义，唯一数恒为零或一。"
  def admit(state,incoming,removed) do
    regions=Enum.uniq(Enum.map(incoming,&Pages.instance_home/1))
    existing=for id<-ids(state,regions),not MapSet.member?(removed,id),do: state.instances[id]
    rows=incoming++existing
    cond do
      not cost?(rows,@chunk,256,4096,65536) or not cost?(rows,@region,1024,32768,262144) -> {:error,:density_exceeded}
      overlap?(rows) -> {:error,:occupied}
      true -> :ok
    end
  end
  defp cost?(rows,size,count,slots,quads) do
    rows |> Enum.group_by(&Wire.bucket(&1.anchor,size)) |> Enum.all?(fn {_,rs}->
      length(rs)<=count and Enum.sum_by(rs,&length(&1.fine.representatives))<=slots and
        Enum.sum_by(rs,&elem(&1.fine.quads,0))<=quads
    end)
  end
  defp overlap?(rows) do
    points=for r<-rows,{p,_}<-Wire.cells(r),do: p
    length(points)!=MapSet.size(MapSet.new(points))
  end
end
