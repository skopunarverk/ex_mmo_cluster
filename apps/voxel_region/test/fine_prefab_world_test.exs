defmodule VoxelRegion.FinePrefabWorldTest do
  @moduledoc "受控地形、角色与实际青岚目录，经 World 公共入口提交、复订和恢复。"
  use ExUnit.Case, async: false
  alias VoxelRegion.{Prefab,World}
  alias VoxelRegion.TestSupport.{Actor,Source}
  @path Path.expand("../../../deploy/gameplay/qinglan",__DIR__)
  @id Base.decode16!("55cdd98aaeb431e64871e4fc3bffba1556f0dd427d68fe290552da809d41c5e0",case: :lower)
  @a {14,8,16}

  setup do
    root=Path.join(System.tmp_dir!(),"fine64-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    opts=[source: Source,log: VoxelRegion.TestSupport.Log,root: root,name: nil,observer: self(),property_catalog_path: Path.join(@path,"properties.json"),
      prefab_catalog_path: Path.join(@path,"prefabs"),gm_tools: true,production_materials: [11,19,21]]
    actor=%{cid: 1001,gate: self(),identity: :fine,eye: {2.0625,1.0625,0.0625},tick_us: 16667,refresh: &Actor.tool_context/2}
    %{w: start_supervised!({World,opts}),opts: opts,actor: Map.put(actor,:player,start_supervised!({Actor,actor}))}
  end

  defp intent(c,n,anchor \\ @a),do: World.prefab_intent(c.w,c.actor,:voxel_prefab_place_v1,%{definition_id: @id,orientation: 0,anchor: anchor,client_intent_seq: n})
  defp remove(c,n,id),do: World.prefab_intent(c.w,c.actor,:voxel_prefab_remove_v1,%{instance_id: id,client_intent_seq: n})
  defp balance(w),do: Enum.find(World.material_balances(w,1001),&(&1.material==11)).balance
  defp restart(c) do
    stop_supervised!(World)
    %{c|w: start_supervised!({World,c.opts})}
  end
  defp subscribe(w) do
    :ok=World.canonical_snapshot_and_subscribe(w,{{0,0,0},{1,1,1}},self(),:fine,false)
    assert_receive {:canonical_snapshot,:fine,snap},5000
    snap
  end

  test "规范青岚单叶与 24 向实际覆盖", c do
    bytes=File.read!(Path.join(@path,"prefabs/fine64_decor.vxpd"))
    assert :crypto.hash(:sha256,bytes)==@id
    assert {:ok,leaf}=Prefab.decode(bytes)
    assert Prefab.encode(leaf)==bytes
    assert {:error,:fine_unsupported}=World.publish_prefab(c.w,c.actor,bytes,"fine")
    assert length(World.published_prefabs(c.w))==2
    for o <- 0..23 do
      assert {:ok,cells}=World.prefab_cells(c.w,@id,{-16,16,-16},o)
      assert length(cells)==14
      assert Enum.all?(cells,fn {{x,y,z},11}-> x in -20..-13 and y in 12..19 and z in -20..-13 end)
    end
  end

  test "保护、无视线和非本人拆除拒绝，作者件没有提款资格",c do
    assert {:ok,n}=World.place_prefab(c.w,@id,@a,0)
    assert {:error,:forbidden}=remove(c,1,{n,0})
    assert balance(c.w)==0
    assert {:ok,_}=World.material_supply(c.w,1001,"protected",%{11=>20000})
    assert {:ok,_}=World.author_regions(c.w,[%{holder: :reserved,min: {3,2},max: {4,2}}])
    assert {:error,:protected_region}=intent(c,2,{24,8,16})
    assert {:ok,_}=World.apply_edits(c.w,for(x<-0..3,y<-0..2,do: {{x,y,1},11}))
    assert {:error,:out_of_reach}=intent(c,3,{8,8,16})
    assert balance(c.w)==20000
  end

  test "追加明确失败时没有余额、后像或在世副作用", c do
    assert {:ok,n}=World.material_supply(c.w,1001,"disk",%{11=>20000})
    subscribe(c.w)
    File.write!(Path.join(c.opts[:root],"overlay.log.reject"),"")
    assert {:error,:fine_commit_failed}=intent(c,1)
    assert World.seq(c.w)==n
    assert balance(c.w)==20000
    assert {:error,:instance_not_found}=World.instance_cells(c.w,{n+1,0})
    refute_received {:canonical_delta,_}
  end

  test "官方单件同一三维块最多 256 份，竖直相邻块单独计量", c do
    for x<-0..15,y<-0..15 do
      assert {:ok,_}=World.place_prefab(c.w,@id,{4*x,4*y,0},0)
    end
    assert {:error,:density_exceeded}=World.place_prefab(c.w,@id,{0,0,2},0)
    assert {:ok,_}=World.place_prefab(c.w,@id,{0,128,2},0)
  end

  test "只读 Replica 安装后像，末件墓碑清空", c do
    box={{0,0,0},{1,1,1}}
    replica=start_supervised!({VoxelRegion.Replica,[name: nil,authority_ref: c.w,l0_box: box]})
    assert {:ok,_}=World.material_supply(c.w,1001,"replica",%{11=>20000})
    assert {:ok,n}=intent(c,1)
    assert :ok=VoxelRegion.Replica.canonical_snapshot_and_subscribe(replica,box,self(),:rep,false)
    assert_receive {:canonical_snapshot,:rep,%{transaction_seq: ^n,regions: [{{0,0,0},<<"VXRE",_::binary>>}]}},5000
    assert {:ok,m}=remove(c,2,{n,0})
    assert_receive {:canonical_delta,%{transaction_seq: ^m,chunks: []}},5000
    assert :ok=VoxelRegion.Replica.canonical_snapshot_and_subscribe(replica,box,self(),:clear,false)
    assert_receive {:canonical_snapshot,:clear,%{regions: [{{0,0,0},<<"VXR4",_::binary>>}]}},5000
  end

  test "零槽事务只结算一次，静止订阅收到完整后像与末件清空", c do
    assert {:error,:insufficient_material}=intent(c,1)
    assert {:error,:footprint_outside_chunk}=intent(c,2,{126,8,16})
    assert {:ok,_}=World.material_supply(c.w,1001,"fine",%{11=>20000})
    start=balance(c.w)
    subscribe(c.w)
    assert {:ok,n}=intent(c,3)
    assert_receive {:canonical_delta,%{transaction_seq: ^n,chunks: [],solid_ops: [],transaction: tx}},5000
    assert Enum.any?(tx.entries,&match?(%{payload: <<"VXRE",_::binary>>},&1))
    assert {:ok,^n}=intent(c,3)
    id={n,0}
    assert {:ok,cells}=World.instance_cells(c.w,id)
    assert Enum.sort(cells)==[{1,1,2},{2,1,2}]
    assert balance(c.w)==start-16992
    assert {:error,:occupied}=intent(c,4)
    assert {:error,:fine_unsupported}=World.remove_prefab(c.w,id)
    assert {:error,:fine_unsupported}=World.replace_prefab(c.w,id,@id)
    assert {:error,:fine_unsupported}=World.gm(c.w,"move",:move_instance,%{instance: id,anchor: @a,orientation: 0})
    assert {:error,:fine_unsupported}=World.city_unit_intent(c.w,c.actor,{"p",1,"u"},%{kind: :prefab,definition_id: @id,anchor_micro: @a,orientation: 0})
    assert {:error,:fine_unsupported}=World.prefab_intent(c.w,c.actor,:voxel_prefab_replace_v1,%{definition_id: @id,instance_id: id,client_intent_seq: 5})
    assert World.seq(c.w)==n
    c=restart(c)
    assert {:ok,_}=World.instance_cells(c.w,id)
    assert [{{0,0,0},<<"VXRE",_::binary>>}]=subscribe(c.w).regions
    assert {:ok,m}=remove(c,6,id)
    assert_receive {:canonical_delta,%{transaction_seq: ^m,chunks: [],solid_ops: [],transaction: tx}},5000
    assert Enum.any?(tx.entries,&match?(%{payload: <<"VXR4",_::binary>>},&1))
    assert {:ok,^m}=remove(c,6,id)
    assert {:error,:instance_not_found}=remove(c,7,id)
    c=restart(c)
    assert {:error,:instance_not_found}=World.instance_cells(c.w,id)
    assert balance(c.w)==start
  end
end
