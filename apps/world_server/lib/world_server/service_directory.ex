defmodule WorldServer.ServiceDirectory do
  @moduledoc """
  全局系统功能（Hello 69）：统一服务入口目录与双载体（物理设施 + 功能 NPC）信任边界距离校验器。

  职责（系统正交 / SSOT）：
  - 汇总指定 Scene 内所有完好的物理服务锚点（`VoxelRegion.World.service_anchor_directory/1`）
    与在线功能 NPC 载体（`SceneServer.Movement.Scene.npc_positions/1` + 服务绑定配置）；
  - 向 Gate / 客户端输出统一的 `MmoContracts.Session.ServiceEndpointEntry` 列表；
  - 为 `CharacterServer.Economy.HubPolicy`（市集/合约）与 `WorldServer.Orders`（冒险者公会委托板）
    提供唯一 proximity 裁决：只要同 Scene 内存在至少一个存活物理锚点或在线绑定 NPC 位于 `reach_m` 内即放行。
  """

  alias MmoContracts.{Services, Session}

  require Logger

  @doc "返回全部已配置的 NPC 服务绑定表。"
  @spec npc_bindings() :: [map()]
  def npc_bindings do
    Application.get_env(:world_server, :service_npc_bindings, [])
  end

  @doc "写入运行时 NPC 服务绑定表（供 WorldServer.Genesis 启动收敛调用）。"
  @spec put_npc_bindings([map()]) :: :ok
  def put_npc_bindings(bindings) when is_list(bindings) do
    Application.put_env(:world_server, :service_npc_bindings, bindings)
  end

  @doc """
  列出指定 Scene 当前所有有效服务入口（完好物理锚点 + 在线绑定 NPC），输出规范线结构体列表。

  可选项（测试与 Gate 调用共用）：
  - `:world_ref` / `:world_mod` — 查询完好物理服务锚点；
  - `:scene_ref` / `:scene_mod` — 查询在线 NPC 实时权威坐标；
  - `:physical_anchors` — 直接注入物理锚点列表（单测替身）；
  - `:npc_positions` — 直接注入在线 NPC 坐标列表（单测替身）；
  - `:npc_bindings` — 覆盖 NPC 服务绑定表。
  """
  @spec list_for_scene(pos_integer(), keyword()) :: {:ok, list()} | {:error, atom()}
  def list_for_scene(scene_id, opts \\ []) do
    with {:ok, carriers} <- carriers(scene_id, opts) do
      entries = Enum.map(carriers, &elem(&1, 0))

      if length(entries) <= Services.max_endpoints() and
           Enum.uniq_by(entries, & &1.endpoint_id) == entries do
        {:ok, Enum.sort_by(entries, & &1.endpoint_id)}
      else
        {:error, :invalid_service_directory}
      end
    end
  end

  @doc "按载体角色与目标构造稳定入口 ID，预检使用最长角色编号。"
  def npc_endpoint_id(cid, service), do: "npc:#{cid}:#{service.service_kind}:#{service.target_id}"

  @doc "仅无在线引用且无注入载体时允许离线策略。"
  def offline?(opts),
    do:
      is_nil(opts[:scene_ref]) and is_nil(opts[:world_ref]) and
        not Keyword.has_key?(opts, :physical_anchors) and
        not Keyword.has_key?(opts, :npc_positions)

  @doc "为 `CharacterServer.Economy.HubPolicy` 注入本服存活载体距离校验函数。"
  @spec proximity_opts(keyword()) :: keyword()
  def proximity_opts(opts) when is_list(opts) do
    Keyword.put_new(opts, :proximity_check_fn, fn kind, target, sid, pos ->
      check_proximity(kind, target, sid, pos, opts)
    end)
  end

  @doc "以同场景存活载体的权威位置裁决交互距离。"
  def check_proximity(kind, target, scene_id, {x, y, z}, opts \\ []) do
    with {:ok, all} <- carriers(scene_id, opts) do
      code = Services.service_kind_code(kind)

      matching =
        for {%{service_kind: ^code, target_id: ^target} = e, pos} <- all, do: {e.reach_m, pos}

      cond do
        matching == [] ->
          if offline?(opts), do: :no_carriers, else: {:error, :service_unavailable}

        Enum.any?(matching, fn {r, {a, b, c}} ->
          (a - x) ** 2 + (b - y) ** 2 + (c - z) ** 2 <= r * r
        end) ->
          :ok

        true ->
          {:error, :service_out_of_range}
      end
    end
  end

  defp carriers(scene_id, opts) do
    world = opts[:world_mod] || VoxelRegion.World
    scene = opts[:scene_mod] || SceneServer.Movement.Scene

    fetch =
      case opts[:directory_subscriber] do
        nil -> &world.service_anchor_directory/1
        pid -> &world.service_anchor_directory(&1, pid)
      end

    with {:ok, anchors} <-
           read(opts[:physical_anchors], opts[:world_ref], fetch),
         {:ok, npcs} <- read(opts[:npc_positions], opts[:scene_ref], &scene.npc_positions/1) do
      # 旧记录无场景号；不能用本次请求的场景号推断它的归属。
      ids =
        Keyword.get_lazy(opts, :scene_ids, fn ->
          routes = Application.get_env(:world_server, :movement_routes, %{})

          hubs =
            Application.get_env(:character_server, :market_hubs) ||
              Application.get_env(:world_server, :market_hubs, %{})

          Map.keys(routes) ++ Enum.map(Map.values(hubs), & &1.scene_id)
        end)

      single =
        case Enum.uniq(ids) do
          [id] -> id
          _ -> nil
        end

      physical =
        for a <- anchors, (Map.get(a, :scene_id) || single) == scene_id do
          {x, y, z} = a.core

          {entry(a, "anchor:" <> a.id, :physical_anchor, 0, x, y, z),
           Map.get_lazy(a, :core_m, fn -> micro_to_m(a.core) end)}
        end

      bindings = Keyword.get(opts, :npc_bindings, npc_bindings())

      online =
        for b <- bindings, b.scene_id == scene_id, npc <- npcs, matches_npc?(b, npc) do
          id = npc_endpoint_id(npc.entity_id, b)
          {entry(b, id, :npc_entity, npc.entity_id, 0, 0, 0), npc.position}
        end

      {:ok, physical ++ online}
    end
  end

  defp entry(s, id, kind, cid, x, y, z) do
    %Session.ServiceEndpointEntry{
      endpoint_id: id,
      carrier_kind: Services.carrier_kind_code(kind),
      service_kind: Services.service_kind_code(s.service_kind),
      target_id: s.target_id,
      label: s.label,
      reach_m: Map.get(s, :reach_m, Services.default_reach_m()) * 1.0,
      carrier_entity_id: cid,
      core_x: x,
      core_y: y,
      core_z: z
    }
  end

  defp read(rows, _, _) when is_list(rows), do: {:ok, rows}
  defp read(nil, nil, _), do: {:ok, []}

  defp read(nil, ref, fetch) do
    case fetch.(ref) do
      rows when is_list(rows) -> {:ok, rows}
      error -> unavailable(ref, error)
    end
  catch
    :exit, reason -> unavailable(ref, reason)
  end

  defp unavailable(ref, reason) do
    Logger.warning("service_read_failed ref=#{inspect(ref)} reason=#{inspect(reason)}")
    {:error, :service_unavailable}
  end

  defp matches_npc?(%{npc_cid: cid}, %{entity_id: eid}) when is_integer(cid) and cid > 0,
    do: cid == eid

  defp matches_npc?(%{npc_name: name}, %{name: npc_name})
       when is_binary(name) and byte_size(name) > 0,
       do: name == npc_name

  defp matches_npc?(_, _), do: false

  defp micro_to_m({x, y, z}), do: {(x + 0.5) / 8.0, (y + 0.5) / 8.0, (z + 0.5) / 8.0}
end
