defmodule WorldServer.Sovereignty.CoreVoxels do
  @moduledoc """
  主权核心与战争总部共用的实体写入和派生坐标索引。表随各自权威进程退出而销毁，
  由冷启动扫描重建。World 直接读保护表，不同步回调正在等待 World 写入的进程。
  """
  require Logger
  alias MmoContracts.SovereigntyHub

  @doc "组合根仅接受目录内阻挡移动的实体材质。"
  def material(opts) do
    id = Keyword.get(opts, :core_material, SovereigntyHub.core_voxel_material())

    unless MmoContracts.VoxelMaterialCatalog.valid_id?(id) and
             MmoContracts.VoxelMaterialCatalog.blocks_movement?(id),
           do: raise(ArgumentError, "非法实体核心材质 #{inspect(id)}")

    id
  end

  @doc "入库前排除超出数据库整型的坐标，实际世界可写边界仍由 World 判定。"
  def validate_anchor({x, y, z})
      when x in -2_147_483_648..2_147_483_647 and
             y in -2_147_483_648..2_147_483_647 and z in -2_147_483_648..2_147_483_647,
      do: :ok

  def validate_anchor(_), do: {:error, :invalid_anchor}

  @doc "命名服务使用同名只读表；匿名实例按 PID 发布不可变表引用，回调不向 owner 发同步请求。"
  def new(name, type) do
    if is_atom(name) and not is_nil(name) do
      :ets.new(name, [:named_table, :protected, type, read_concurrency: true])
    else
      table = :ets.new(__MODULE__, [:protected, type])
      :persistent_term.put({__MODULE__, self()}, table)
      table
    end
  end

  @doc "注销匿名实例的表引用，ETS 表由 OTP 随进程回收。"
  def close(table) when is_reference(table), do: :persistent_term.erase({__MODULE__, self()})
  def close(_), do: :ok

  defp table(name) when is_atom(name), do: name

  defp table(server) do
    pid = GenServer.whereis(server)

    case Process.info(pid, :registered_name) do
      {:registered_name, []} -> :persistent_term.get({__MODULE__, pid})
      {:registered_name, name} -> name
    end
  end

  defp key(%{anchor: anchor, world_id: world}), do: {world, anchor}
  defp key(war), do: {war.war_hq_world_id, war.war_hq_anchor}

  @doc "只在已确认落体后发布身份。冷启动从持久化的落体序号恢复。"
  def sync(state, record) do
    locked = Map.has_key?(record, :anchor) and not SovereigntyHub.core_vulnerable?(record)

    if record.state in [:expired, :ended] do
      :ets.match_delete(state.core_table, {key(record), record.id, :_, :_, :_})
    else
      :ets.insert(
        state.core_table,
        {key(record), record.id, state.core_material, locked, record.placed_seq}
      )
    end
  end

  @doc "返回已生效、材料被改写的实体与护盾状态。"
  def hits(server, world, edits) do
    index = table(server)

    for {cell, material} <- edits,
        {_, id, core, locked, _} <- :ets.lookup(index, {world, cell}),
        material != core,
        do: {id, locked}
  end

  @doc "预留期间只投递坐标和序号，owner 消费时按最终生效序号裁决，绝不预发摧毁 ID。"
  def notify(server, world, edits, principal, opts) do
    index = table(server)
    seq = Keyword.fetch!(opts, :event_seq)

    for {cell, material} <- edits,
        k = {world, cell},
        :ets.member(index, {:pending, k}) or :ets.member(index, k) do
      GenServer.cast(server, {:core_change, k, material, seq, principal, opts})
    end

    :ok
  end

  @doc "排除落体前的旧事件、落体自身、同材质写入以及已回收身份。"
  def destroyed_ids(state, key, material, seq) when is_integer(seq) do
    for {_, id, core, _, placed} <- :ets.lookup(state.core_table, key),
        seq > placed and material != core,
        do: id
  end

  @doc "标准化启动配置中的世界定位结果。"
  def resolve(resolver, world) do
    case resolver.(world) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :world_not_found}
      :world_unavailable -> {:error, :world_unavailable}
      result -> result
    end
  catch
    :exit, reason -> {:error, {:world_unavailable, reason}}
  end

  @doc "预留只标识坐标；在 World 串行裁决空格与地块权限，返回精确提交序号。"
  def place(%{world_resolver: nil}, record, _actor, _store),
    do: {:ok, Map.put(record, :placed_seq, 0)}

  def place(_, _, actor, _) when not is_map_key(actor, :cid), do: {:error, :invalid_actor}

  def place(state, record, actor, store) do
    {world, anchor} = k = key(record)
    :ets.insert(state.core_table, {{:pending, k}, true})

    try do
      with {:ok, pid} <- resolve(state.world_resolver, world),
           {:ok, seq} <- VoxelRegion.World.place_core(pid, actor, anchor, state.core_material),
           {:ok, saved} <- store.bind_placement(record, seq) do
        sync(state, saved)
        {:ok, saved}
      else
        {:error, reason} -> {:error, {:voxel_anchor_failed, reason}}
      end
    catch
      :exit, reason -> {:error, {:voxel_anchor_failed, {:outcome_unknown, reason}}}
    after
      :ets.delete(state.core_table, {:pending, k})
    end
  end

  @doc "按世界批读物理锚点。未就绪实体保留原状态，确认缺失时一并返回观察序号。"
  def classify(%{world_resolver: nil}, records),
    do: %{live: records, missing: [], world_unavailable: []}

  def classify(state, records) do
    groups =
      records
      |> Enum.group_by(&elem(key(&1), 0))
      |> Enum.flat_map(fn {world, group} ->
        case resolve(state.world_resolver, world) do
          {:ok, server} ->
            group
            |> Enum.chunk_every(64)
            |> Enum.flat_map(&check_batch(server, &1, state.core_material))

          {:error, reason} ->
            unavailable(group, reason)
        end
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.merge(%{live: [], missing: [], world_unavailable: []}, groups)
  end

  defp check_batch(server, group, material) do
    cells = Enum.map(group, &elem(key(&1), 1))

    case VoxelRegion.World.material_snapshot(server, [], cells) do
      %{seq: seq, probe_occupancy: rows} ->
        Enum.zip_with(group, rows, fn record, row ->
          if row.material == material, do: {:live, record}, else: {:missing, {record, seq}}
        end)

      {:error, reason} ->
        unavailable(group, reason)
    end
  catch
    :exit, reason -> unavailable(group, reason)
  end

  defp unavailable([first | _] = group, reason) do
    Logger.warning(
      "core_reconcile_unavailable world_id=#{elem(key(first), 0)} count=#{length(group)} reason=#{inspect(reason)}"
    )

    Enum.map(group, &{:world_unavailable, &1})
  end
end
