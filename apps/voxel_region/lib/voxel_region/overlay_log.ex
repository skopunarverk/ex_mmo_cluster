defmodule VoxelRegion.OverlayLog do
  @moduledoc """
  `VoxelRegion.World` 的 overlay 日志后端：一笔事务 `%{seq, entries, coarse}` 追加、启动重放、压实检查点。

  正式后端 `VoxelRegion.OverlayLog.Db`（DataService `voxel_overlay_log` 表，决策稿 §9 第 1 项）；
  `VoxelRegion.OverlayLog.File`（`<world_dir>/overlay.log` ETF 帧）只给不起数据库的测试用。

  单个内容版本只允许一个 World 和写回者，离线维护须独占。空间段和非空间实体按同一安全前缀发布。
  File 按独立目录隔离世界，回收一次清完页版本且保留日志帧，仅供串行恢复测试，不提供跨文件事务快照。

  日志表里一行 = 一个条目：kind 0 `cell`（0x77 kind0 线格式）、1 `region`（完整 VXR4）、2 `coarse`（粗格线格式），
  kind 3 为属性/余额元数据，kind 4 为结构格 afterimage（0x77 kind2）。纯液体数量提交不写区域行，
  改记 kind 0 变化格与元数据里的 `liquid_units` 增量（`World.Edits` 日志表示，`World.Log.replay_liquid/2` 回放）。
  `ordinal` 保持事务内顺序；旧的单格入口 `apply_edit` 产出的裸条目 `%{seq, coord, material, coarse}` 入表时归一成事务。
  `checkpoint(handle, txn)` 原子替换截至 `txn.seq` 的前缀，保留更晚事务。append 由 World 串行调用；checkpoint 在 World 的
  检查点任务里执行，可与 append 并发（两个后端都只替换 ≤ seq 的前缀、保留并发追加的更晚事务）。
  """

  alias MmoContracts.Voxel.Codec

  @callback open(world_dir :: String.t(), content_version :: non_neg_integer()) :: term()
  @callback append(handle :: term(), transaction :: map()) :: :ok
  @callback replay(handle :: term()) :: [map()]
  @callback checkpoint(handle :: term(), transaction :: map()) :: :ok

  # M2a 页表（`m2a-page-store.md` §6）：段、实体与全局行由 `World.Pages` 编码；后端只存取。
  @doc "已发布的安全前缀（nil = 未初始化 / 未迁移）。"
  @callback prefix(handle :: term()) :: non_neg_integer() | nil
  @doc "删除高于前缀（nil = 全部）的段、实体与全局行。"
  @callback clear_unpublished(handle :: term(), prefix :: non_neg_integer() | nil) :: :ok
  @doc "新增切点的一批段和实体（发布前不可见）。"
  @callback write_pages(handle :: term(), cut_seq :: non_neg_integer(), rows :: [map()]) :: :ok
  @doc "同一原子单位里写最后一批段、实体、全局行并推进前缀；前缀已不低于切点时 `{:error, {:prefix, p}}`。"
  @callback publish(
              handle :: term(),
              cut_seq :: non_neg_integer(),
              rows :: [map()],
              globals :: binary()
            ) :: :ok | {:error, term()}
  @doc "恢复读取：`%{prefix: nil}` 或 `%{prefix, segments, world_state, globals, txns}`（txns = 前缀之后的日志事务）。"
  @callback load(handle :: term()) :: map()
  @doc "按前缀渐进删除一批，返回删掉的行数（0 = 已清完）。"
  @callback collect(handle :: term(), prefix :: non_neg_integer(), limit :: pos_integer()) ::
              non_neg_integer()

  # M2b 按需装页（`m2b-on-demand-pages.md`）：启动只读头部，页由装页任务按键读。
  @doc "启动读取：`%{prefix: nil}` 或 `%{prefix, globals, world_state, txns, activity: [%{region, payload}]}`（活动索引段的可见版本）。"
  @callback load_head(handle :: term(), activity_segment :: integer()) :: map()
  @doc "当前前缀下这些页（`{level, region}`）的可见段行与粗层片段行：`%{prefix, rows}`。"
  @callback read_pages(
              handle :: term(),
              keys :: [{integer(), tuple()}],
              fragment_segments :: [integer()]
            ) :: map()
  @doc "身份定位：`[{kind, a, b}]` → `%{{kind, a, b} => %{root, home}}`。"
  @callback locate(handle :: term(), ids :: [tuple()]) :: map()
  @doc "当前前缀下有可见段的全部 `{level, region, segment}`。"
  @callback page_keys(handle :: term()) :: [tuple()]

  @doc """
  已部署日志里的设备记录键与撤下的账目（R8-04 增量 2／3）。回放用 `binary_to_term(_, [:safe])`，原子须已存在；现行代码里
  只有惰性加载的迁移模块还提到其中一些（`:circuit`），回放可能早于它加载。本模块在解码前已加载，这些字面量随之进入原子表。
  拟态记录的键（`:semblances` 起）：魔法 v2 切片 4c 删除拟态运行时后，只有一次性迁移
  （`World.SemblanceMigration`）还读其中几项；旧存档的拟态记录带着全部这些键，回放解码时都要已在原子表里。退出条件同该迁移模块。
  """
  def historical_atoms,
    do: [
      :circuit,
      :tool_id,
      :kind,
      :size,
      :anchor,
      :closed,
      :fault,
      :remaining_j,
      :voltage_v,
      :current_a,
      :power_w,
      :circuit_fed_j,
      :circuit_rejected_j,
      :circuit_cooling_j,
      :semblances,
      :mass_kg,
      :radius_m,
      :capacity,
      :temperature_k,
      :glow_w,
      :lifetime_s,
      :age_s,
      :kinetic_j,
      :origin,
      :velocity,
      :t0_us,
      :flight_s,
      :rest,
      :contact,
      :caster,
      :shape,
      :no_gravity,
      :break_on_hit,
      :projectile_source,
      :impact_delivery,
      :semblance_created_j,
      :semblance_exchanged_j,
      :semblance_light_j,
      :forge_exchange_j,
      :semblance_released_j,
      :local_damage,
      :fine_damaged_mask,
      :fine_brick,
      :mass_fraction,
      :brick_volumes,
      :brick_counts,
      # Slice 1 迁出至 character_server 的历史角色资产原子（兼容回放旧版 r8 生产库日志与切点快照）。
      :material_balances,
      :material_supplies,
      :phase_inventory,
      :item_balances,
      :loadouts,
      :caster_state,
      :caster_energy,
      :beacon_attunements,
      :food_receipts,
      :food_ledger,
      :prefab_licenses,
      :escrows,
      :material_receipts,
      :item_receipts,
      :trade_receipts,
      :craft_ledger,
      :service_anchors,
      :holders,
      :public_free,
      :private,
      :commercial
    ]

  # 元数据的写入方：World 与它的状态模块（`world/*.ex`，按文件名得模块名）、结构的持久化记录（`Magic.Structure.to_record/1`）。
  # 八槽与服务锚点枚举分别由装备和服务契约定义，冷进程可在加载物品目录前读取实体行。
  # 在途包包含 SolidCollider 结构和锁档原子。冷 VM 在安全解码前也要先加载这两个契约。
  @metadata_modules [
    MmoContracts.MovableParts,
    MmoContracts.Voxel.SolidCollider,
    VoxelRegion.Prefab.Fine,
    MmoContracts.Equipment,
    MmoContracts.Services,
    VoxelRegion.World,
    VoxelRegion.World.Mechanisms,
    VoxelRegion.World.MechanismEnergy,
    VoxelRegion.MechanismPower,
    VoxelRegion.CoupledMechanism,
    VoxelRegion.RigidMotion,
    VoxelRegion.Magic.Structure
    | for(
        file <- Path.wildcard(Path.join(__DIR__, "world/*.ex")),
        do: Module.concat(VoxelRegion.World, Macro.camelize(Path.basename(file, ".ex")))
      )
  ]

  @doc """
  日志元数据解码（两个后端共用）：调用本模块即保证上面的历史原子已在原子表里。元数据的键是写入方模块里的字面量原子
  （结构记录的 `e_op_mj`、`debt_micro`，施法账的 `cast_waste_j` 等），冷重启的新 VM 回放时这些模块可能还没加载，
  所以解码前先加载全部写入方（magic-inc2 首次双端实跑的冷重启即因此失败；World 拆出状态模块后同理）。
  """
  def term(bytes) do
    unless :persistent_term.get({__MODULE__, :metadata_loaded}, false) do
      Enum.each(@metadata_modules, &({:module, _} = Code.ensure_loaded(&1)))
      :persistent_term.put({__MODULE__, :metadata_loaded}, true)
    end

    :erlang.binary_to_term(bytes, [:safe])
  end

  @doc "事务 → 行（legacy 裸条目先归一成事务）。"
  def rows(%{seq: seq, coord: _} = legacy),
    do:
      rows(
        Map.merge(
          %{seq: seq, entries: [%{legacy | coarse: []}], coarse: legacy.coarse},
          Map.drop(legacy, [:seq, :coord, :material, :coarse])
        )
      )

  def rows(%{seq: seq, entries: entries, coarse: coarse} = txn) do
    entry_rows =
      Enum.map(entries, fn
        %{structure: _, level: level, cell: cell} = entry ->
          %{
            seq: seq,
            kind: 4,
            level: level,
            region: region_of(cell),
            payload: IO.iodata_to_binary(Codec.encode_entry(entry))
          }

        %{payload: bytes} ->
          {:ok, h} = Codec.decode_payload_header(bytes)
          %{seq: seq, kind: 1, level: h.level, region: h.region, payload: bytes}

        cell ->
          %{
            seq: seq,
            kind: 0,
            level: 0,
            region: region_of(cell.coord),
            payload: IO.iodata_to_binary(Codec.encode_entry(cell))
          }
      end)

    coarse_rows =
      Enum.map(coarse, fn c ->
        %{
          seq: seq,
          kind: 2,
          level: c.level,
          region: region_of(c.cell),
          payload: IO.iodata_to_binary(Codec.encode_coarse(c))
        }
      end)

    metadata =
      Map.take(txn, [
        :prepared_projectiles,
        :property_states,
        :epochs,
        :material_balances,
        :item_balances,
        :equipped_loadouts,
        :prefab_licenses,
        :caster_energy,
        :anima,
        :anima_ledger,
        :material_supplies,
        :craft_ledger,
        :food_ledger,
        :food_receipts,
        :placed_by,
        :macro_owners,
        :protection,
        :beacons,
        :beacon_attunements,
        :service_anchors,
        :prefab_instances,
        :instances_delta,
        :movable_parts,
        :movable_parts_delta,
        :mechanisms,
        :mechanisms_delta,
        :mechanism_ledger,
        :phase_inventory,
        :thermal,
        :attachment_serial,
        :attachment_owners,
        :attachment_owners_delta,
        :material_units_per_micro,
        :liquid_active,
        :liquid_units,
        :interaction,
        :interaction_history,
        :interaction_floor
      ])

    state_rows =
      if map_size(metadata) > 0,
        do: [
          %{
            seq: seq,
            kind: 3,
            level: 0,
            region: {0, 0, 0},
            # ETF 自带压缩标记，旧 binary_to_term 读方直接恢复同一元数据。
            payload: :erlang.term_to_binary(metadata, [{:compressed, 1}])
          }
        ],
        else: []

    (entry_rows ++ coarse_rows ++ state_rows)
    |> Enum.with_index()
    |> Enum.map(fn {row, ordinal} -> Map.put(row, :ordinal, ordinal) end)
  end

  @doc "按 (seq, ordinal) 升序的行 → 事务列表（seq 升序）。"
  def transactions(rows) do
    rows
    |> Enum.chunk_by(& &1.seq)
    |> Enum.map(fn [%{seq: seq} | _] = chunk ->
      # 行已按 ordinal 升序：前插后整体反转，保持行序且每笔 O(行数)（逐行 `++ [x]` 为 O(行数²)）。
      Enum.reduce(chunk, %{seq: seq, entries: [], coarse: []}, fn
        %{kind: 1, payload: bytes}, txn ->
          %{txn | entries: [%{seq: seq, payload: bytes} | txn.entries]}

        %{kind: kind, payload: bytes}, txn when kind in [0, 4] ->
          {:ok, cell} = Codec.decode_entry(bytes)
          %{txn | entries: [cell | txn.entries]}

        %{kind: 3, payload: bytes}, txn ->
          Map.merge(txn, term(bytes))

        %{kind: 2, payload: bytes}, txn ->
          {:ok, c} = Codec.decode_coarse(bytes)
          %{txn | coarse: [c | txn.coarse]}
      end)
      |> then(&%{&1 | entries: Enum.reverse(&1.entries), coarse: Enum.reverse(&1.coarse)})
    end)
  end

  defp region_of(cell), do: VoxelRegion.Spatial.region_of(cell)

  @doc "仅保存本片未决弹体预备项的检查点。复用同一后端原子替换语义，不占用世界发布序号。"
  def projectile_handle(path) when is_binary(path), do: path <> ".projectiles"
  def projectile_handle({cv, shard_id, _}), do: {cv, "halo.projectiles/" <> shard_id, nil}
  def projectile_handle(:ephemeral), do: :ephemeral

  defmodule Db do
    @moduledoc "DataService `voxel_overlay_log` 表后端（正式，支持按 `shard_id` / `shard_bounds` 分片隔离）。"
    @behaviour VoxelRegion.OverlayLog
    alias DataService.Voxel.{OverlayLogStore, PageStore}
    alias VoxelRegion.OverlayLog

    @impl true
    def open(_world_dir, cv), do: cv

    @doc "打开指定分片的数据库日志句柄（单世界默认 `shard_id = \"default\"`）。"
    def open(_world_dir, cv, opts) when is_list(opts) do
      case {Keyword.get(opts, :shard_id), Keyword.get(opts, :shard_bounds)} do
        {nil, nil} -> cv
        {"default", nil} -> cv
        {shard_id, bounds} -> {cv, shard_id || "default", bounds}
      end
    end

    defp unpack({cv, shard_id, bounds}),
      do: {cv, [shard_id: shard_id, shard_bounds: bounds]}

    defp unpack(cv), do: {cv, []}

    @impl true
    def append(handle, txn), do: append(handle, txn, nil)

    @doc "将可选角色扣款与本笔日志交给同一个数据库事务。"
    def append(handle, txn, caster_op) do
      {cv, opts} = unpack(handle)
      OverlayLogStore.append(cv, OverlayLog.rows(txn), [caster_op: caster_op] ++ opts)
    end

    @impl true
    def replay(handle) do
      {cv, opts} = unpack(handle)
      cv |> OverlayLogStore.read_all(opts) |> OverlayLog.transactions()
    end

    @impl true
    def checkpoint(handle, txn) do
      {cv, opts} = unpack(handle)
      OverlayLogStore.replace(cv, OverlayLog.rows(txn), Keyword.put(opts, :through_seq, txn.seq))
    end

    @impl true
    def prefix(handle) do
      {cv, opts} = unpack(handle)
      PageStore.prefix(cv, opts)
    end

    @impl true
    def clear_unpublished(handle, prefix) do
      {cv, opts} = unpack(handle)
      PageStore.clear_unpublished(cv, prefix, opts)
    end

    @impl true
    def write_pages(handle, cut_seq, rows) do
      {cv, opts} = unpack(handle)
      PageStore.write(cv, cut_seq, rows, opts)
    end

    @impl true
    def publish(handle, cut_seq, rows, globals) do
      {cv, opts} = unpack(handle)
      PageStore.publish(cv, cut_seq, rows, globals, opts)
    end

    @impl true
    def load(handle) do
      {cv, opts} = unpack(handle)

      case PageStore.load(cv, opts) do
        %{prefix: nil} = none ->
          none

        loaded ->
          loaded |> Map.put(:txns, OverlayLog.transactions(loaded.log)) |> Map.delete(:log)
      end
    end

    @impl true
    def collect(handle, prefix, limit) do
      {cv, opts} = unpack(handle)
      PageStore.collect(cv, prefix, limit, opts)
    end

    @impl true
    def load_head(handle, activity_segment) do
      {cv, opts} = unpack(handle)

      case PageStore.load_head(cv, activity_segment, opts) do
        %{prefix: nil} = none ->
          none

        loaded ->
          loaded |> Map.put(:txns, OverlayLog.transactions(loaded.log)) |> Map.delete(:log)
      end
    end

    @impl true
    def read_pages(handle, keys, fragment_segments) do
      {cv, opts} = unpack(handle)
      PageStore.read_pages(cv, keys, fragment_segments, opts)
    end

    @impl true
    def locate(handle, ids) do
      {cv, opts} = unpack(handle)
      PageStore.locate(cv, ids, opts)
    end

    @impl true
    def page_keys(handle) do
      {cv, opts} = unpack(handle)
      PageStore.page_keys(cv, opts)
    end
  end

  defmodule File do
    @moduledoc """
    `<world_dir>/overlay.log`：`<<len::32, term_to_binary(txn)>>` 帧；只供不起数据库的测试。

    检查点写到旁边的 `overlay.log.checkpoint`（临时文件写完再改名，原子替换），回放 = 检查点 + 日志里 seq 更晚的帧。
    追加与检查点各写各的文件，检查点可在后台任务里执行而不丢 World 同时追加的帧（与 Db 后端“保留 seq > P 行”同一契约）。
    """
    @behaviour VoxelRegion.OverlayLog
    import Bitwise

    @pages_cache :voxim_overlay_file_pages_cache
    @max_cached_files 32

    @doc "确保文件页表只读索引缓存 ETS 表已创建（应用启动时由监督树根进程持有）。"
    def ensure_cache_table do
      case :ets.whereis(@pages_cache) do
        :undefined ->
          try do
            :ets.new(@pages_cache, [:named_table, :set, :public, read_concurrency: true])
          rescue
            ArgumentError -> :ok
          end

          :ok

        _tid ->
          :ok
      end
    end

    @impl true
    def open(world_dir, _cv), do: Path.join(world_dir, "overlay.log")

    @impl true
    def append(path, txn) do
      Elixir.File.mkdir_p!(Path.dirname(path))
      Elixir.File.write!(path, frame(txn), [:append])
    end

    @impl true
    def replay(path) do
      case read_frames(path <> ".checkpoint") do
        [checkpoint] ->
          [checkpoint | for(next <- read_frames(path), next.seq > checkpoint.seq, do: next)]

        [] ->
          read_frames(path)
      end
    end

    @impl true
    def checkpoint(path, txn) do
      Elixir.File.mkdir_p!(Path.dirname(path))
      Elixir.File.write!(path <> ".tmp", frame(txn))
      Elixir.File.rename!(path <> ".tmp", path <> ".checkpoint")
    end

    # 页表：`<world_dir>/pages.etf` = `%{prefix, segments: %{行键 => %{cut => payload}}, world_state: %{实体键 => %{cut => payload}}, globals: %{cut => payload}}`，
    # 只由写回进程读写，整文件写临时文件再改名。日志帧不在这里删（World 并发追加），恢复只读前缀之后的帧。
    @impl true
    def prefix(path), do: read_pages(path).prefix

    @impl true
    def clear_unpublished(path, prefix) do
      floor = prefix || -1
      pages = read_pages(path)

      if pages.segments == %{} and pages.world_state == %{} and pages.globals == %{} do
        :ok
      else
        keep = fn versions -> Map.filter(versions, fn {c, _} -> c <= floor end) end

        write_pages_file(path, %{
          pages
          | segments: filter_versions(pages.segments, keep),
            world_state: filter_versions(pages.world_state, keep),
            globals: keep.(pages.globals)
        })
      end
    end

    @impl true
    def write_pages(path, cut_seq, rows) do
      pages = read_pages(path)
      write_pages_file(path, put_rows(pages, cut_seq, rows))
    end

    @impl true
    def publish(path, cut_seq, rows, globals) do
      pages = read_pages(path)

      if pages.prefix != nil and pages.prefix >= cut_seq do
        {:error, {:prefix, pages.prefix}}
      else
        pages = put_rows(pages, cut_seq, rows)

        write_pages_file(path, %{
          pages
          | prefix: cut_seq,
            globals: Map.put(pages.globals, cut_seq, globals)
        })
      end
    end

    @impl true
    def load(path) do
      case read_pages(path) do
        %{prefix: nil} ->
          %{prefix: nil}

        %{prefix: p} = pages ->
          visible =
            for {key, versions} <- pages.segments,
                {cut, payload} = visible(versions, p),
                cut != nil,
                do: Map.put(key, :payload, payload)

          %{
            prefix: p,
            segments: visible,
            globals: Map.fetch!(pages.globals, p),
            world_state: visible_entities(pages),
            txns: for(txn <- read_frames(path), txn.seq > p, do: txn)
          }
      end
    end

    @impl true
    def collect(path, prefix, _limit) do
      pages = read_pages(path)

      retain = fn versions ->
        {keep, _} = visible(versions, prefix)
        Map.filter(versions, fn {c, _} -> c == keep or c > prefix end)
      end

      next = %{
        pages
        | segments: filter_versions(pages.segments, retain),
          world_state: filter_versions(pages.world_state, retain),
          globals: Map.filter(pages.globals, fn {c, _} -> c >= prefix end)
      }

      removed = count(pages) - count(next)
      if removed > 0, do: write_pages_file(path, next)
      removed
    end

    @impl true
    def load_head(path, activity_segment) do
      case read_pages(path) do
        %{prefix: nil} ->
          %{prefix: nil}

        %{prefix: p} = pages ->
          activity =
            for {%{level: 0, segment: ^activity_segment} = key, versions} <- pages.segments,
                {cut, payload} = visible(versions, p),
                cut != nil,
                do: %{region: key.region, payload: payload}

          %{
            prefix: p,
            globals: Map.fetch!(pages.globals, p),
            world_state: visible_entities(pages),
            activity: activity,
            txns: for(txn <- read_frames(path), txn.seq > p, do: txn)
          }
      end
    end

    @impl true
    def read_pages(path, keys, fragment_segments) do
      {pages, index} = read_pages_indexed(path)
      p = pages.prefix

      rows =
        if p == nil or keys == [] do
          []
        else
          frags = MapSet.new(fragment_segments)

          keys
          |> Enum.uniq()
          |> Enum.reduce(%{}, fn key, acc ->
            acc =
              case Map.get(index.by_direct, key) do
                nil ->
                  acc

                list ->
                  Enum.reduce(list, acc, fn {row_key, row}, m ->
                    if row.level == 0 or not MapSet.member?(frags, row.segment),
                      do: Map.put(m, row_key, row),
                      else: m
                  end)
              end

            frag_list =
              case key do
                {0, _} -> Map.get(index.by_l0_high, key)
                _ -> Map.get(index.by_coarse_high, key)
              end

            case frag_list do
              nil ->
                acc

              list ->
                Enum.reduce(list, acc, fn {row_key, row}, m ->
                  if MapSet.member?(frags, row.segment), do: Map.put(m, row_key, row), else: m
                end)
            end
          end)
          |> Map.values()
        end

      %{prefix: p, rows: rows}
    end

    @impl true
    def locate(_path, []), do: %{}

    def locate(path, ids) do
      locators = Map.get(read_pages(path), :locators, %{})
      for id <- ids, {:ok, value} <- [Map.fetch(locators, id)], into: %{}, do: {id, value}
    end

    @impl true
    def page_keys(path) do
      case read_pages(path) do
        %{prefix: nil} ->
          []

        %{prefix: p} = pages ->
          for {key, versions} <- pages.segments,
              {cut, _} = visible(versions, p),
              cut != nil,
              uniq: true,
              do: {key.level, key.region, key.segment}
      end
    end

    defp visible(versions, p),
      do:
        versions
        |> Enum.filter(&(elem(&1, 0) <= p))
        |> Enum.max_by(&elem(&1, 0), fn -> {nil, nil} end)

    defp visible_entities(pages) do
      for {{domain, key}, versions} <- pages.world_state,
          {cut, payload} = visible(versions, pages.prefix),
          cut != nil,
          do: %{domain: domain, entity_key: key, payload: payload}
    end

    defp filter_versions(rows, keep) do
      for {key, versions} <- rows,
          kept = keep.(versions),
          map_size(kept) > 0,
          into: %{},
          do: {key, kept}
    end

    defp count(pages) do
      for rows <- [pages.segments, pages.world_state],
          {_, versions} <- rows,
          reduce: map_size(pages.globals) do
        total -> total + map_size(versions)
      end
    end

    defp put_rows(pages, cut_seq, rows) do
      {locators, rows} = Enum.split_with(rows, &Map.has_key?(&1, :locator))
      {entities, rows} = Enum.split_with(rows, &Map.has_key?(&1, :world_state))

      put = fn key, payload, acc ->
        Map.update(acc, key, %{cut_seq => payload}, &Map.put(&1, cut_seq, payload))
      end

      segments =
        Enum.reduce(rows, pages.segments, &put.(Map.delete(&1, :payload), &1.payload, &2))

      world_state =
        Enum.reduce(entities, pages.world_state, &put.(&1.world_state, &1.payload, &2))

      # 定位行只插入（与 PG 的 ON CONFLICT DO NOTHING 同义）。
      found = Map.get(pages, :locators, %{})

      located =
        Enum.reduce(locators, found, fn row, acc ->
          Map.put_new(acc, row.locator, Map.take(row, [:root, :home]))
        end)

      %{pages | segments: segments, world_state: world_state} |> Map.put(:locators, located)
    end

    # 仅保留空或已有文件索引读取；写入后同步刷新 ETS 索引缓存，避免每次装页重读并反序列化整份 pages.etf。
    defp read_pages(path), do: elem(read_pages_indexed(path), 0)

    defp read_pages_indexed(path) do
      file = pages_path(path)
      ensure_cache_table()

      case Elixir.File.stat(file, time: :posix) do
        {:ok, %Elixir.File.Stat{inode: inode, mtime: mtime, size: size}} ->
          stamp = {inode, mtime, size}

          case :ets.lookup(@pages_cache, file) do
            [{^file, ^stamp, pages, index}] ->
              {pages, index}

            _ ->
              pages = decode_pages_file!(file)
              index = build_pages_index(pages)
              cache_put_pages(file, stamp, pages, index)
              {pages, index}
          end

        {:error, :enoent} ->
          :ets.delete(@pages_cache, file)
          empty = %{prefix: nil, segments: %{}, world_state: %{}, globals: %{}}
          {empty, empty_index()}
      end
    end

    defp decode_pages_file!(file) do
      bytes = Elixir.File.read!(file)
      Map.put_new(:erlang.binary_to_term(bytes), :world_state, %{})
    end

    defp cache_put_pages(file, stamp, pages, index) do
      if :ets.info(@pages_cache, :size) >= @max_cached_files do
        :ets.delete_all_objects(@pages_cache)
      end

      :ets.insert(@pages_cache, {file, stamp, pages, index})
      :ok
    end

    defp empty_index, do: %{by_direct: %{}, by_l0_high: %{}, by_coarse_high: %{}}

    defp build_pages_index(%{prefix: nil}), do: empty_index()

    defp build_pages_index(%{prefix: p, segments: segments}) do
      Enum.reduce(segments, empty_index(), fn {key, versions}, acc ->
        case visible(versions, p) do
          {nil, _} ->
            acc

          {_cut, payload} ->
            row = Map.put(key, :payload, payload)
            entry = {key, row}
            %{level: level, region: {x, y, z} = region} = key

            acc =
              update_in(acc.by_direct, fn m ->
                Map.update(m, {level, region}, [entry], &[entry | &1])
              end)

            if level > 0 do
              coarse =
                {Integer.floor_div(x, 1 <<< level), Integer.floor_div(y, 1 <<< level),
                 Integer.floor_div(z, 1 <<< level)}

              acc
              |> update_in([:by_l0_high], fn m ->
                Map.update(m, {0, region}, [entry], &[entry | &1])
              end)
              |> update_in([:by_coarse_high], fn m ->
                Map.update(m, {level, coarse}, [entry], &[entry | &1])
              end)
            else
              acc
            end
        end
      end)
    end

    defp write_pages_file(path, pages) do
      file = pages_path(path)
      Elixir.File.mkdir_p!(Path.dirname(path))
      Elixir.File.write!(file <> ".tmp", :erlang.term_to_binary(pages))
      Elixir.File.rename!(file <> ".tmp", file)
      ensure_cache_table()

      case Elixir.File.stat(file, time: :posix) do
        {:ok, %Elixir.File.Stat{inode: inode, mtime: mtime, size: size}} ->
          cache_put_pages(file, {inode, mtime, size}, pages, build_pages_index(pages))

        _ ->
          :ets.delete(@pages_cache, file)
      end

      :ok
    end

    defp pages_path(path), do: Path.join(Path.dirname(path), "pages.etf")

    defp read_frames(path) do
      case Elixir.File.read(path) do
        {:ok, bytes} -> frames(bytes, [])
        {:error, :enoent} -> []
      end
    end

    defp frame(txn) do
      term = :erlang.term_to_binary(txn)
      <<byte_size(term)::32, term::binary>>
    end

    defp frames(<<>>, acc), do: Enum.reverse(acc)

    defp frames(<<len::32, term::binary-size(len), rest::binary>>, acc),
      do: frames(rest, [VoxelRegion.OverlayLog.term(term) | acc])
  end

  defmodule Ephemeral do
    @moduledoc """
    临时内存世界（如城市规划所见即所得实景沙盒）专用的零落盘日志后端。

    遵守 `VoxelRegion.OverlayLog` 同一行为契约，但不执行 ETF 序列化或磁盘读写，
    配合 `World.PageCut` 跳过无意义的冷页写回，避免大批量土方/水体试排被临时刷盘阻塞。
    禁止用于需要跨重启持久化的正式活世界。
    """
    @behaviour VoxelRegion.OverlayLog

    @impl true
    def open(_world_dir, _cv), do: :ephemeral

    @impl true
    def append(_handle, _txn), do: :ok

    @impl true
    def replay(_handle), do: []

    @impl true
    def checkpoint(_handle, _txn), do: :ok

    @impl true
    def prefix(_handle), do: nil

    @impl true
    def clear_unpublished(_handle, _prefix), do: :ok

    @impl true
    def write_pages(_handle, _cut_seq, _rows), do: :ok

    @impl true
    def publish(_handle, _cut_seq, _rows, _globals), do: :ok

    @impl true
    def load(_handle), do: %{prefix: nil}

    @impl true
    def collect(_handle, _prefix, _limit), do: 0

    @impl true
    def load_head(_handle, _activity_segment), do: %{prefix: nil}

    @impl true
    def read_pages(_handle, _keys, _fragment_segments), do: %{prefix: nil, rows: []}

    @impl true
    def locate(_handle, _ids), do: %{}

    @impl true
    def page_keys(_handle), do: []
  end
end
