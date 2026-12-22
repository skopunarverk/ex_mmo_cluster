defmodule VoxelRegion.World.ServiceAnchors do
  @moduledoc """
  全局系统功能（Hello 69）：物理世界服务锚点（市集行情台、商行柜台、冒险者委托公告板等）。

  复刻 `VoxelRegion.World.Beacons` 的物理载体不变量：
  - `state.service_anchors`（`id => %{id, scene_id, service_kind, target_id, label, core, reach_m}`）是物理服务锚点唯一真值，
    随日志与检查点持久化；`core` 为 canonical 微格坐标（1/8 m）；
  - **核心格存活即有效**：安装时校验 `core` 处存在实心体素（非空气）；查询目录时实时核对 `core` 仍为非空气，
    核心格被挖毁或移除即自动失效，不另存易漂移的冗余开关态；
  - 分页读取与常驻依赖共享核心闭包。未指定场景的旧记录用于单场景 World。
  """

  import VoxelRegion.World.Canonical

  alias MmoContracts.Services
  alias VoxelRegion.World.{Closure, Log, Observation}

  @micro VoxelRegion.Spatial.micro_resolution()

  @doc "一个连接一份监控。只通知重新读取，不复制物理入口真值。"
  def subscribe(state, pid) do
    if Map.has_key?(state.service_anchor_subs, pid) do
      state
    else
      ref = Process.monitor(pid)
      send(pid, {:service_anchor_source, self()})
      put_in(state.service_anchor_subs[pid], ref)
    end
  end

  @doc "仅成功提交后检查发生变化的核心格。区域后像和稀疏事务共用同一组 L0 键。"
  def notify_changes(%{service_anchor_subs: subs} = state, txn, keys, before)
      when map_size(subs) > 0 do
    if map_size(Map.get(txn, :service_anchors, %{})) > 0 or changed_core?(state, keys, before) do
      Enum.each(subs, fn {pid, _} -> send(pid, {:service_anchors_changed, self()}) end)
    end
  end

  def notify_changes(_, _, _, _), do: :ok

  defp changed_core?(_, [], _), do: false
  defp changed_core?(%{service_anchors: anchors}, _, _) when map_size(anchors) == 0, do: false

  defp changed_core?(state, keys, before) do
    changed = MapSet.new(keys)

    Enum.any?(state.service_anchors, fn {_, a} ->
      {cell, _} = VoxelRegion.Prefab.macro_slot(a.core)
      region = {0, region_of(cell)}

      MapSet.member?(changed, region) and
        (state.overlay[{0, cell}] != before.overlay[{0, cell}] or
           state.refined[cell] != before.refined[cell] or
           state.liquid_units[cell] != before.liquid_units[cell] or
           state.region_bases[region] != before.region_bases[region])
    end)
  end

  @doc "合并服务锚点增量表（值为 `nil` 表示移除该锚点）。"
  @spec merge(map(), map()) :: map()
  def merge(existing, delta) when is_map(existing) and is_map(delta) do
    Enum.reduce(delta, existing, fn
      {id, nil}, acc -> Map.delete(acc, id)
      {id, rec}, acc -> Map.put(acc, id, rec)
    end)
  end

  @doc "维护/创世入口：按 `key` 幂等安装一座物理服务锚点（核心微格须为非空气实心体素）。"
  def install(state, key, record)
      when is_binary(key) and byte_size(key) > 0 and is_map(record) do
    rkey = {0, {:service_anchor, key}}

    case Map.fetch(state.material_supplies, rkey) do
      {:ok, receipt} ->
        {:reply, {:ok, receipt}, state}

      :error ->
        with {:ok, normalized} <- normalize_record(record),
             {:ok, solid?, state} <- solid_at?(state, normalized.core) do
          if solid? do
            receipt = %{seq: state.seq + 1, anchor: normalized.id}

            next = %{
              state
              | service_anchors: Map.put(state.service_anchors, normalized.id, normalized),
                material_supplies: Map.put(state.material_supplies, rkey, receipt)
            }

            commit(
              state,
              next,
              :operator,
              %{
                service_anchors: %{normalized.id => normalized},
                material_supplies: %{rkey => receipt}
              },
              receipt
            )
          else
            {:reply, {:error, :not_a_solid_anchor}, state}
          end
        else
          {:error, reason, state} -> {:reply, {:error, reason}, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  def install(state, _key, _record), do: {:reply, {:error, :invalid_service_anchor}, state}

  @doc "列出当前世界中全部完好（核心非空气）的物理服务锚点，按 `id` 升序返回。"
  def directory(state) do
    state.service_anchors
    |> Map.values()
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.reduce_while({[], state}, fn a, {acc, s} ->
      case solid_at?(s, a.core) do
        {:ok, true, s} ->
          entry = a |> Map.put_new(:scene_id, nil) |> Map.put(:core_m, core_m(a.core))
          {:cont, {[entry | acc], s}}

        {:ok, false, s} ->
          {:cont, {acc, s}}

        {:error, reason, s} ->
          {:halt, {{:error, reason}, s}}
      end
    end)
  end

  @doc "核心格及其所属整件预制件的常驻读取闭包。"
  def residency_dependencies(state), do: Closure.needs(state, :service_anchor_directory)

  defp normalize_record(record) do
    scene_id = Map.get(record, :scene_id)
    id = Map.get(record, :id)
    target_id = Map.get(record, :target_id)
    label = Map.get(record, :label)
    core = Map.get(record, :core)
    reach_m = Map.get(record, :reach_m, Services.default_reach_m())

    with {:ok, service_kind} <- Services.parse_service_kind(Map.get(record, :service_kind)),
         true <- is_nil(scene_id) or (is_integer(scene_id) and scene_id > 0),
         true <-
           is_binary(id) and id != "" and
             Services.valid_endpoint_text?("anchor:" <> id, target_id, label),
         {cx, cy, cz} when is_integer(cx) and is_integer(cy) and is_integer(cz) <- core,
         true <- Services.valid_reach?(reach_m) do
      {:ok,
       %{
         scene_id: scene_id,
         id: id,
         service_kind: service_kind,
         target_id: target_id,
         label: label,
         core: {cx, cy, cz},
         reach_m: reach_m * 1.0
       }}
    else
      _ -> {:error, :invalid_service_anchor}
    end
  end

  defp solid_at?(state, micro) do
    with {:ok, target, state} <- fetch_target_at(micro, state) do
      {:ok, target != nil and target.material != 0, state}
    end
  end

  defp core_m({x, y, z}), do: {(x + 0.5) / @micro, (y + 0.5) / @micro, (z + 0.5) / @micro}

  defp commit(before, next, principal, fields, receipt) do
    next = %{next | seq: before.seq + 1}
    txn = Map.merge(%{seq: next.seq, entries: [], coarse: []}, fields)

    case Log.append_log(before, next, txn, principal) do
      :ok ->
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], before)
        {:reply, {:ok, receipt || next.seq}, next}

      {:error, reason} ->
        {:reply, {:error, reason}, before}
    end
  end
end
