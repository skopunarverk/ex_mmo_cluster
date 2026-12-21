defmodule VoxelRegion.ShardRouter do
  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：HTTP `/game/regions` 多 `WorldShard` 透明路由器。

  职责与不变量：
  - 接收与 `VoxelRegion.World.serve/2` 完全一致的二进制请求与应答线格式（零 HTTP 协议破坏）；
  - 将单次混批请求中的每条 `{level, region}` 按空间归属路由：
    - `level ∈ 0..3` → 对应 `ShardBounds.owns_level_region?/3` 命中的 `WorldShard`；
    - `level ∈ 4..5` → 独立异步 `VoxelRegion.CoarseAggregator`（未配置时回落首个分片）；
  - 对涉及的多个后端并发拉取，按原请求下标 `0..n-1` 精确拼接回同一二进制回复。
  """

  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.{CoarseAggregator, ShardBounds, World}

  @type shard_entry :: %{bounds: ShardBounds.t(), server: GenServer.server()}
  @type routes :: %{
          required(:shards) => [shard_entry()],
          optional(:coarse) => GenServer.server() | nil
        }

  @doc "读取当前节点配置的多 `WorldShard` 路由表（未启用分片时返回 `nil`）。"
  @spec configured() :: routes() | nil
  def configured do
    case Application.get_env(:voxel_region, :shard_router) do
      %{shards: [_ | _]} = routes -> routes
      _ -> nil
    end
  end

  @doc "返回主世界全部 `WorldShard` 引用；若给定 `server` 不在路由表内（如独立浮空岛世界），原样返回 `[server]`。"
  @spec all_shard_servers(GenServer.server()) :: [GenServer.server()]
  def all_shard_servers(default_server) do
    case configured() do
      %{shards: shards} ->
        if member_server?(default_server, shards) do
          Enum.map(shards, & &1.server)
        else
          [default_server]
        end

      nil ->
        [default_server]
    end
  end

  @doc "按 L0 region 坐标解析所属 `WorldShard` 引用；仅当 `default_server` 属于当前分片路由表时生效。"
  @spec server_for_l0_region({integer(), integer(), integer()}, GenServer.server()) ::
          GenServer.server()
  def server_for_l0_region(region, default_server) do
    case configured() do
      %{shards: shards} ->
        if member_server?(default_server, shards) do
          case Enum.find(shards, &ShardBounds.owns_l0_region?(&1.bounds, region)) do
            %{server: server} -> server
            nil -> default_server
          end
        else
          default_server
        end

      nil ->
        default_server
    end
  end

  @doc "返回与给定宏格三维包围盒 `{{x0, y0, z0}, {x1, y1, z1}}`（半开区间）相交的全部主世界分片引用。"
  @spec servers_overlapping_box(
          {{integer(), integer(), integer()}, {integer(), integer(), integer()}},
          GenServer.server()
        ) :: [GenServer.server()]
  def servers_overlapping_box({{x0, _y0, z0}, {x1, _y1, z1}}, default_server) do
    case configured() do
      %{shards: shards} ->
        if member_server?(default_server, shards) do
          rx0 = Integer.floor_div(x0, 64)
          rx1 = Integer.floor_div(max(x1 - 1, x0), 64)
          rz0 = Integer.floor_div(z0, 64)
          rz1 = Integer.floor_div(max(z1 - 1, z0), 64)

          matched =
            for %{bounds: b, server: srv} <- shards,
                axis_overlaps?(rx0, rx1, b.rx_min, b.rx_max) and
                  axis_overlaps?(rz0, rz1, b.rz_min, b.rz_max),
                do: srv

          if matched == [], do: [default_server], else: matched
        else
          [default_server]
        end

      nil ->
        [default_server]
    end
  end

  defp axis_overlaps?(_lo, _hi, :neg_inf, :pos_inf), do: true
  defp axis_overlaps?(_lo, hi, min_b, :pos_inf), do: hi >= min_b
  defp axis_overlaps?(lo, _hi, :neg_inf, max_b), do: lo < max_b
  defp axis_overlaps?(lo, hi, min_b, max_b), do: hi >= min_b and lo < max_b

  defp member_server?(server, shards) do
    target_pid = resolve_server_pid(server)

    Enum.any?(shards, fn %{server: s} ->
      s == server or (target_pid != nil and resolve_server_pid(s) == target_pid)
    end)
  end

  defp resolve_server_pid(pid) when is_pid(pid), do: pid
  defp resolve_server_pid(name) when is_atom(name), do: Process.whereis(name)

  defp resolve_server_pid({name, remote}) when is_atom(name) and is_atom(remote) do
    if remote == node() do
      Process.whereis(name)
    else
      try do
        :erpc.call(remote, Process, :whereis, [name], 5_000)
      catch
        _, _ -> nil
      end
    end
  end

  defp resolve_server_pid(_), do: nil

  @doc "按路由表将单次二进制批量区域请求并发分流至各 `WorldShard` 与 `CoarseAggregator`，拼回同一线格式回复。"
  @spec serve(routes(), binary()) :: {:ok, iodata()} | {:error, term()}
  def serve(%{shards: shards} = routes, request) when is_list(shards) and is_binary(request) do
    case Codec.decode_request(request) do
      {:ok, client_version, items} ->
        if items == [] do
          with [%{server: first} | _] <- shards do
            {:ok, Codec.encode_reply(World.content_version(first), [])}
          else
            _ -> {:error, :no_shards_configured}
          end
        else
          grouped =
            items
            |> Enum.with_index()
            |> Enum.group_by(fn {item, _idx} -> route_target(routes, item) end)

          if Map.has_key?(grouped, :unroutable) do
            {:error, :unroutable_region}
          else
            dispatch_groups(grouped, client_version, length(items))
          end
        end

      error ->
        error
    end
  end

  defp route_target(%{shards: shards, coarse: coarse}, %{level: level}) when level in 4..5 do
    if coarse != nil do
      {:coarse, coarse}
    else
      case shards do
        [%{server: first} | _] -> {:shard, first}
        _ -> :unroutable
      end
    end
  end

  defp route_target(%{shards: shards}, %{level: level, region: region}) when level in 0..3 do
    case Enum.find(shards, &ShardBounds.owns_level_region?(&1.bounds, level, region)) do
      %{server: server} -> {:shard, server}
      nil -> :unroutable
    end
  end

  defp route_target(_routes, _item), do: :unroutable

  defp dispatch_groups(grouped, client_version, total_count) do
    results =
      grouped
      |> Task.async_stream(
        fn {target, indexed_items} ->
          sub_items = Enum.map(indexed_items, &elem(&1, 0))
          indices = Enum.map(indexed_items, &elem(&1, 1))

          case fetch_target(target, client_version, sub_items) do
            {:ok, cv, replies} -> {:ok, cv, Enum.zip(indices, replies)}
            {:error, _} = err -> err
          end
        end,
        ordered: false,
        timeout: 60_000
      )
      |> Enum.reduce_while({:ok, nil, %{}}, fn
        {:ok, {:ok, cv, pairs}}, {:ok, acc_cv, acc_map} ->
          merged = Enum.reduce(pairs, acc_map, fn {idx, r}, m -> Map.put(m, idx, r) end)
          {:cont, {:ok, acc_cv || cv, merged}}

        {:ok, {:error, _} = err}, _ ->
          {:halt, err}

        {:exit, reason}, _ ->
          {:halt, {:error, {:shard_router_exit, reason}}}
      end)

    case results do
      {:ok, cv, reply_map} ->
        ordered = for idx <- 0..(total_count - 1), do: Map.fetch!(reply_map, idx)
        {:ok, Codec.encode_reply(cv, ordered)}

      {:error, _} = err ->
        err
    end
  end

  defp fetch_target({:coarse, agg}, client_version, sub_items) do
    CoarseAggregator.serve_items(agg, client_version, sub_items)
  end

  defp fetch_target({:shard, server}, client_version, sub_items) do
    sub_req = IO.iodata_to_binary(Codec.encode_request(client_version, sub_items))

    with {:ok, iodata} <- World.serve(server, sub_req),
         {:ok, cv, replies} <- Codec.decode_reply(IO.iodata_to_binary(iodata)) do
      {:ok, cv, replies}
    end
  end
end
