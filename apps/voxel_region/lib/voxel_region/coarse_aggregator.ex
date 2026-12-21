defmodule VoxelRegion.CoarseAggregator do
  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：全大陆异步 `L4–L5` 粗层聚合器。

  职责与正交边界：
  - 各 `WorldShard` 同步自持 `L0..L3`，并在每笔涉及 `L3` 变化的事务后异步发布 `{:l3_dirty, shard_id, entries}`；
  - 本进程独占消费全大陆 `L3` 脏通知，复用唯一权威 `VoxelRegion.Reducer.reduce_cell/2` 异步向上规约
    `L4`（1024 m）与 `L5`（2048 m），维护派生粗层表并响应 HTTP `/game/regions` 的 `L4–L5` 载荷查询；
  - 绝不反向阻塞任何 `WorldShard` 的热路径写入。
  """

  use GenServer
  import Bitwise

  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{Reducer, Spatial}

  @region_size Spatial.region_size()

  @doc "启动异步 `L4–L5` 聚合器（可选 `:source` + `:source_opts` 复用与分片同源的基底读取）。"
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "由 `WorldShard` 异步发布一批已提交的 `L3` 变更格：`[{l3_cell, {material, skins}}]`。"
  def notify_l3(server, shard_id, l3_entries) when is_list(l3_entries) do
    if l3_entries != [] do
      GenServer.cast(server, {:l3_dirty, shard_id, l3_entries})
    end

    :ok
  end

  @doc "只读查询当前已收敛的粗层格值（`level ∈ 3..5`），供测试与诊断观测。"
  def cell(server, level, coord) when level in 3..5 do
    GenServer.call(server, {:cell, level, coord})
  end

  @doc "同步屏障：等待此前已投递的全部异步 `:l3_dirty` 消息完成规约并返回当前聚合版本号。"
  def flush(server), do: GenServer.call(server, :flush)

  @doc "按与 `VoxelRegion.World.serve/2` 一致的条目语义服务 `level ∈ 4..5` 载荷请求。"
  def serve_items(server, client_version, items) when is_list(items) do
    GenServer.call(server, {:serve_items, client_version, items}, 60_000)
  end

  @impl true
  def init(opts) do
    source = Keyword.fetch!(opts, :source)

    case source.open(opts) do
      {:ok, source_state} ->
        cv = source.content_version(source_state)

        {:ok,
         %{
           source: source,
           source_state: source_state,
           cv: cv,
           seq: 0,
           # overlay[{level, cell}] => {material, skins}，仅存 L3 镜像与派生 L4/L5。
           overlay: %{},
           decoded: %{},
           payload_cache: %{}
         }}

      {:error, reason} ->
        {:stop, {:source_open_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:l3_dirty, _shard_id, l3_entries}, state) do
    {dirty_l3, state} =
      Enum.reduce(l3_entries, {[], state}, fn {cell, value}, {acc, s} ->
        if Map.get(s.overlay, {3, cell}) == value do
          {acc, s}
        else
          {[cell | acc], put_cell(s, 3, cell, value)}
        end
      end)

    state =
      if dirty_l3 == [] do
        state
      else
        state
        |> reduce_level(dirty_l3, 4)
        |> then(fn {dirty_l4, s} ->
          if dirty_l4 == [], do: s, else: elem(reduce_level(s, dirty_l4, 5), 1)
        end)
        |> Map.update!(:seq, &(&1 + 1))
      end

    {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, {:ok, state.seq}, state}

  def handle_call({:cell, level, coord}, _from, state) do
    case read_cell(state, level, coord) do
      {:ok, value, state} -> {:reply, {:ok, value}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:serve_items, client_version, items}, _from, state) do
    {replies, state} =
      Enum.map_reduce(items, state, fn item, s ->
        serve_one(s, client_version, item)
      end)

    {:reply, {:ok, state.cv, replies}, state}
  end

  defp serve_one(state, client_version, %{level: level, region: region, have_seq: have_seq, have_hash: have_hash})
       when level in 4..5 do
    case materialize_region(state, level, region) do
      {:ok, bytes, header, state} ->
        reply =
          if client_version == state.cv and header.seq == have_seq and header.hash == have_hash do
            {:unchanged, level, region}
          else
            {:payload, level, region, bytes}
          end

        {reply, state}

      {:error, :missing, state} ->
        {{:missing, level, region}, state}
    end
  end

  defp materialize_region(state, level, region) do
    key = {level, region}

    case Map.fetch(state.payload_cache, key) do
      {:ok, {bytes, header}} ->
        {:ok, bytes, header, state}

      :error ->
        case read_base_payload(state, level, region) do
          {:ok, base, state} ->
            overrides = region_overrides(state.overlay, level, region)
            bytes = Payload.encode(base, overrides, state.seq, state.cv)

            {:ok, header} = Codec.decode_payload_header(bytes)
            state = put_in(state.payload_cache[key], {bytes, header})
            {:ok, bytes, header, state}

          {:error, reason, state} ->
            {:error, reason, state}
        end
    end
  end

  defp region_overrides(overlay, level, {rx, ry, rz}) do
    x0 = rx * @region_size - 1
    y0 = ry * @region_size - 1
    z0 = rz * @region_size - 1
    x1 = x0 + @region_size + 1
    y1 = y0 + @region_size + 1
    z1 = z0 + @region_size + 1

    for {{^level, {x, y, z}}, val} <- overlay,
        x >= x0 and x <= x1 and y >= y0 and y <= y1 and z >= z0 and z <= z1,
        into: %{} do
      {{x - x0, y - y0, z - z0}, val}
    end
  end

  defp reduce_level(state, dirty_children, level) do
    parents =
      dirty_children
      |> Enum.map(fn {x, y, z} -> {floor_div(x, 2), floor_div(y, 2), floor_div(z, 2)} end)
      |> Enum.uniq()

    Enum.reduce(parents, {[], state}, fn {px, py, pz} = parent, {changed, s} ->
      {children, s, ok?} =
        Enum.reduce_while(
          for(dz <- 0..1, dy <- 0..1, dx <- 0..1, do: {px * 2 + dx, py * 2 + dy, pz * 2 + dz}),
          {[], s, true},
          fn child, {vals, st, _} ->
            case read_cell(st, level - 1, child) do
              {:ok, val, st} -> {:cont, {[val | vals], st, true}}
              {:error, _, st} -> {:halt, {[], st, false}}
            end
          end
        )

      if ok? do
        new = Reducer.reduce_cell(Enum.reverse(children), level)

        case read_cell(s, level, parent) do
          {:ok, ^new, s} -> {changed, s}
          {:ok, _old, s} -> {[parent | changed], put_cell(s, level, parent, new)}
          {:error, _, s} -> {[parent | changed], put_cell(s, level, parent, new)}
        end
      else
        {changed, s}
      end
    end)
  end

  defp put_cell(state, level, {x, y, z} = cell, value) do
    cache =
      Enum.reduce(affected_regions(x, y, z), state.payload_cache, fn r, acc ->
        Map.delete(acc, {level, r})
      end)

    %{state | overlay: Map.put(state.overlay, {level, cell}, value), payload_cache: cache}
  end

  defp affected_regions(x, y, z) do
    for rx <- bsr(x - 1, 6)..bsr(x + 1, 6),
        ry <- bsr(y - 1, 6)..bsr(y + 1, 6),
        rz <- bsr(z - 1, 6)..bsr(z + 1, 6),
        do: {rx, ry, rz}
  end

  defp read_cell(state, level, cell) do
    case Map.fetch(state.overlay, {level, cell}) do
      {:ok, val} ->
        {:ok, val, state}

      :error ->
        region = Spatial.region_of(cell)

        case read_base_payload(state, level, region) do
          {:ok, payload, state} ->
            {rx, ry, rz} = region
            {cx, cy, cz} = cell
            lx = cx - rx * @region_size + 1
            ly = cy - ry * @region_size + 1
            lz = cz - rz * @region_size + 1
            {:ok, Payload.value(payload, {lx, ly, lz}), state}

          {:error, reason, state} ->
            {:error, reason, state}
        end
    end
  end

  defp read_base_payload(state, level, region) do
    key = {level, region}

    case Map.fetch(state.decoded, key) do
      {:ok, payload} ->
        {:ok, payload, state}

      :error ->
        _ = state.source.ensure(state.source_state, level, region)

        with {:ok, bytes, _header} <- state.source.read(state.source_state, level, region),
             {:ok, payload} <- Payload.decode(bytes) do
          {:ok, payload, put_in(state.decoded[key], payload)}
        else
          _ -> {:error, :missing, state}
        end
    end
  end

  defp floor_div(a, b), do: Integer.floor_div(a, b)
end
