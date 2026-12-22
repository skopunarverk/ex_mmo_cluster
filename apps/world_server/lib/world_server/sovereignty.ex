defmodule WorldServer.Sovereignty do
  @moduledoc """
  全局系统功能（Sov-3）：宏观国家主权 32 m 行政分区编排与 O(1) 内存只读索引服务。

  职责与边界：
  - 启动时按配置的 `worlds` 列表从 `DataService.Sovereignty` 全量加载分区与网格快照到 ETS（`read_concurrency: true`），
    支持按 `world_id` 完全隔离多体素域（主世界 `"qinglan"` 与浮空岛 `"galaxia"` 同 XZ 坐标零冲突）；
  - 写操作（`define_zone/2`、`seed_zone/2`、`seed_zone_with_cells/3`、`assign_zone_rect/4`、`assign_zone_cells/4`、
    `replace_zone_cells/4`、`transfer_zone/5`）先落 PostgreSQL 再同步更新内存 ETS，
    冷重启后 100% 从 PG 无损恢复；
  - 对 `VoxelRegion.World.Claims` 暴露纯回调口径 `authorize_claim/5`，不让 `VoxelRegion` 反向依赖 `WorldServer`。
  """
  use GenServer

  alias DataService.Sovereignty, as: Store
  alias MmoContracts.Sovereignty, as: Contract

  defstruct zones_table: nil, cells_table: nil, counts_table: nil, loaded_worlds: MapSet.new()

  @doc "启动主权分区服务；测试可传 `name: nil` 隔离实例，`worlds: [\"qinglan\", ...]` 指定启动即加载的世界列表。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name_opt =
      if Keyword.has_key?(opts, :name) do
        case Keyword.get(opts, :name) do
          nil -> []
          name -> [name: name]
        end
      else
        [name: __MODULE__]
      end

    GenServer.start_link(__MODULE__, opts, name_opt)
  end

  @doc "创建或更新指定世界的行政分区属性并同步刷新内存索引。"
  @spec define_zone(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def define_zone(server \\ __MODULE__, attrs) when is_map(attrs),
    do: GenServer.call(server, {:define_zone, attrs})

  @doc "首次种入创世归属，重放保留运行期主权并同步数据库实际行。"
  @spec seed_zone(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def seed_zone(server \\ __MODULE__, attrs) when is_map(attrs),
    do: GenServer.call(server, {:seed_zone, attrs})

  @doc "原子种入单区属性和完整几何，提交后同步两个索引并返回目标格数。"
  @spec seed_zone_with_cells(GenServer.server(), map(), [{integer(), integer()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def seed_zone_with_cells(server \\ __MODULE__, attrs, cells)
      when is_map(attrs) and is_list(cells),
      do: GenServer.call(server, {:seed_zone_with_cells, attrs, cells})

  @doc "将闭区间宏格矩形 `{min_xz, max_xz}` 覆盖的全部 32 m 行政格划归指定分区。"
  @spec assign_zone_rect(
          GenServer.server(),
          String.t(),
          pos_integer(),
          {{integer(), integer()}, {integer(), integer()}}
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def assign_zone_rect(server \\ __MODULE__, world_id, zone_id, {min_xz, max_xz}),
    do: assign_zone_cells(server, world_id, zone_id, Contract.cells_in_rect(min_xz, max_xz))

  @doc "按 32 m 单元索引批量划区，持久化成功后同步刷新 ETS，返回去重格数。"
  @spec assign_zone_cells(GenServer.server(), String.t(), pos_integer(), [{integer(), integer()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def assign_zone_cells(server \\ __MODULE__, world_id, zone_id, cells) when is_list(cells),
    do: GenServer.call(server, {:assign_zone_cells, world_id, zone_id, cells})

  @doc "将分区收敛到完整目标单元集，提交后同步清除旧格，空集合表示清空。"
  @spec replace_zone_cells(GenServer.server(), String.t(), pos_integer(), [{integer(), integer()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def replace_zone_cells(server \\ __MODULE__, world_id, zone_id, cells) when is_list(cells),
    do: GenServer.call(server, {:replace_zone_cells, world_id, zone_id, cells})

  @doc "原子切换指定分区的主权政体并刷新内存索引。"
  @spec transfer_zone(
          GenServer.server(),
          String.t(),
          pos_integer(),
          pos_integer() | nil,
          String.t()
        ) :: {:ok, map()} | {:error, term()}
  def transfer_zone(
        server \\ __MODULE__,
        world_id,
        zone_id,
        new_sovereign_id,
        reason \\ "transfer"
      ),
      do: GenServer.call(server, {:transfer_zone, world_id, zone_id, new_sovereign_id, reason})

  @doc "CLI / 运行时 O(1) 查询指定世界宏格 `{x, z}` 所在行政分区；未划区返回无主默认 `:null_sec`。"
  @spec inspect_zone(GenServer.server(), String.t(), {integer(), integer()}) :: map()
  def inspect_zone(server \\ __MODULE__, world_id, {x, z})
      when is_binary(world_id) and is_integer(x) and is_integer(z) do
    GenServer.call(server, {:inspect_zone, world_id, {x, z}})
  end

  @doc "按受击者行政区、双方飞地位置、执法案件、罪犯标记与交战记录构造 Factions §5.4 完整战斗上下文。"
  def combat_context(server, world, world_id, actor, target) do
    source = cell(actor.position)
    {tx, _, tz} = dest = cell(target.position)

    attacker_kind =
      if actor[:cid] == 0,
        do: :world,
        else: Map.get(actor, :controller, Map.get(actor, :kind, :player))

    attacker_cid = Map.get(actor, :cid)
    victim_id = Map.get(target, :id)

    enforced_flags =
      if is_integer(victim_id),
        do: WorldServer.Enforcement.criminal_flags(WorldServer.Enforcement, victim_id),
        else: []

    victim_flags = Enum.uniq(Map.get(target, :flags, []) ++ enforced_flags)

    guard_enforcing? =
      attacker_kind == :npc and
        (Map.get(actor, :enforcing_target_id) == victim_id or
           (is_integer(attacker_cid) and is_integer(victim_id) and
              WorldServer.Enforcement.enforcing?(WorldServer.Enforcement, attacker_cid, victim_id)))

    nations_at_war? = Map.get(actor, :nations_at_war?, false)

    both_warring_militia? =
      nations_at_war? and Map.get(actor, :militia?, false) and Map.get(target, :militia?, false)

    %{
      zone: inspect_zone(server, world_id, {tx, tz}),
      attacker: %{
        kind: attacker_kind,
        cid: attacker_cid,
        nation_id: actor[:nation_id],
        guild_id: actor[:guild_id]
      },
      victim: %{
        kind: Map.get(target, :kind, :player),
        id: victim_id,
        nation_id: target[:nation_id],
        guild_id: target[:guild_id],
        flags: victim_flags,
        zone_reputation: Map.get(target, :zone_reputation, 0)
      },
      in_order_enclave?: VoxelRegion.World.enclave_truce?(world, source, dest),
      active_guild_war?: WorldServer.GuildWars.active_war?(actor[:guild_id], target[:guild_id]),
      guard_enforcing?: guard_enforcing?,
      nations_at_war?: nations_at_war?,
      both_warring_militia?: both_warring_militia?
    }
  end

  defp cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc "查询指定世界宏格矩形 `{min_xz, max_xz}` 覆盖的去重行政分区列表。"
  @spec zones_for_rect(
          GenServer.server(),
          String.t(),
          {{integer(), integer()}, {integer(), integer()}}
        ) :: [map()]
  def zones_for_rect(server \\ __MODULE__, world_id, {min_xz, max_xz}) when is_binary(world_id) do
    GenServer.call(server, {:zones_for_rect, world_id, min_xz, max_xz})
  end

  @doc "按主权建地政策裁决一次圈地意图（个人 `:character` 或公会 `:guild`）。"
  @spec authorize_claim(
          GenServer.server(),
          String.t(),
          map(),
          {{integer(), integer()}, {integer(), integer()}},
          Contract.holder_kind()
        ) :: :ok | {:error, atom()}
  def authorize_claim(
        server \\ __MODULE__,
        world_id,
        actor,
        {min_xz, max_xz},
        holder_kind \\ :character
      ) do
    zones = zones_for_rect(server, world_id, {min_xz, max_xz})
    Contract.evaluate_claim(zones, actor, {min_xz, max_xz}, holder_kind)
  end

  @doc "查询指定分区占用的全部 32 m 行政格宏格矩形列表（供 Sov-5 主权失效冻结区内保护地块）。"
  @spec zone_boxes(GenServer.server(), String.t(), pos_integer()) :: [
          {{integer(), integer()}, {integer(), integer()}}
        ]
  def zone_boxes(_server \\ __MODULE__, world_id, zone_id) do
    Store.zone_boxes(world_id, zone_id)
  end

  @doc "串行提交核心失效与撤权，提交成功后同步本进程的行政区投影。"
  def revoke_destroyed_hub(server, hub), do: GenServer.call(server, {:revoke_destroyed_hub, hub})

  @doc "按世界和分区读取当前已分配的 32 米格数，未分配返回零。"
  def zone_unit_count(server \\ __MODULE__, world_id, zone_id),
    do: GenServer.call(server, {:zone_unit_count, world_id, zone_id})

  @impl true
  def init(opts) do
    zones_table = :ets.new(:sovereignty_zones_cache, [:set, :protected, read_concurrency: true])
    cells_table = :ets.new(:sovereignty_cells_cache, [:set, :protected, read_concurrency: true])

    state = %__MODULE__{
      zones_table: zones_table,
      cells_table: cells_table,
      counts_table: :ets.new(:zone_counts, [:set, :private]),
      loaded_worlds: MapSet.new()
    }

    worlds = Keyword.get(opts, :worlds, [])

    state =
      Enum.reduce(worlds, state, fn world_id, acc ->
        load_world_into_ets(acc, world_id)
      end)

    {:ok, state}
  end

  @impl true
  def handle_call({:seed_zone_with_cells, attrs, cells}, _from, state) do
    case Store.seed_zone_with_cells(attrs, cells) do
      {:ok, %{zone: zone, count: count, removed: removed}} ->
        # 全部查区请求经过同一 GenServer，在下次读取前同时完成两个索引的刷新。
        state = sync_zone(state, zone)
        sync_cells(state, zone.world_id, zone.zone_id, cells, removed)
        {:reply, {:ok, count}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({op, attrs}, _from, state) when op in [:define_zone, :seed_zone] do
    result = if op == :seed_zone, do: Store.seed_zone(attrs), else: Store.upsert_zone(attrs)

    case result do
      {:ok, zone} ->
        {:reply, {:ok, zone}, sync_zone(state, zone)}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({op, world_id, zone_id, cells}, _from, state)
      when op in [:assign_zone_cells, :replace_zone_cells] do
    result =
      case op do
        :replace_zone_cells ->
          Store.replace_zone_cells(world_id, zone_id, cells)

        :assign_zone_cells ->
          with {:ok, count} <- Store.assign_cells(world_id, zone_id, cells),
               do: {:ok, %{count: count, removed: []}}
      end

    case result do
      {:ok, %{count: count, removed: removed}} ->
        state = ensure_world_loaded(state, world_id)
        sync_cells(state, world_id, zone_id, cells, removed)
        {:reply, {:ok, count}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:revoke_destroyed_hub, hub}, _from, state) do
    case DataService.SovereigntyHubs.destroy_and_revoke(hub) do
      {:ok, zone} -> {:reply, :ok, sync_zone(state, zone)}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:transfer_zone, world_id, zone_id, new_sovereign_id, reason}, _from, state) do
    case Store.transfer_zone_sovereign(world_id, zone_id, new_sovereign_id, reason) do
      {:ok, updated} ->
        {:reply, {:ok, updated}, sync_zone(state, updated)}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:zone_unit_count, world_id, zone_id}, _from, state) do
    state = ensure_world_loaded(state, world_id)
    {:reply, :ets.lookup_element(state.counts_table, {world_id, zone_id}, 2, 0), state}
  end

  def handle_call({:inspect_zone, world_id, {x, z}}, _from, state) do
    state = ensure_world_loaded(state, world_id)
    {zx, zz} = Contract.cell_of(x, z)
    {:reply, lookup_cell_zone(state, world_id, zx, zz), state}
  end

  def handle_call({:zones_for_rect, world_id, min_xz, max_xz}, _from, state) do
    state = ensure_world_loaded(state, world_id)

    zones =
      Contract.cells_in_rect(min_xz, max_xz)
      |> Enum.map(fn {zx, zz} -> lookup_cell_zone(state, world_id, zx, zz) end)
      |> Enum.uniq_by(fn z -> {z.zone_id, z.sovereign_id, z.security_tier} end)

    {:reply, zones, state}
  end

  defp sync_zone(state, zone) do
    state = ensure_world_loaded(state, zone.world_id)
    :ets.insert(state.zones_table, {{zone.world_id, zone.zone_id}, zone})
    state
  end

  defp sync_cells(state, world_id, zone_id, cells, removed) do
    Enum.each(removed, fn {zx, zz} -> put_cell(state, world_id, zx, zz, nil) end)
    Enum.each(cells, fn {zx, zz} -> put_cell(state, world_id, zx, zz, zone_id) end)
  end

  # 同一入口维护冷加载、重放、跨区改派与删除的派生计数。
  defp put_cell(state, world, zx, zz, zone) do
    key = {world, zx, zz}
    old = :ets.lookup_element(state.cells_table, key, 2, nil)

    if old != zone do
      if old, do: :ets.update_counter(state.counts_table, {world, old}, -1)

      if zone do
        :ets.insert(state.cells_table, {key, zone})
        :ets.update_counter(state.counts_table, {world, zone}, 1, {{world, zone}, 0})
      else
        :ets.delete(state.cells_table, key)
      end
    end
  end

  defp ensure_world_loaded(state, world_id) do
    if MapSet.member?(state.loaded_worlds, world_id) do
      state
    else
      load_world_into_ets(state, world_id)
    end
  end

  defp load_world_into_ets(state, world_id) do
    %{zones: zones, cells: cells} = Store.load_world(world_id)

    Enum.each(zones, fn {zone_id, zone} ->
      :ets.insert(state.zones_table, {{world_id, zone_id}, zone})
    end)

    Enum.each(cells, fn {{zx, zz}, zone_id} ->
      put_cell(state, world_id, zx, zz, zone_id)
    end)

    %{state | loaded_worlds: MapSet.put(state.loaded_worlds, world_id)}
  end

  defp lookup_cell_zone(state, world_id, zx, zz) do
    case :ets.lookup(state.cells_table, {world_id, zx, zz}) do
      [{_, zone_id}] ->
        case :ets.lookup(state.zones_table, {world_id, zone_id}) do
          [{_, zone}] -> zone
          [] -> Contract.unclaimed_zone()
        end

      [] ->
        Contract.unclaimed_zone()
    end
  end
end
