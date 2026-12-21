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
