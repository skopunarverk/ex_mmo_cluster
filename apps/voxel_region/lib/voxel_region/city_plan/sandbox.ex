defmodule VoxelRegion.CityPlan.Sandbox do
  @moduledoc """
  分类：全局系统功能（城市规划编辑器地块工作副本 SSOT 与增量 Diff 实时引擎）。

  设计依据：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md`（2026-12-11 架构升级）。
  核心职责：
  - `open/2`：从活世界 `World.parcel_export/2` 切出待建设有界地块副本，挂载到在
    `VoxelRegion.WorldRegistry` 注册的独立隔离 `VoxelRegion.World`（隔离临时文件日志，绝不写活世界数据库，
    完整保留真实热/液/电路/照明涌现）；
  - `apply_plan/2`：将声明式 `CityPlan` v1 在缓存的 `BaseSiteSnapshot` 上用唯一 `Compiler` 求值，
    并计算与上一轮结果的最小增量 Diff（差异格 + 差异 Prefab 增删 + 删改无损复原基线地形/树木），
    仅向沙盒 World 提交增量改动并返回精确 `dirty_regions`；
  - `refresh_from_live/1`：从活世界重新 `parcel_export/2` 拉取最新 `source_seq` 同步外部变化，
    并无损重演当前 `CityPlan`（外部改动与 `required` 规划冲突时显式报错定位）；
  - `publish_to_live/3`：导出沙盒 `VXPL` 并经 `World.parcel_install/4`（独立修订 `key`）安装回活世界；
  - 自维护活性：内置空闲超时自动销毁，`terminate/2` 始终回收 `WorldRegistry` 动态世界与临时目录。
  """

  use GenServer
  require Logger

  alias MmoContracts.CityPlan
  alias MmoContracts.Voxel.{Codec, Skins}
  alias MmoContracts.VoxelMaterialCatalog, as: Materials
  alias VoxelRegion.{CityPlan.Author, CityPlan.Compiler, LogProjection, Prefab, World, WorldRegistry}
  alias VoxelRegion.World.Parcel

  @registry VoxelRegion.CityPlan.Sandbox.Registry
  @supervisor VoxelRegion.CityPlan.SandboxSupervisor
  @default_idle_timeout_ms 30 * 60 * 1000
  @region_size_m 64
  @max_box_axis_m 512
  @max_box_volume 16_777_216
  @default_max_sandboxes 8
  @valid_sandbox_id_regex ~r/^[a-zA-Z0-9_-]{1,64}$/

  # ---- 公共 API ----

  @doc """
  打开（或复用）一个城市规划沙盒工作副本。

  选项 `opts`：
  - `:sandbox_id` — 指定沙盒 ID（缺省按 `plan_id` + 唯一后缀生成）；
  - `:source_world` — 外部活世界引用（默认 `VoxelRegion.World`）；
  - `:box` — 有界场址盒 `{{x0,y0,z0},{x1,y1,z1}}`（若传入 `%CityPlan{}` 则默认取其 `bounds_macro_xyz`）；
  - `:plan` — 可选初始 `%CityPlan{}`，打开后立即首轮应用；
  - `:world_opts` — 可选透传给隔离沙盒 `VoxelRegion.World` 的启动参数（测试可显式注入）；
  - `:idle_timeout_ms` — 空闲自动回收时间（毫秒，默认 30 分钟）。
  """
  @spec open(keyword()) :: {:ok, map()} | {:error, term()}
  def open(opts) when is_list(opts) do
    plan = Keyword.get(opts, :plan)
    box = Keyword.get(opts, :box) || (plan && plan.bounds_macro_xyz)

    with :ok <- validate_box(box),
         {:ok, sandbox_id} <- resolve_sandbox_id(Keyword.get(opts, :sandbox_id), plan),
         :ok <- check_sandbox_quota(sandbox_id) do
      world_id = "cityplan_sb_" <> sandbox_id

      init_opts =
        opts
        |> Keyword.put(:sandbox_id, sandbox_id)
        |> Keyword.put(:world_id, world_id)
        |> Keyword.put(:box, box)

      spec = %{
        id: {:cityplan_sandbox, sandbox_id},
        start: {__MODULE__, :start_link, [init_opts]},
        restart: :temporary
      }

      case DynamicSupervisor.start_child(@supervisor, spec) do
        {:ok, pid} ->
          GenServer.call(pid, :summary, 180_000)

        {:error, {:already_started, _pid}} ->
          # 绝不允许复用已存在的同名活动沙盒绕过新建校验或串改其他会话状态
          {:error, :sandbox_id_already_exists}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "查询当前沙盒状态摘要（基线 `source_seq`、沙盒 `sandbox_seq`、修订号、所属 `world_id`）。"
  @spec status(String.t()) :: {:ok, map()} | {:error, :unknown_sandbox}
  def status(sandbox_id) when is_binary(sandbox_id) do
    call_sandbox(sandbox_id, :summary)
  end

  @doc "向沙盒提交新版 `CityPlan`，执行最小增量 Diff 编译与落地，返回变更统计与 `dirty_regions`（支持可选 `expected_session_nonce` 核验）。"
  @spec apply_plan(String.t(), CityPlan.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_plan(sandbox_id, %CityPlan{} = plan, opts \\ []) when is_binary(sandbox_id) and is_list(opts) do
    call_sandbox(sandbox_id, {:apply_plan, plan, opts})
  end

  @doc "在当前沙盒真实场地基线上执行纯只读编译校验（不修改沙盒 World，不推进修订，不触碰磁盘）。"
  @spec validate_plan(String.t(), CityPlan.t()) :: {:ok, map()} | {:error, term()}
  def validate_plan(sandbox_id, %CityPlan{} = plan) when is_binary(sandbox_id) do
    call_sandbox(sandbox_id, {:validate_plan, plan})
  end

  @doc """
  拉取沙盒隔离 World 自 `since_seq` 之后由静置物理/水体/热力/照明涌现产生的新提交脏区；
  支持可选 `:probe_box` 在同一权威 World 中查询有界水尺液量与属性行观测读数。
  """
  @spec changes_since(String.t(), non_neg_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def changes_since(sandbox_id, since_seq, opts \\ [])
      when is_binary(sandbox_id) and is_integer(since_seq) and since_seq >= 0 do
    call_sandbox(sandbox_id, {:changes_since, since_seq, opts})
  end

  @doc "查询当前沙盒最近一次冲突的结构化诊断（含全部冲突放置、已写入的远端非冲突外改格及其 dirty_regions）。"
  @spec conflict_diagnostics(String.t()) :: {:ok, map() | nil} | {:error, :unknown_sandbox}
  def conflict_diagnostics(sandbox_id) when is_binary(sandbox_id) do
    call_sandbox(sandbox_id, :conflict_diagnostics)
  end

  @doc "从外部活世界重新导出最新地块基线，合并外部变化并无损重演当前 `CityPlan`。"
  @spec refresh_from_live(String.t()) :: {:ok, map()} | {:error, term()}
  def refresh_from_live(sandbox_id) when is_binary(sandbox_id) do
    call_sandbox(sandbox_id, :refresh_from_live)
  end

  @doc "将沙盒工作副本导出为 `VXPL` 并安装回外部活世界（独立修订 `key`）。"
  @spec publish_to_live(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def publish_to_live(sandbox_id, key, opts \\ [])
      when is_binary(sandbox_id) and is_binary(key) do
    call_sandbox(sandbox_id, {:publish_to_live, key, opts})
  end

  @doc "关闭沙盒并释放其隔离 `VoxelRegion.World` 与临时目录。"
  @spec close(String.t()) :: :ok | {:error, :unknown_sandbox}
  def close(sandbox_id) when is_binary(sandbox_id) do
    case lookup_pid(sandbox_id) do
      nil ->
        {:error, :unknown_sandbox}

      pid ->
        DynamicSupervisor.terminate_child(@supervisor, pid)
    end
  end

  @doc false
  def start_link(opts) do
    sandbox_id = Keyword.fetch!(opts, :sandbox_id)
    GenServer.start_link(__MODULE__, opts, name: via(sandbox_id))
  end

  defp via(sandbox_id), do: {:via, Registry, {@registry, sandbox_id}}

  defp lookup_pid(sandbox_id) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, sandbox_id) do
        [{pid, _}] -> if Process.alive?(pid), do: pid, else: nil
        [] -> nil
      end
    else
      nil
    end
  end

  defp call_sandbox(sandbox_id, msg) do
    case lookup_pid(sandbox_id) do
      nil -> {:error, :unknown_sandbox}
      pid -> GenServer.call(pid, msg, 180_000)
    end
  end

  # ---- GenServer 回调 ----

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    sandbox_id = Keyword.fetch!(opts, :sandbox_id)
    world_id = Keyword.fetch!(opts, :world_id)
    source_world = Keyword.get(opts, :source_world, VoxelRegion.World)
    box = Keyword.fetch!(opts, :box)
    initial_plan = Keyword.get(opts, :plan)
    idle_timeout_ms = Keyword.get(opts, :idle_timeout_ms, @default_idle_timeout_ms)

    sandbox_root =
      Path.join(
        System.tmp_dir!(),
        "voxim_cityplan_sb_#{sandbox_id}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(sandbox_root)

    with {:ok, base_parcel} <- World.parcel_export(source_world, box),
         {:ok, world_opts} <-
           build_sandbox_world_opts(sandbox_root, Keyword.get(opts, :world_opts)),
         {:ok, world_pid} <- WorldRegistry.start_world(world_id, world_opts),
         {:ok, _receipt} <-
           World.parcel_install(world_pid, "sandbox_base_v1", base_parcel, {0, 0, 0}) do
      world_monitor_ref = Process.monitor(world_pid)
      # 为沙盒有界地块注册真实涌现模拟窗口（照明、电路、水体、热力、结构）；进程退出时 World 自动回收。
      :ok = World.set_simulation_windows(world_pid, [box_to_tile_box(box)])
      base_site = Compiler.site_from_parcel(base_parcel)

      state = %{
        sandbox_id: sandbox_id,
        session_nonce: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
        world_id: world_id,
        world_pid: world_pid,
        world_monitor_ref: world_monitor_ref,
        source_world: source_world,
        sandbox_root: sandbox_root,
        box: box,
        source_seq: Map.get(base_parcel, :seq, 0),
        # base_site 始终保存“未叠加本规划”的外部场地基线；live_ref_* 保存活世界最近一次 open/refresh/fresh-publish 快照，
        # 用于 CAS 校验与外部增量差分；published_own_* 记录本沙盒最近一次真实发布写入活世界的实例与编辑，
        # 供 full refresh 精确剔除己方旧发布成果而不误伤外部同址换主实例。
        base_site: base_site,
        base_liquid_cells: positive_liquid_coords(Map.get(base_parcel, :liquid_units, %{})),
        live_ref_fingerprint: Parcel.fingerprint(base_parcel),
        live_ref_cells: base_site.cells,
        live_ref_skins: non_zero_skins(base_parcel.cells),
        live_ref_extras: parcel_extras(base_parcel),
        published_own_live_roots: MapSet.new(),
        published_own_live_instances: MapSet.new(),
        published_plan_edits: %{},
        published_plan_final_cells: %{},
        published_plan_liquid_units: %{},
        published_keys: %{},
        external_obstacles: MapSet.new(),
        last_plan: nil,
        last_required_footprints: %{},
        last_edits_map: %{},
        last_liquid_cells: MapSet.new(),
        last_planned_liquid_cells: MapSet.new(),
        last_prefabs_by_id: %{},
        last_summary: %{cut_cells: 0, fill_cells: 0, net_fill_cells: 0},
        last_skipped_optional: [],
        conflict_reason: nil,
        last_conflict_diagnostics: nil,
        revision: 0,
        idle_timeout_ms: idle_timeout_ms
      }

      case initial_plan do
        %CityPlan{} = plan ->
          case do_apply_plan(state, plan) do
            {:ok, _reply, next_state} ->
              Logger.info(
                "cityplan_sandbox_opened sandbox_id=#{sandbox_id} world_id=#{world_id} source_seq=#{next_state.source_seq} sandbox_seq=#{World.seq(world_pid)}"
              )

              {:ok, next_state, idle_timeout_ms}

            {:error, reason} ->
              cleanup_resources(world_id, sandbox_root)
              {:stop, reason}

            {:error, reason, _failed_state} ->
              cleanup_resources(world_id, sandbox_root)
              {:stop, reason}
          end

        nil ->
          Logger.info(
            "cityplan_sandbox_opened sandbox_id=#{sandbox_id} world_id=#{world_id} source_seq=#{state.source_seq} sandbox_seq=#{World.seq(world_pid)}"
          )

          {:ok, state, idle_timeout_ms}
      end
    else
      {:error, reason} ->
        cleanup_resources(world_id, sandbox_root)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:summary, _from, state) do
    reply = {:ok, build_summary(state, all_box_regions(state.box))}
    {:reply, reply, state, state.idle_timeout_ms}
  end

  def handle_call(:conflict_diagnostics, _from, state) do
    {:reply, {:ok, state.last_conflict_diagnostics}, state, state.idle_timeout_ms}
  end

  def handle_call({:changes_since, since_seq, opts}, _from, state) do
    current_seq = World.seq(state.world_pid)

    {reset_required, dirty_regions} =
      if current_seq <= since_seq do
        {false, []}
      else
        case World.entries_after(state.world_pid, since_seq) do
          {:error, :cursor_expired} ->
            {true, all_box_regions(state.box)}

          txns when is_list(txns) ->
            {false, txns_to_dirty_regions(txns)}
        end
      end

    telemetry = maybe_probe_telemetry(state, current_seq, Keyword.get(opts, :probe_box))

    reply = %{
      sandbox_id: state.sandbox_id,
      session_nonce: state.session_nonce,
      world_id: state.world_id,
      source_seq: state.source_seq,
      sandbox_seq: current_seq,
      revision: state.revision,
      corrupted: match?({:sandbox_corrupted, _, _}, state.conflict_reason),
      reset_required: reset_required,
      dirty_regions: dirty_regions,
      telemetry: telemetry
    }

    {:reply, {:ok, reply}, state, state.idle_timeout_ms}
  end

  # 沙盒因回滚或整装清理失败进入损坏锁后，彻底禁止普通 apply_plan 与 validate_plan（只允许 refresh_from_live 重建或 close）
  def handle_call({:apply_plan, %CityPlan{} = plan, opts}, _from, state) do
    with :ok <- check_expected_session_nonce(Keyword.get(opts, :expected_session_nonce), state.session_nonce),
         :ok <- check_not_corrupted(state.conflict_reason),
         :ok <- check_expected_revision(Keyword.get(opts, :expected_revision), state.revision) do
      case do_apply_plan(state, plan) do
        {:ok, reply, next_state} ->
          {:reply, {:ok, reply}, next_state, next_state.idle_timeout_ms}

        {:error, reason, next_state} ->
          diag = build_reason_conflict_diagnostics(state.world_pid, state.source_seq, [], [], reason)
          {:reply, {:error, reason}, %{next_state | last_conflict_diagnostics: diag}, next_state.idle_timeout_ms}

        {:error, reason} ->
          diag = build_reason_conflict_diagnostics(state.world_pid, state.source_seq, [], [], reason)
          {:reply, {:error, reason}, %{state | last_conflict_diagnostics: diag}, state.idle_timeout_ms}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}
    end
  end

  def handle_call(
        {:validate_plan, %CityPlan{}},
        _from,
        %{conflict_reason: {:sandbox_corrupted, _, _} = reason} = state
      ) do
    {:reply, {:error, {:sandbox_in_conflict, reason}}, state, state.idle_timeout_ms}
  end

  def handle_call({:validate_plan, %CityPlan{} = plan}, _from, state) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, catalog} <- Author.load_referenced_geometries(state.world_pid, plan),
         req_footprints = compute_placement_footprints(plan, catalog, :required),
         :ok <- check_obstacle_conflict_for_apply(state.external_obstacles, req_footprints),
         {filtered_plan, obstacle_skipped} =
           filter_optional_blocked_by_obstacles(plan, catalog, state.external_obstacles),
         {:ok, compiled} <- Compiler.compile(filtered_plan, state.base_site, catalog),
         :ok <- check_edits_against_obstacles(compiled.edits, state.base_site.cells, state.external_obstacles) do
      all_skipped = obstacle_skipped ++ compiled.diagnostics.skipped_optional

      reply = %{
        ok: true,
        sandbox_id: state.sandbox_id,
        session_nonce: state.session_nonce,
        world_id: state.world_id,
        source_seq: state.source_seq,
        revision: state.revision,
        edits_count: length(compiled.edits),
        liquid_cells_count: length(Map.get(compiled, :liquid_cells, [])),
        prefabs_count: length(compiled.prefabs),
        earthwork_summary: compiled.earthwork_summary,
        skipped_optional: all_skipped,
        elapsed_ms: System.monotonic_time(:millisecond) - t0
      }

      {:reply, {:ok, reply}, state, state.idle_timeout_ms}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}
    end
  end

  def handle_call(:refresh_from_live, _from, state) do
    t0 = System.monotonic_time(:millisecond)

    case World.parcel_export(state.source_world, state.box) do
      {:ok, new_parcel} ->
        new_seq = Map.get(new_parcel, :seq, 0)
        new_fp = Parcel.fingerprint(new_parcel)

        if new_fp == state.live_ref_fingerprint and is_nil(state.conflict_reason) do
          next_state = %{state | source_seq: new_seq}

          reply = %{
            changed: false,
            sandbox_id: state.sandbox_id,
            session_nonce: state.session_nonce,
            world_id: state.world_id,
            source_seq: new_seq,
            sandbox_seq: World.seq(state.world_pid),
            revision: state.revision,
            skipped_optional: state.last_skipped_optional,
            dirty_regions: [],
            elapsed_ms: System.monotonic_time(:millisecond) - t0
          }

          {:reply, {:ok, reply}, next_state, state.idle_timeout_ms}
        else
          old_seq = state.source_seq
          new_cells = parcel_material_cells(new_parcel.cells)
          new_skins = non_zero_skins(new_parcel.cells)
          new_extras = parcel_extras(new_parcel)

          {ext_diff, ext_has_nonzero_skin?} =
            compute_external_cell_diff(state.live_ref_cells, new_parcel.cells)

          ext_coord_set = MapSet.new(ext_diff, &elem(&1, 0))

          # 持久维护全地块外部非植被实体集合（不仅限于旧 required 足迹）：
          # 即使后续把建筑移到新址 X 或把冲突房改成 optional，也绝不允许 auto_plinth 静默切空外部已放实体（P0-3）。
          next_obstacles =
            update_external_obstacles(
              state.external_obstacles,
              ext_diff,
              new_cells
            )

          prefab_hit = detect_obstacle_conflict(next_obstacles, state.last_required_footprints)

          instances_same? = new_extras.instances == state.live_ref_extras.instances
          refined_same? = new_extras.refined == state.live_ref_extras.refined
          attachments_same? = new_extras.attachments == state.live_ref_extras.attachments
          # 含液量记录的格若发生跨材质相变（如水 21 -> 等量冰 20），普通 apply_edits 会因 use_liquid_tool 拒写，必须走 full refresh 保持状态同构
          liquid_units_same? =
            new_extras.liquid_units == state.live_ref_extras.liquid_units and
              not Enum.any?(ext_diff, fn {coord, _} -> Map.has_key?(new_extras.liquid_units, coord) end)

          owners_same? =
            new_extras.macro_owners == state.live_ref_extras.macro_owners and
              new_extras.attachment_owners == state.live_ref_extras.attachment_owners and
              new_extras.property_rows == state.live_ref_extras.property_rows

          skins_ok? =
            not ext_has_nonzero_skin? and
              Map.drop(new_skins, MapSet.to_list(ext_coord_set)) ==
                Map.drop(state.live_ref_skins, MapSet.to_list(ext_coord_set))

          structural_same? =
            instances_same? and refined_same? and attachments_same? and
              liquid_units_same? and owners_same? and skins_ok?

          corrupted? = match?({:sandbox_corrupted, _, _}, state.conflict_reason)

          can_incremental? =
            not corrupted? and is_nil(state.conflict_reason) and structural_same? and
              prefab_hit == :ok

          Logger.info(
            "cityplan_sandbox_refresh_plan sandbox_id=#{state.sandbox_id} mode=#{if can_incremental?, do: :incremental, else: :full} ext_diff=#{length(ext_diff)} instances_same=#{instances_same?} refined_same=#{refined_same?} attachments_same=#{attachments_same?} liquid_same=#{liquid_units_same?} owners_same=#{owners_same?} skins_ok=#{skins_ok?} prefab_hit=#{prefab_hit != :ok}"
          )

          cond do
            not corrupted? and structural_same? and is_nil(state.conflict_reason) and
                match?({:conflict, _, _}, prefab_hit) ->
              {:conflict, pl_id, hit_coords} = prefab_hit
              reason = {:placement_conflict, pl_id, hit_coords}
              prefab_cells = all_prefab_footprint_cells(state.last_prefabs_by_id)
              all_conflicts = detect_all_obstacle_conflicts(next_obstacles, state.last_required_footprints)
              conflict_hit_set = collect_conflict_hit_set(all_conflicts)

              # 必须先把所有非冲突、非规划覆盖的外部格（如远处 X）同步写入沙盒 World，
              # 同时将阻挡格 H 排除出 merged_ext_cells，避免同格既画红框又画青框（P1-6）。
              visible_ext_edits =
                Enum.reject(ext_diff, fn {coord, _} ->
                  Map.has_key?(state.last_edits_map, coord) or MapSet.member?(prefab_cells, coord)
                end)

              merged_non_conflict_coords =
                visible_ext_edits
                |> Enum.map(&elem(&1, 0))
                |> Enum.reject(&MapSet.member?(conflict_hit_set, &1))

              case apply_diff_edits(state.world_pid, visible_ext_edits) do
                :ok ->
                  ext_coords = Enum.map(visible_ext_edits, &elem(&1, 0))
                  ext_dirty = coords_to_dirty_regions(ext_coords)

                  conflict_diag = %{
                    sandbox_seq: World.seq(state.world_pid),
                    source_seq: new_seq,
                    dirty_regions: ext_dirty,
                    merged_ext_cells: merged_non_conflict_coords |> Enum.sort() |> Enum.take(64),
                    conflicts: all_conflicts
                  }

                  conflict_state = %{
                    state
                    | source_seq: new_seq,
                      live_ref_fingerprint: new_fp,
                      live_ref_cells: new_cells,
                      live_ref_skins: new_skins,
                      live_ref_extras: new_extras,
                      external_obstacles: next_obstacles,
                      base_site: Compiler.patch_site_cells(state.base_site, ext_diff),
                      conflict_reason: reason,
                      last_conflict_diagnostics: conflict_diag
                  }

                  {:reply, {:error, {:external_conflict, reason}}, conflict_state,
                   conflict_state.idle_timeout_ms}

                {:error, write_err} ->
                  {:reply, {:error, write_err}, state, state.idle_timeout_ms}
              end

            can_incremental? ->
              refresh_incremental(
                %{state | external_obstacles: next_obstacles},
                new_cells,
                new_seq,
                new_fp,
                new_skins,
                new_extras,
                ext_diff,
                old_seq,
                t0
              )

            true ->
              refresh_full_reinstall(
                %{state | external_obstacles: next_obstacles},
                new_parcel,
                new_cells,
                new_seq,
                new_fp,
                new_skins,
                new_extras,
                ext_coord_set,
                prefab_hit,
                old_seq,
                t0
              )
          end
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}
    end
  end

  def handle_call({:publish_to_live, key, opts}, _from, state) do
    t0 = System.monotonic_time(:millisecond)
    expected_rev = Keyword.get(opts, :expected_revision)
    # 以规划修订号 state.revision 作为 key 绑定签名，并连同 sandbox_id + 不可复用 session_nonce 写入持久回执 source_tag，
    # 防止另一沙盒或关闭后以相同显式 ID 重开的沙盒复用旧 key 冒充新发布成功。
    cur_sig = state.revision

    my_source_tag = %{
      sandbox_id: state.sandbox_id,
      session_nonce: state.session_nonce,
      revision: state.revision
    }

    with :ok <- check_expected_session_nonce(Keyword.get(opts, :expected_session_nonce), state.session_nonce),
         :ok <- check_not_in_conflict(state.conflict_reason),
         :ok <- check_expected_revision(expected_rev, state.revision),
         :ok <- check_publish_key_uniqueness(state.published_keys, key, cur_sig) do
      # 除非显式传入 force: true，否则强制注入当前活世界基线指纹（禁止通过显式 nil 绕过 CAS）
      install_opts =
        opts
        |> Keyword.put(:return_post_state, true)
        |> Keyword.put(:source_tag, my_source_tag)
        |> then(fn o ->
          if Keyword.get(o, :force, false) == true do
            Keyword.delete(o, :expected_base_fingerprint)
          else
            Keyword.put(o, :expected_base_fingerprint, state.live_ref_fingerprint)
          end
        end)

      with {:ok, vxpl_bytes} <- Author.export_vxpl(state.world_pid, state.box),
           {:ok, raw_receipt} <-
             Author.install_vxpl(state.source_world, key, vxpl_bytes, {0, 0, 0}, install_opts) do
        replayed? = Map.get(raw_receipt, :replayed, false)
        {post_parcel, raw_receipt} = Map.pop(raw_receipt, :post_parcel)
        {id_map, public_receipt} = Map.pop(raw_receipt, :instance_id_map)

        # 异源同键拦截：若命中的旧回执并非来自本沙盒当前修订，绝不返回 200 假成功
        if replayed? and Map.get(public_receipt, :source_tag) != my_source_tag do
          {:reply, {:error, {:publish_key_already_used, key}}, state, state.idle_timeout_ms}
        else
          new_live_seq = Map.fetch!(public_receipt, :seq)

          # 仅在本次确实发生新安装（非旧 key 幂等重放）时，才以安装同一回合原子导出的 post_parcel 更新活世界参照快照；
          # 重放旧回执绝不触碰 live_ref_*，防止把安装后新落入活世界的外部修改误吸收进基线。
          next_state =
            if not replayed? and is_map(post_parcel) do
              own_sb_roots = MapSet.new(Map.values(state.last_prefabs_by_id), & &1.instance_id)

              own_live_roots =
                for {sb_id, live_id} <- id_map || %{},
                    MapSet.member?(own_sb_roots, sb_id),
                    into: MapSet.new() do
                  live_id
                end

              # 展开整棵子实例树（含嵌套子部件），供 full refresh 精确识别己方全部归属
              own_live_all =
                expand_live_subtrees(Map.get(post_parcel, :instances, %{}), own_live_roots)

              post_liquids = Map.get(post_parcel, :liquid_units, %{})
              post_cells_map = parcel_material_cells(post_parcel.cells)

              # 同时记录发布后的液量与最终材质（如水 21），防止外部相变为等量冰 20 时 full refresh 误排（R6 §4.1）
              pub_liquid_units =
                for coord <- state.last_liquid_cells,
                    q = Map.get(post_liquids, coord, 0),
                    q > 0,
                    into: %{} do
                  {coord, {q, Map.get(post_cells_map, coord, 0)}}
                end

              # P0-1 & P0-2 核心：按发布后真实落盘的最终材质（如房身 46、渠水 21、台地 14）建账，
              # 而不是用编译器清坑前的中间态 0，确保 full refresh 清房/排水后 100% 恢复原底土材质。
              pub_final_cells =
                for coord <- Map.keys(state.last_edits_map), into: %{} do
                  {coord, Map.get(post_cells_map, coord, 0)}
                end

              %{
                state
                | source_seq: new_live_seq,
                  live_ref_fingerprint: Parcel.fingerprint(post_parcel),
                  live_ref_cells: post_cells_map,
                  live_ref_skins: non_zero_skins(post_parcel.cells),
                  live_ref_extras: parcel_extras(post_parcel),
                  published_own_live_roots: own_live_roots,
                  published_own_live_instances: own_live_all,
                  published_plan_edits: state.last_edits_map,
                  published_plan_final_cells: pub_final_cells,
                  published_plan_liquid_units: pub_liquid_units,
                  published_keys: Map.put(state.published_keys, key, cur_sig)
              }
            else
              %{state | published_keys: Map.put_new(state.published_keys, key, cur_sig)}
            end

          Logger.info(
            "cityplan_sandbox_published sandbox_id=#{state.sandbox_id} key=#{key} replayed=#{replayed?} live_seq=#{new_live_seq} vxpl_bytes=#{byte_size(vxpl_bytes)}"
          )

          reply = %{
            sandbox_id: state.sandbox_id,
            world_id: state.world_id,
            key: key,
            replayed: replayed?,
            vxpl_bytes: byte_size(vxpl_bytes),
            live_receipt: public_receipt,
            live_seq: new_live_seq,
            elapsed_ms: System.monotonic_time(:millisecond) - t0
          }

          {:reply, {:ok, reply}, next_state, next_state.idle_timeout_ms}
        end
      else
        {:error, {:post_install_export_failed_after_commit, _, _} = reason} ->
          corrupt_state = %{
            state
            | conflict_reason: {:sandbox_corrupted, :publish_post_export_failed, reason}
          }

          {:reply, {:error, reason}, corrupt_state, corrupt_state.idle_timeout_ms}

        {:error, reason} ->
          {:reply, {:error, reason}, state, state.idle_timeout_ms}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}
    end
  end

  defp check_expected_session_nonce(nil, _actual), do: :ok
  defp check_expected_session_nonce(expected, actual) when expected == actual, do: :ok

  defp check_expected_session_nonce(expected, actual),
    do: {:error, {:sandbox_session_mismatch, %{expected: expected, actual: actual}}}

  defp check_not_corrupted({:sandbox_corrupted, _, _} = reason),
    do: {:error, {:sandbox_in_conflict, reason}}

  defp check_not_corrupted(_), do: :ok

  defp check_not_in_conflict(nil), do: :ok
  defp check_not_in_conflict(reason), do: {:error, {:sandbox_in_conflict, reason}}

  defp check_expected_revision(nil, _actual), do: :ok
  defp check_expected_revision(expected, actual) when expected == actual, do: :ok

  defp check_expected_revision(expected, actual),
    do: {:error, {:sandbox_revision_mismatch, %{expected: expected, actual: actual}}}

  defp check_publish_key_uniqueness(published_keys, key, cur_sig) do
    case Map.fetch(published_keys, key) do
      :error -> :ok
      {:ok, ^cur_sig} -> :ok
      {:ok, _other} -> {:error, {:publish_key_already_used, key}}
    end
  end

  @impl true
  def handle_info(:timeout, state) do
    Logger.info("cityplan_sandbox_idle_timeout sandbox_id=#{state.sandbox_id}")
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, %{world_monitor_ref: ref, world_pid: pid} = state) do
    Logger.warning(
      "cityplan_sandbox_world_down sandbox_id=#{state.sandbox_id} world_id=#{state.world_id} reason=#{inspect(reason)}"
    )

    {:stop, {:sandbox_world_down, reason}, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state, state.idle_timeout_ms}
  end

  @impl true
  def terminate(_reason, state) do
    cleanup_resources(state.world_id, state.sandbox_root)
    :ok
  end

  # ---- 外部活世界变更刷新（增量优先 / 结构变更回退整块重装）----

  defp refresh_incremental(
         state,
         new_cells,
         new_seq,
         new_fp,
         new_skins,
         new_extras,
         ext_diff,
         old_seq,
         t0
       ) do
    visible_ext_edits =
      Enum.reject(ext_diff, fn {coord, _} -> Map.has_key?(state.last_edits_map, coord) end)

    with :ok <- apply_diff_edits(state.world_pid, visible_ext_edits) do
      ext_dirty_regions = coords_to_dirty_regions(Enum.map(visible_ext_edits, &elem(&1, 0)))

      refreshed_state = %{
        state
        | source_seq: new_seq,
          base_site: Compiler.patch_site_cells(state.base_site, ext_diff),
          live_ref_fingerprint: new_fp,
          live_ref_cells: new_cells,
          live_ref_skins: new_skins,
          live_ref_extras: new_extras
      }

      case state.last_plan do
        %CityPlan{} = prev_plan ->
          case do_apply_plan(refreshed_state, prev_plan) do
            {:ok, apply_reply, final_state} ->
              merged_dirty =
                Enum.uniq(ext_dirty_regions ++ apply_reply.dirty_regions) |> Enum.sort()

              Logger.info(
                "cityplan_sandbox_refreshed sandbox_id=#{state.sandbox_id} mode=incremental old_source_seq=#{old_seq} source_seq=#{new_seq} ext_edits=#{length(visible_ext_edits)} dirty_regions=#{length(merged_dirty)}"
              )

              reply =
                apply_reply
                |> Map.put(:changed, true)
                |> Map.put(:old_source_seq, old_seq)
                |> Map.put(:dirty_regions, merged_dirty)
                |> Map.put(:elapsed_ms, System.monotonic_time(:millisecond) - t0)

              {:reply, {:ok, reply}, final_state, final_state.idle_timeout_ms}

            {:error, reason} ->
              conflict_diag =
                build_reason_conflict_diagnostics(
                  state.world_pid,
                  new_seq,
                  ext_dirty_regions,
                  Enum.map(visible_ext_edits, &elem(&1, 0)),
                  reason
                )

              conflict_state = %{
                refreshed_state
                | conflict_reason: reason,
                  last_conflict_diagnostics: conflict_diag
              }

              {:reply, {:error, {:external_conflict, reason}}, conflict_state,
               conflict_state.idle_timeout_ms}

            {:error, reason, failed_state} ->
              conflict_diag =
                build_reason_conflict_diagnostics(
                  state.world_pid,
                  new_seq,
                  ext_dirty_regions,
                  Enum.map(visible_ext_edits, &elem(&1, 0)),
                  reason
                )

              conflict_state =
                failed_state
                |> preserve_corrupted_conflict(reason)
                |> Map.put(:last_conflict_diagnostics, conflict_diag)

              {:reply, {:error, {:external_conflict, reason}}, conflict_state,
               conflict_state.idle_timeout_ms}
          end

        nil ->
          next_state = %{
            refreshed_state
            | revision: refreshed_state.revision + 1,
              conflict_reason: nil,
              last_conflict_diagnostics: nil
          }

          Logger.info(
            "cityplan_sandbox_refreshed sandbox_id=#{state.sandbox_id} mode=incremental old_source_seq=#{old_seq} source_seq=#{new_seq} ext_edits=#{length(visible_ext_edits)} dirty_regions=#{length(ext_dirty_regions)}"
          )

          reply =
            next_state
            |> build_summary(ext_dirty_regions)
            |> Map.put(:changed, true)
            |> Map.put(:old_source_seq, old_seq)
            |> Map.put(:elapsed_ms, System.monotonic_time(:millisecond) - t0)

          {:reply, {:ok, reply}, next_state, next_state.idle_timeout_ms}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}
    end
  end

  defp refresh_full_reinstall(
         state,
         new_parcel,
         new_cells,
         new_seq,
         new_fp,
         new_skins,
         new_extras,
         ext_coord_set,
         prefab_hit,
         old_seq,
         t0
       ) do
    next_rev = state.revision + 1
    install_key = "sandbox_refresh_v#{next_rev}_seq#{new_seq}_#{System.unique_integer([:positive])}"

    case World.parcel_install(state.world_pid, install_key, new_parcel, {0, 0, 0},
           return_post_state: true
         ) do
      {:error, {:post_install_export_failed_after_commit, _, _} = reason} ->
        corrupt_state = %{
          state
          | conflict_reason: {:sandbox_corrupted, :refresh_post_export_failed, reason}
        }

        {:reply, {:error, reason}, corrupt_state, corrupt_state.idle_timeout_ms}

      {:error, reason} ->
        {:reply, {:error, reason}, state, state.idle_timeout_ms}

      {:ok, install_receipt} ->
        # 一旦 new_parcel 已装入沙盒 World，后续任意清理步骤失败都必须置 sandbox_corrupted 锁，防止旧状态机继续发布半成品
        cleanup_result =
          with :ok <-
                 remove_published_own_instances(
                   state.world_pid,
                   state.published_own_live_roots,
                   Map.get(install_receipt, :instance_id_map, %{})
                 ),
               # 2. 仅排干与上次发布时水量与材质均完全一致（未被外部改量或相变为冰等）的己方旧河渠水体，同时淘汰已被外部改动的记录
               {own_drain_coords, remaining_pub_liquids} =
                 split_unmodified_published_liquids(
                   state.published_plan_liquid_units,
                   new_extras.liquid_units,
                   new_cells
                 ),
               :ok <- apply_liquid_modes(state.world_pid, Enum.map(own_drain_coords, &{&1, :drain})),
               # 3. 仅复原材质、归属、微格、皮肤、液量均未被外部改变的己方旧地形格回 pre-plan 基线（不误覆同材换主或皮肤编辑）
               drained_set = MapSet.new(own_drain_coords),
               restore_edits =
                 compute_safe_restore_edits(
                   state,
                   new_cells,
                   new_skins,
                   new_extras,
                   ext_coord_set,
                   drained_set
                 ),
               :ok <- apply_diff_edits(state.world_pid, restore_edits),
               # 4. SSOT：直接从清洗后的真实沙盒 World 导出 clean_parcel 构造 next_base_site，
               # 确保旧房身材质(46/23)、子实例占用与旧水体 100% 清除，编译基底与沙盒 World 严格同构。
               {:ok, clean_parcel} <- World.parcel_export(state.world_pid, state.box) do
            {:ok, clean_parcel, remaining_pub_liquids, drained_set}
          end

        case cleanup_result do
          {:error, err} ->
            corrupt_state = %{
              state
              | conflict_reason: {:sandbox_corrupted, :refresh_cleanup_failed, err}
            }

            {:reply, {:error, err}, corrupt_state, corrupt_state.idle_timeout_ms}

          {:ok, clean_parcel, remaining_pub_liquids, drained_set} ->
            # 外部基线水格以活世界 new_parcel 扣除本次排干的己方旧水为准，避免沙盒拆堤瞬间的瞬态溢流污染外部水归属与 base_site
            next_base_liquids =
              MapSet.difference(positive_liquid_coords(new_extras.liquid_units), drained_set)

            sanitized_clean_cells =
              Map.new(clean_parcel.cells, fn {coord, val} ->
                mat = case val do {m, _} -> m; m -> m end

                if mat == 21 and not MapSet.member?(next_base_liquids, coord),
                  do: {coord, 0},
                  else: {coord, val}
              end)

            next_base_site = Compiler.site_from_parcel(%{clean_parcel | cells: sanitized_clean_cells})

            refreshed_state = %{
              state
              | source_seq: new_seq,
                base_site: next_base_site,
                base_liquid_cells: next_base_liquids,
                live_ref_fingerprint: new_fp,
                live_ref_cells: new_cells,
                live_ref_skins: new_skins,
                live_ref_extras: new_extras,
                published_plan_liquid_units: remaining_pub_liquids,
                last_edits_map: %{},
                last_liquid_cells: MapSet.new(),
                last_planned_liquid_cells: MapSet.new(),
                last_prefabs_by_id: %{},
                conflict_reason: nil,
                last_conflict_diagnostics: nil
            }

            case {prefab_hit, state.last_plan} do
              {{:conflict, pl_id, hit_coords}, %CityPlan{}} ->
                # 即使外部修改连带改变了 macro_owners 或重复刷新，也绝不允许 auto_plinth 静默铲掉持久外部侵入实体
                reason = {:placement_conflict, pl_id, hit_coords}
                all_conflicts = detect_all_obstacle_conflicts(state.external_obstacles, state.last_required_footprints)
                conflict_hit_set = collect_conflict_hit_set(all_conflicts)

                merged_non_conflict =
                  ext_coord_set
                  |> MapSet.to_list()
                  |> Enum.reject(&MapSet.member?(conflict_hit_set, &1))
                  |> Enum.sort()
                  |> Enum.take(64)

                conflict_diag = %{
                  sandbox_seq: World.seq(state.world_pid),
                  source_seq: new_seq,
                  dirty_regions: all_box_regions(state.box),
                  merged_ext_cells: merged_non_conflict,
                  conflicts: all_conflicts
                }

                conflict_state = %{
                  refreshed_state
                  | conflict_reason: reason,
                    last_conflict_diagnostics: conflict_diag
                }

                {:reply, {:error, {:external_conflict, reason}}, conflict_state,
                 conflict_state.idle_timeout_ms}

              {_, %CityPlan{} = prev_plan} ->
                case do_apply_plan(refreshed_state, prev_plan) do
                  {:ok, apply_reply, final_state} ->
                    # 整装刷新内部曾短暂拆除旧堤岸，重建后回写仍在规划水域内的外部活水原量（仅水 21，不触固态冰 20），消除内部重装窗口瞬态漏水
                    preserve_base_water =
                      for c <- next_base_liquids,
                          MapSet.member?(final_state.last_planned_liquid_cells, c),
                          Map.get(new_cells, c, 0) == 21,
                          q = Map.get(new_extras.liquid_units, c, 0),
                          q > 0 do
                        {c, q}
                      end

                    if preserve_base_water != [] do
                      _ = apply_liquid_modes(state.world_pid, preserve_base_water)
                    end

                    Logger.info(
                      "cityplan_sandbox_refreshed sandbox_id=#{state.sandbox_id} mode=full old_source_seq=#{old_seq} source_seq=#{new_seq} rev=#{final_state.revision}"
                    )

                    reply =
                      apply_reply
                      |> Map.put(:sandbox_seq, World.seq(state.world_pid))
                      |> Map.put(:changed, true)
                      |> Map.put(:old_source_seq, old_seq)
                      |> Map.put(:dirty_regions, all_box_regions(state.box))
                      |> Map.put(:elapsed_ms, System.monotonic_time(:millisecond) - t0)

                    {:reply, {:ok, reply}, final_state, final_state.idle_timeout_ms}

                  {:error, reason} ->
                    conflict_diag =
                      build_reason_conflict_diagnostics(
                        state.world_pid,
                        new_seq,
                        all_box_regions(state.box),
                        MapSet.to_list(ext_coord_set),
                        reason
                      )

                    conflict_state = %{
                      refreshed_state
                      | conflict_reason: reason,
                        last_conflict_diagnostics: conflict_diag
                    }

                    {:reply, {:error, {:external_conflict, reason}}, conflict_state,
                     conflict_state.idle_timeout_ms}

                  {:error, reason, failed_state} ->
                    conflict_diag =
                      build_reason_conflict_diagnostics(
                        state.world_pid,
                        new_seq,
                        all_box_regions(state.box),
                        MapSet.to_list(ext_coord_set),
                        reason
                      )

                    conflict_state =
                      failed_state
                      |> preserve_corrupted_conflict(reason)
                      |> Map.put(:last_conflict_diagnostics, conflict_diag)

                    {:reply, {:error, {:external_conflict, reason}}, conflict_state,
                     conflict_state.idle_timeout_ms}
                end

              {_, nil} ->
                next_state = %{refreshed_state | revision: next_rev}

                reply =
                  next_state
                  |> build_summary(all_box_regions(state.box))
                  |> Map.put(:changed, true)
                  |> Map.put(:old_source_seq, old_seq)
                  |> Map.put(:elapsed_ms, System.monotonic_time(:millisecond) - t0)

                {:reply, {:ok, reply}, next_state, next_state.idle_timeout_ms}
            end
        end
    end
  end

  defp compute_external_cell_diff(old_cells, new_parcel_cells) do
    Enum.reduce(new_parcel_cells, {[], false}, fn {coord, {new_mat, new_skins}}, {acc, has_skin?} ->
      if Map.get(old_cells, coord, 0) != new_mat do
        {[{coord, new_mat} | acc], has_skin? or not Skins.trivial?(new_skins, new_mat)}
      else
        {acc, has_skin?}
      end
    end)
  end

  defp non_zero_skins(parcel_cells) do
    for {coord, {mat, skins}} <- parcel_cells, not Skins.trivial?(skins, mat), into: %{}, do: {coord, skins}
  end

  defp parcel_extras(parcel) do
    %{
      instances: Map.get(parcel, :instances, %{}),
      refined: Map.get(parcel, :refined, %{}),
      attachments: Map.get(parcel, :attachments, %{}),
      liquid_units: Map.get(parcel, :liquid_units, %{}),
      macro_owners: Map.get(parcel, :macro_owners, %{}),
      attachment_owners: Map.get(parcel, :attachment_owners, %{}),
      property_rows: Parcel.canonical_property_rows(Map.get(parcel, :property_rows, []))
    }
  end

  defp parcel_material_cells(parcel_cells) do
    Map.new(parcel_cells, fn
      {coord, {mat, _skins}} -> {coord, mat}
      {coord, mat} when is_integer(mat) -> {coord, mat}
    end)
  end

  defp remove_published_own_instances(world, own_live_ids, id_map) do
    if MapSet.size(own_live_ids) == 0 do
      :ok
    else
      do_remove_published_own_instances(world, own_live_ids, id_map)
    end
  end

  defp do_remove_published_own_instances(world, own_live_ids, id_map) do
    Enum.reduce_while(own_live_ids, :ok, fn live_id, :ok ->
      case Map.fetch(id_map, live_id) do
        {:ok, sb_id} ->
          case World.remove_prefab(world, sb_id) do
            {:ok, _} -> {:cont, :ok}
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, {:remove_own_published_failed, live_id, reason}}}
          end

        :error ->
          {:cont, :ok}
      end
    end)
  end

  defp preserve_corrupted_conflict(%{conflict_reason: {:sandbox_corrupted, _, _}} = failed_state, _reason),
    do: failed_state

  defp preserve_corrupted_conflict(failed_state, reason),
    do: %{failed_state | conflict_reason: reason}

  defp expand_live_subtrees(instances, root_ids) do
    if MapSet.size(root_ids) == 0 do
      root_ids
    else
      Enum.reduce(Map.keys(instances), root_ids, fn id, acc ->
        if ancestor_in?(instances, id, root_ids), do: MapSet.put(acc, id), else: acc
      end)
    end
  end

  defp ancestor_in?(instances, id, target_set) do
    cond do
      MapSet.member?(target_set, id) ->
        true

      true ->
        case Map.get(instances, id) do
          %{parent_id: {0, 0}} -> false
          %{parent_id: parent} when is_tuple(parent) -> ancestor_in?(instances, parent, target_set)
          _ -> false
        end
    end
  end

  defp split_unmodified_published_liquids(pub_liquid_units, new_liquid_units, new_cells) do
    Enum.reduce(pub_liquid_units, {[], %{}}, fn {coord, {pub_q, pub_mat}}, {drain_acc, keep_acc} ->
      if Map.get(new_liquid_units, coord) == pub_q and Map.get(new_cells, coord, 0) == pub_mat do
        {[coord | drain_acc], Map.put(keep_acc, coord, {pub_q, pub_mat})}
      else
        {drain_acc, keep_acc}
      end
    end)
  end

  defp positive_liquid_coords(liquid_units) when is_map(liquid_units) do
    for {coord, q} <- liquid_units, q > 0, into: MapSet.new(), do: coord
  end

  defp positive_liquid_coords(_), do: MapSet.new()

  defp compute_safe_restore_edits(state, new_cells, new_skins, new_extras, ext_coord_set, drained_set) do
    # P0-1 & P0-2：使用发布后真实落盘最终材质（published_plan_final_cells，含房身 46、渠水 21 等），
    # 避免拿清坑中间态 0 与清洗前 46/21 对比而跳过恢复原底土材质；同时用显式布尔函数避免 Elixir for nil 陷阱。
    pub_final =
      if map_size(state.published_plan_final_cells) > 0,
        do: state.published_plan_final_cells,
        else: state.published_plan_edits

    for {coord, pub_final_mat} <- pub_final,
        not MapSet.member?(ext_coord_set, coord),
        Map.get(new_cells, coord, 0) == pub_final_mat,
        unowned_or_own_instance?(new_extras.macro_owners, coord, state.published_own_live_instances),
        unowned_or_own_refined?(new_extras.refined, coord, state.published_own_live_instances),
        not Map.has_key?(new_extras.liquid_units, coord) or MapSet.member?(drained_set, coord),
        Map.get(new_skins, coord) == Map.get(state.live_ref_skins, coord),
        base_mat = Map.get(state.base_site.cells, coord, 0),
        base_mat != pub_final_mat or MapSet.member?(drained_set, coord) or
          owned_by_own_instance?(new_extras.macro_owners, coord, state.published_own_live_instances) or
          owned_refined_by_own_instance?(new_extras.refined, coord, state.published_own_live_instances) do
      {coord, base_mat}
    end
  end

  defp unowned_or_own_refined?(refined_map, coord, own_live_instances) do
    case Map.fetch(refined_map, coord) do
      :error -> true
      {:ok, slots} when map_size(slots) == 0 -> true
      {:ok, slots} -> Enum.all?(slots, fn {_idx, {_mat, owner}} -> MapSet.member?(own_live_instances, owner) end)
    end
  end

  defp owned_refined_by_own_instance?(refined_map, coord, own_live_instances) do
    case Map.fetch(refined_map, coord) do
      {:ok, slots} when map_size(slots) > 0 ->
        Enum.all?(slots, fn {_idx, {_mat, owner}} -> MapSet.member?(own_live_instances, owner) end)

      _ ->
        false
    end
  end

  defp owned_by_own_instance?(macro_owners, coord, own_live_instances) do
    case Map.fetch(macro_owners, coord) do
      {:ok, owner} -> MapSet.member?(own_live_instances, owner)
      :error -> false
    end
  end

  defp unowned_or_own_instance?(macro_owners, coord, own_live_instances) do
    case Map.fetch(macro_owners, coord) do
      :error -> true
      {:ok, owner} -> MapSet.member?(own_live_instances, owner)
    end
  end

  defp all_prefab_footprint_cells(prefabs_by_id) do
    Enum.reduce(prefabs_by_id, MapSet.new(), fn {_id, entry}, acc ->
      Enum.reduce(entry.footprint, acc, &MapSet.put(&2, &1))
    end)
  end

  defp update_external_obstacles(prev_obstacles, ext_diff, new_cells) do
    # 记录全地块内所有由外部写入的非空、非植被实格（不限于旧 required 足迹），
    # 确保即使把建筑移往新址 X 或把冲突房改为 optional，外部实格仍受完整保护（P0-3）。
    updated =
      Enum.reduce(ext_diff, prev_obstacles, fn {coord, mat}, acc ->
        if mat == 0 or Materials.natural_vegetation?(mat) do
          MapSet.delete(acc, coord)
        else
          MapSet.put(acc, coord)
        end
      end)

    # 双重校验：若之前登记的障碍在最新活世界中已变为空气或自然植被，立即清除
    Enum.reduce(updated, MapSet.new(), fn coord, acc ->
      mat = Map.get(new_cells, coord, 0)
      if mat == 0 or Materials.natural_vegetation?(mat), do: acc, else: MapSet.put(acc, coord)
    end)
  end

  defp collect_conflict_hit_set(all_conflicts) do
    Enum.reduce(all_conflicts, MapSet.new(), fn %{conflict_cells: cells}, acc ->
      Enum.reduce(cells, acc, &MapSet.put(&2, &1))
    end)
  end

  defp build_reason_conflict_diagnostics(world_pid, source_seq, dirty_regions, raw_ext_coords, reason) do
    conflicts =
      case reason do
        {:placement_conflict, pl_id, cells} when is_list(cells) ->
          [%{placement_id: pl_id, conflict_cells: cells}]

        _ ->
          []
      end

    hit_set = collect_conflict_hit_set(conflicts)

    merged =
      raw_ext_coords
      |> Enum.reject(&MapSet.member?(hit_set, &1))
      |> Enum.sort()
      |> Enum.take(64)

    %{
      sandbox_seq: World.seq(world_pid),
      source_seq: source_seq,
      dirty_regions: dirty_regions,
      merged_ext_cells: merged,
      conflicts: conflicts
    }
  end

  defp detect_obstacle_conflict(obstacles, required_footprints) do
    case detect_all_obstacle_conflicts(obstacles, required_footprints) do
      [] -> :ok
      [%{placement_id: pl_id, conflict_cells: hits} | _] -> {:conflict, pl_id, hits}
    end
  end

  defp detect_all_obstacle_conflicts(obstacles, required_footprints) do
    if MapSet.size(obstacles) == 0 or map_size(required_footprints) == 0 do
      []
    else
      required_footprints
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce([], fn {pl_id, coords}, acc ->
        hits =
          coords
          |> Enum.filter(&MapSet.member?(obstacles, &1))
          |> Enum.sort()

        if hits != [], do: [%{placement_id: pl_id, conflict_cells: hits} | acc], else: acc
      end)
      |> Enum.reverse()
    end
  end

  defp compute_placement_footprints(%CityPlan{bounds_macro_xyz: {{_, _by0, _}, {_, by1, _}}} = plan, catalog, mode) do
    for pl <- plan.placements,
        (mode == :required and pl.required) or (mode == :optional and not pl.required),
        {:ok, def_id} <- [Base.decode16(pl.prefab_id, case: :lower)],
        into: %{} do
      rec = %{
        definition_id: def_id,
        anchor_micro: pl.anchor_micro,
        orientation: pl.orientation_24
      }

      footprint = compute_prefab_footprint(catalog, rec)

      # 当地基策略会向下/向上切削（auto_plinth / cut_to_anchor）时，把每个足迹列 min_y 以上的净空切削包络一并纳入冲突检测，
      # 防止屋顶上方外部实体被自动基槽静默切空（P0-B / P0-3）。
      envelope =
        case Map.get(pl.plinth_policy || %{}, :kind) do
          kind when kind in ["auto_plinth", "cut_to_anchor"] ->
            bottom_by_xz =
              Enum.reduce(footprint, %{}, fn {x, y, z}, m ->
                Map.update(m, {x, z}, y, &min(&1, y))
              end)

            cut_cols =
              for {{x, z}, min_y} <- bottom_by_xz,
                  min_y <= by1 - 1,
                  y <- min_y..(by1 - 1) do
                {x, y, z}
              end

            Enum.uniq(footprint ++ cut_cols) |> Enum.sort()

          _ ->
            footprint
        end

      {pl.id, envelope}
    end
  end

  # optional 放置若命中外部非植被实体，编译前显式剔除并记入 skipped_optional，绝不让 auto_plinth 切削外部方块（P0-3）。
  defp filter_optional_blocked_by_obstacles(plan, catalog, obstacles) do
    if MapSet.size(obstacles) == 0 do
      {plan, []}
    else
      opt_footprints = compute_placement_footprints(plan, catalog, :optional)

      blocked_map =
        for {pl_id, coords} <- opt_footprints,
            hits = coords |> Enum.filter(&MapSet.member?(obstacles, &1)) |> Enum.sort(),
            hits != [],
            into: %{} do
          {pl_id, hits}
        end

      if map_size(blocked_map) == 0 do
        {plan, []}
      else
        kept = Enum.reject(plan.placements, &Map.has_key?(blocked_map, &1.id))

        skipped =
          blocked_map
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {pl_id, hits} -> %{id: pl_id, reason: {:external_obstacle, hits}} end)

        {%{plan | placements: kept}, skipped}
      end
    end
  end

  # ---- 增量 Diff 编译与提交核心 ----

  defp do_apply_plan(state, %CityPlan{} = plan) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, catalog} <- Author.load_referenced_geometries(state.world_pid, plan),
         req_footprints = compute_placement_footprints(plan, catalog, :required),
         :ok <- check_obstacle_conflict_for_apply(state.external_obstacles, req_footprints),
         {filtered_plan, obstacle_skipped} =
           filter_optional_blocked_by_obstacles(plan, catalog, state.external_obstacles),
         {:ok, compiled} <- Compiler.compile(filtered_plan, state.base_site, catalog),
         :ok <- check_edits_against_obstacles(compiled.edits, state.base_site.cells, state.external_obstacles),
         {:ok, diff_stats, next_edits_map, next_liquid_cells, next_prefabs_by_id} <-
           apply_incremental_diff(state, compiled, catalog) do
      next_rev = state.revision + 1
      elapsed_ms = System.monotonic_time(:millisecond) - t0
      all_skipped = obstacle_skipped ++ compiled.diagnostics.skipped_optional

      next_state = %{
        state
        | last_plan: plan,
          last_required_footprints: req_footprints,
          last_edits_map: next_edits_map,
          last_liquid_cells: next_liquid_cells,
          last_planned_liquid_cells: MapSet.new(Map.get(compiled, :liquid_cells, [])),
          last_prefabs_by_id: next_prefabs_by_id,
          last_summary: compiled.earthwork_summary,
          last_skipped_optional: all_skipped,
          conflict_reason: nil,
          last_conflict_diagnostics: nil,
          revision: next_rev
      }

      Logger.info(
        "cityplan_sandbox_applied sandbox_id=#{state.sandbox_id} rev=#{next_rev} diff_edits=#{diff_stats.diff_edits_count} liquid_cells=#{MapSet.size(next_liquid_cells)} removed_prefabs=#{diff_stats.removed_prefabs} added_prefabs=#{diff_stats.added_prefabs} dirty_regions=#{length(diff_stats.dirty_regions)} elapsed_ms=#{elapsed_ms}"
      )

      reply =
        next_state
        |> build_summary(diff_stats.dirty_regions)
        |> Map.merge(%{
          diff_edits_count: diff_stats.diff_edits_count,
          liquid_cells_count: MapSet.size(next_liquid_cells),
          removed_prefabs: diff_stats.removed_prefabs,
          added_prefabs: diff_stats.added_prefabs,
          elapsed_ms: elapsed_ms
        })

      {:ok, reply, next_state}
    end
  end

  defp check_obstacle_conflict_for_apply(obstacles, req_footprints) do
    case detect_obstacle_conflict(obstacles, req_footprints) do
      :ok -> :ok
      {:conflict, pl_id, hits} -> {:error, {:placement_conflict, pl_id, hits}}
    end
  end

  # 土方/路/墙等编译写入不得无提示切削或覆盖已登记的外部实格（R5 P0-3）
  defp check_edits_against_obstacles(edits, base_cells, obstacles) do
    if MapSet.size(obstacles) == 0 do
      :ok
    else
      hits =
        for {coord, new_mat} <- edits,
            MapSet.member?(obstacles, coord),
            new_mat != Map.get(base_cells, coord, 0) do
          coord
        end
        |> Enum.uniq()
        |> Enum.sort()

      if hits == [], do: :ok, else: {:error, {:placement_conflict, "earthwork", hits}}
    end
  end

  defp apply_incremental_diff(state, compiled, catalog) do
    world = state.world_pid
    base_cells = state.base_site.cells
    prev_edits = state.last_edits_map
    prev_liquids = state.last_liquid_cells
    prev_prefabs = state.last_prefabs_by_id

    next_edits_map = Map.new(compiled.edits)
    next_liquids = MapSet.new(Map.get(compiled, :liquid_cells, []))
    next_prefabs_by_id = Map.new(compiled.prefabs, &{&1.id, &1})

    # 1. 移除已删除或几何参数发生变化的旧 Prefab 实例，并记录其曾占用的宏格以防遗留空洞
    to_remove =
      Enum.filter(prev_prefabs, fn {pl_id, entry} ->
        case Map.fetch(next_prefabs_by_id, pl_id) do
          {:ok, next_rec} -> not same_placement?(entry.record, next_rec)
          :error -> true
        end
      end)

    # 仅排干已移除、或被新地形改为非空气实体覆盖的旧规划河渠水体；
    # 绝不排干或覆盖已存在于场地基线中的外部活世界水体（如外部改过半量的渠格，P0-2），从而完整保留外部与模拟液量。
    base_liquids = state.base_liquid_cells

    to_drain =
      prev_liquids
      |> Enum.filter(fn coord ->
        not MapSet.member?(base_liquids, coord) and
          (not MapSet.member?(next_liquids, coord) or
             Map.get(next_edits_map, coord, Map.get(base_cells, coord, 0)) != 0)
      end)

    to_drain_set = MapSet.new(to_drain)

    to_fill =
      next_liquids
      |> Enum.reject(fn coord ->
        MapSet.member?(base_liquids, coord) or
          (MapSet.member?(prev_liquids, coord) and not MapSet.member?(to_drain_set, coord))
      end)

    # 绝不用空气 0 抹掉基线已有外部水体格（即使降低河渠水位也不删外部半量水）；
    # 且仅认领本规划实际注水的格（剔除 base_liquids），防止下次发布把外部水记为己方水并在二次 full 重灌满（R5 P0-2）。
    next_edits_map =
      Enum.reduce(base_liquids, next_edits_map, fn coord, acc ->
        if Map.get(acc, coord) == 0, do: Map.delete(acc, coord), else: acc
      end)

    owned_next_liquids = MapSet.difference(next_liquids, base_liquids)

    # 仅排干不在 base_liquids 与 prev_liquids 内、却在本次真实 diff_edits 写入路径上的沙盒瞬态溢流水格
    planned_diff_coords =
      compute_cell_diff(prev_edits, next_edits_map, base_cells, MapSet.new())
      |> MapSet.new(&elem(&1, 0))

    # 先备份待排干与待灌注水格在沙盒 World 的当前真实水量（快照失败立即中止，不猜测满格）
    with {:ok, drain_prev_base, fill_prev_modes, live_sb_units} <-
           snapshot_liquid_rollback_modes(
             world,
             state.box,
             to_drain,
             to_fill,
             MapSet.size(base_liquids) > 0
           ),
         transient_spill =
           (for coord <- planned_diff_coords,
                not MapSet.member?(base_liquids, coord),
                not MapSet.member?(prev_liquids, coord),
                not MapSet.member?(to_drain_set, coord),
                q = Map.get(live_sb_units, coord, 0),
                q > 0 do
              {coord, q}
            end),
         all_to_drain = to_drain ++ Enum.map(transient_spill, &elem(&1, 0)),
         drain_prev_quantities = drain_prev_base ++ transient_spill,
         :ok <- apply_liquid_modes(world, Enum.map(all_to_drain, &{&1, :drain})),
         {:ok, removed_coords, kept_prefabs, actually_removed} <-
           remove_changed_prefabs_with_rollback(world, to_remove, prev_prefabs, drain_prev_quantities, state),
         # 2. 计算最小格 Diff：涵盖新编辑、取消编辑（自动复原 base_cells）以及移除 Prefab 露出的格
         diff_edits = compute_cell_diff(prev_edits, next_edits_map, base_cells, removed_coords),
         :ok <-
           apply_diff_edits_with_rollback(
             world,
             diff_edits,
             prev_edits,
             base_cells,
             kept_prefabs,
             actually_removed,
             drain_prev_quantities,
             state
           ),
         # 3. 灌注规划河渠有限水体（复用唯一 Liquids.commit_liquid 与边界剪枝唤醒）
         :ok <-
           apply_fill_liquids_with_rollback(
             world,
             to_fill,
             diff_edits,
             prev_edits,
             base_cells,
             kept_prefabs,
             actually_removed,
             drain_prev_quantities,
             state
           ),
         # 4. 放置新增或移动后的 Prefab 实例（若中途失败则精确回滚本轮变更并更新重放实例的新 birth_seq）
         to_add =
           Enum.reject(compiled.prefabs, fn rec ->
             Map.has_key?(kept_prefabs, rec.id)
           end),
         {:ok, added_coords, final_prefabs} <-
           place_new_prefabs_with_rollback(
             world,
             to_add,
             kept_prefabs,
             actually_removed,
             diff_edits,
             prev_edits,
             base_cells,
             drain_prev_quantities,
             fill_prev_modes,
             catalog,
             state
           ) do
      dirty_coords =
        Enum.map(diff_edits, &elem(&1, 0)) ++
          all_to_drain ++ to_fill ++ MapSet.to_list(removed_coords) ++ added_coords

      dirty_regions = coords_to_dirty_regions(dirty_coords)

      stats = %{
        diff_edits_count: length(diff_edits),
        removed_prefabs: length(to_remove),
        added_prefabs: length(to_add),
        dirty_regions: dirty_regions
      }

      {:ok, stats, next_edits_map, owned_next_liquids, final_prefabs}
    end
  end

  defp snapshot_liquid_rollback_modes(_world, _box, [], [], false), do: {:ok, [], [], %{}}

  defp snapshot_liquid_rollback_modes(world, box, to_drain, to_fill, _check_live?) do
    case World.parcel_export(world, box) do
      {:ok, parcel} ->
        units = Map.get(parcel, :liquid_units, %{})

        drain_prev =
          for c <- to_drain, q = Map.get(units, c, 0), q > 0 do
            {c, q}
          end

        fill_prev =
          Enum.map(to_fill, fn c ->
            case Map.get(units, c, 0) do
              q when q > 0 -> {c, q}
              _ -> {c, :drain}
            end
          end)

        {:ok, drain_prev, fill_prev, units}

      {:error, reason} ->
        {:error, {:liquid_snapshot_failed, reason}}
    end
  end

  defp remove_changed_prefabs_with_rollback(world, to_remove, prev_prefabs, drain_prev_quantities, state) do
    Enum.reduce_while(to_remove, {:ok, MapSet.new(), prev_prefabs, []}, fn {pl_id, entry},
                                                                           {:ok, coords_acc, map_acc, removed_acc} ->
      case World.remove_prefab(world, entry.instance_id) do
        {:ok, _} ->
          next_coords = Enum.reduce(entry.footprint, coords_acc, &MapSet.put(&2, &1))
          {:cont, {:ok, next_coords, Map.delete(map_acc, pl_id), [{pl_id, entry} | removed_acc]}}

        :ok ->
          next_coords = Enum.reduce(entry.footprint, coords_acc, &MapSet.put(&2, &1))
          {:cont, {:ok, next_coords, Map.delete(map_acc, pl_id), [{pl_id, entry} | removed_acc]}}

        {:error, reason} ->
          err_state =
            rollback_to_safe_state(
              state,
              {:remove_prefab_failed, pl_id, reason},
              world,
              [],
              map_acc,
              removed_acc,
              [],
              state.last_edits_map,
              state.base_site.cells,
              drain_prev_quantities,
              []
            )

          {:halt, {:error, {:remove_prefab_failed, pl_id, reason}, err_state}}
      end
    end)
  end

  defp apply_diff_edits_with_rollback(
         world,
         diff_edits,
         prev_edits,
         base_cells,
         kept_prefabs,
         actually_removed,
         drain_prev_quantities,
         state
       ) do
    case apply_diff_edits(world, diff_edits) do
      :ok ->
        :ok

      {:error, reason} ->
        err_state =
          rollback_to_safe_state(
            state,
            reason,
            world,
            [],
            kept_prefabs,
            actually_removed,
            [],
            prev_edits,
            base_cells,
            drain_prev_quantities,
            []
          )

        {:error, reason, err_state}
    end
  end

  defp apply_fill_liquids_with_rollback(
         world,
         to_fill,
         diff_edits,
         prev_edits,
         base_cells,
         kept_prefabs,
         actually_removed,
         drain_prev_quantities,
         state
       ) do
    case apply_liquid_modes(world, Enum.map(to_fill, &{&1, :fill})) do
      :ok ->
        :ok

      {:error, reason} ->
        err_state =
          rollback_to_safe_state(
            state,
            reason,
            world,
            [],
            kept_prefabs,
            actually_removed,
            diff_edits,
            prev_edits,
            base_cells,
            drain_prev_quantities,
            []
          )

        {:error, reason, err_state}
    end
  end

  defp apply_liquid_modes(_world, []), do: :ok

  defp apply_liquid_modes(world, cell_modes) do
    case World.apply_liquid_cells(world, cell_modes, 21) do
      {:ok, _seq} -> :ok
      {:error, _} = err -> err
    end
  end

  defp place_new_prefabs_with_rollback(
         world,
         to_add,
         kept_prefabs,
         actually_removed,
         diff_edits,
         prev_edits,
         base_cells,
         drain_prev_quantities,
         to_fill,
         catalog,
         state
       ) do
    Enum.reduce_while(to_add, {:ok, [], kept_prefabs, []}, fn rec, {:ok, coords_acc, map_acc, placed_acc} ->
      case World.place_prefab(world, rec.definition_id, rec.anchor_micro, rec.orientation) do
        {:ok, birth_seq} ->
          footprint = compute_prefab_footprint(catalog, rec)
          entry = %{instance_id: {birth_seq, 0}, record: rec, footprint: footprint}
          {:cont, {:ok, footprint ++ coords_acc, Map.put(map_acc, rec.id, entry), [entry | placed_acc]}}

        {:error, reason} ->
          err_state =
            rollback_to_safe_state(
              state,
              {:place_prefab_failed, rec.id, reason},
              world,
              placed_acc,
              kept_prefabs,
              actually_removed,
              diff_edits,
              prev_edits,
              base_cells,
              drain_prev_quantities,
              to_fill
            )

          {:halt, {:error, {:place_prefab_failed, rec.id, reason}, err_state}}
      end
    end)
    |> case do
      {:ok, coords_acc, map_acc, _placed} -> {:ok, coords_acc, map_acc}
      {:error, _, _} = err -> err
    end
  end

  # 中途失败时把沙盒 World 精确回滚到上一笔完好状态并回写重放实例的新 birth_seq；
  # 只要任意一步回滚失败，立即置 conflict_reason={:sandbox_corrupted, ...} 阻断发布，严禁交付半成品。
  defp rollback_to_safe_state(
         state,
         origin_reason,
         world,
         placed_entries,
         kept_prefabs,
         removed_entries,
         diff_edits,
         prev_edits,
         base_cells,
         drain_prev_quantities,
         fill_prev_modes
       ) do
    revert_edits =
      Enum.map(diff_edits, fn {coord, _new_mat} ->
        {coord, Map.get(prev_edits, coord, Map.get(base_cells, coord, 0))}
      end)

    with :ok <- remove_placed_entries(world, placed_entries),
         :ok <- apply_liquid_modes(world, fill_prev_modes),
         :ok <- apply_diff_edits(world, revert_edits),
         :ok <- apply_liquid_modes(world, drain_prev_quantities),
         {:ok, restored_prefabs} <- restore_removed_entries(world, removed_entries, kept_prefabs) do
      %{state | last_prefabs_by_id: restored_prefabs}
    else
      {:error, rollback_err} ->
        Logger.error(
          "cityplan_sandbox_rollback_failed sandbox_id=#{state.sandbox_id} origin=#{inspect(origin_reason)} rollback=#{inspect(rollback_err)}"
        )

        %{state | conflict_reason: {:sandbox_corrupted, origin_reason, rollback_err}}
    end
  end

  defp remove_placed_entries(world, placed_entries) do
    Enum.reduce_while(placed_entries, :ok, fn entry, :ok ->
      case World.remove_prefab(world, entry.instance_id) do
        {:ok, _} -> {:cont, :ok}
        :ok -> {:cont, :ok}
        {:error, err} -> {:halt, {:error, {:rollback_remove_failed, entry.instance_id, err}}}
      end
    end)
  end

  defp restore_removed_entries(world, removed_entries, kept_prefabs) do
    Enum.reduce_while(removed_entries, {:ok, kept_prefabs}, fn {pl_id, entry}, {:ok, map_acc} ->
      rec = entry.record

      case World.place_prefab(world, rec.definition_id, rec.anchor_micro, rec.orientation) do
        {:ok, new_birth_seq} ->
          restored = %{entry | instance_id: {new_birth_seq, 0}}
          {:cont, {:ok, Map.put(map_acc, pl_id, restored)}}

        {:error, err} ->
          {:halt, {:error, {:rollback_restore_prefab_failed, pl_id, err}}}
      end
    end)
  end

  defp compute_cell_diff(prev_edits, next_edits, base_cells, removed_coords) do
    candidate_coords =
      Map.keys(prev_edits)
      |> Kernel.++(Map.keys(next_edits))
      |> Kernel.++(MapSet.to_list(removed_coords))
      |> Enum.uniq()
      |> Enum.sort()

    Enum.reduce(candidate_coords, [], fn coord, acc ->
      base_mat = Map.get(base_cells, coord, 0)
      prev_mat = Map.get(prev_edits, coord, base_mat)
      target_mat = Map.get(next_edits, coord, base_mat)
      touched_by_remove? = MapSet.member?(removed_coords, coord)

      if target_mat != prev_mat or (touched_by_remove? and target_mat != 0) do
        [{coord, target_mat} | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp apply_diff_edits(_world, []), do: :ok

  defp apply_diff_edits(world, diff_edits) do
    case World.apply_edits(world, diff_edits) do
      {:ok, _seq} -> :ok
      {:error, _} = err -> err
    end
  end

  defp compute_prefab_footprint(catalog, rec) do
    case Map.fetch(catalog, rec.definition_id) do
      {:ok, compiled_def} ->
        macros =
          Prefab.macro_footprint(compiled_def, rec.anchor_micro, rec.orientation)
          |> Enum.map(&elem(&1, 0))

        micro_macros =
          Prefab.footprint(compiled_def, rec.anchor_micro, rec.orientation)
          |> Enum.map(fn {micro, _} -> elem(Prefab.macro_slot(micro), 0) end)

        Enum.uniq(macros ++ micro_macros)

      :error ->
        []
    end
  end

  defp same_placement?(a, b) do
    a.definition_id == b.definition_id and
      a.anchor_micro == b.anchor_micro and
      a.orientation == b.orientation
  end

  # ---- 辅助函数 ----

  defp validate_box(nil), do: {:error, :missing_box_or_plan}

  defp validate_box({{x0, y0, z0}, {x1, y1, z1}})
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and
              is_integer(x1) and is_integer(y1) and is_integer(z1) and
              x0 < x1 and y0 < y1 and z0 < z1 do
    dx = x1 - x0
    dy = y1 - y0
    dz = z1 - z0

    if dx <= @max_box_axis_m and dy <= @max_box_axis_m and dz <= @max_box_axis_m and
         dx * dy * dz <= @max_box_volume do
      :ok
    else
      {:error, :box_too_large}
    end
  end

  defp validate_box(_), do: {:error, :invalid_box}

  defp resolve_sandbox_id(nil, plan),
    do: {:ok, generate_sandbox_id(if(plan, do: plan.plan_id, else: "site"))}

  defp resolve_sandbox_id(id, _plan) when is_binary(id) do
    if Regex.match?(@valid_sandbox_id_regex, id) do
      {:ok, id}
    else
      {:error, :invalid_sandbox_id}
    end
  end

  defp resolve_sandbox_id(_, _plan), do: {:error, :invalid_sandbox_id}

  defp check_sandbox_quota(sandbox_id) do
    if lookup_pid(sandbox_id) != nil do
      :ok
    else
      max_count = Application.get_env(:voxel_region, :max_city_plan_sandboxes, @default_max_sandboxes)

      active_count =
        if Process.whereis(@supervisor) do
          DynamicSupervisor.count_children(@supervisor).active
        else
          0
        end

      if active_count < max_count do
        :ok
      else
        {:error, :sandbox_quota_exceeded}
      end
    end
  end

  defp build_sandbox_world_opts(sandbox_root, explicit_opts) when is_list(explicit_opts) do
    {seed_root, rest} = Keyword.pop(explicit_opts, :seed_root)
    symlink_baselines(seed_root, sandbox_root)

    opts =
      rest
      |> Keyword.put(:root, sandbox_root)
      |> Keyword.put_new(:log, VoxelRegion.OverlayLog.Ephemeral)
      |> Keyword.put_new(:edit_bounds, {{-1024, -512, -1024}, {1024, 512, 1024}})

    {:ok, opts}
  end

  defp build_sandbox_world_opts(sandbox_root, nil) do
    case Application.get_env(:voxel_region, :sandbox_world_opts) do
      env_opts when is_list(env_opts) and env_opts != [] ->
        build_sandbox_world_opts(sandbox_root, env_opts)

      _ ->
        build_default_sandbox_world_opts(sandbox_root)
    end
  end

  defp build_default_sandbox_world_opts(sandbox_root) do
    live_root = Application.get_env(:voxel_region, :root)
    symlink_baselines(live_root, sandbox_root)

    base_opts = [
      root: sandbox_root,
      log: VoxelRegion.OverlayLog.Ephemeral,
      gm_tools: true,
      edit_bounds: {{-1024, -512, -1024}, {1024, 512, 1024}}
    ]

    source_opts =
      case Application.get_env(:voxel_region, :sekai_atlas_dir) do
        atlas_dir when is_binary(atlas_dir) and atlas_dir != "" ->
          :ok = VoxelRegion.SekaiAtlas.ensure_tables()
          :ok = VoxelRegion.SekaiStore.ensure_tables()

          [source: VoxelRegion.SekaiStore, atlas_dir: atlas_dir] ++
            case Application.get_env(:voxel_region, :sekai_extent) do
              ext when is_integer(ext) and ext > 0 -> [extent: ext]
              _ -> []
            end

        _ ->
          manifest_path = Application.get_env(:voxel_region, :manifest_path)

          if is_binary(manifest_path) and manifest_path != "" do
            :ok = VoxelRegion.GeneratedStore.ensure_tables()
            [source: VoxelRegion.GeneratedStore, manifest_path: manifest_path, bake_min_level: 3]
          else
            nil
          end
      end

    if is_nil(source_opts) do
      {:error, :missing_voxel_region_source_config}
    else
      {:ok, base_opts ++ source_opts}
    end
  end

  defp symlink_baselines(live_root, sandbox_root)
       when is_binary(live_root) and live_root != "" do
    if File.dir?(live_root) do
      for entry <- File.ls!(live_root),
          entry_dir = Path.join(live_root, entry),
          File.dir?(entry_dir) do
        for sub <- ["baseline", "prefabs", "L0", "L1", "L2", "L3", "L4", "L5"] do
          src = Path.join(entry_dir, sub)

          if File.dir?(src) do
            dst_parent = Path.join(sandbox_root, entry)
            File.mkdir_p!(dst_parent)
            dst_link = Path.join(dst_parent, sub)
            unless File.exists?(dst_link), do: File.ln_s!(src, dst_link)
          end
        end
      end
    end

    :ok
  end

  defp symlink_baselines(_, _), do: :ok

  defp box_to_tile_box({{x0, y0, z0}, {x1, y1, z1}}) do
    lo =
      {Integer.floor_div(x0, @region_size_m), Integer.floor_div(y0, @region_size_m),
       Integer.floor_div(z0, @region_size_m)}

    hi =
      {Integer.floor_div(x1 - 1, @region_size_m) + 1,
       Integer.floor_div(y1 - 1, @region_size_m) + 1,
       Integer.floor_div(z1 - 1, @region_size_m) + 1}

    {lo, hi}
  end

  defp coords_to_dirty_regions(coords) do
    # 连带把落在 64³ 边界（mod 64 == 0 或 63）的邻接 L0 region 纳入（66³ payload 的 1 格 ring 依赖相邻区）
    l0 =
      coords
      |> Enum.flat_map(fn {x, y, z} ->
        rx = Integer.floor_div(x, @region_size_m)
        ry = Integer.floor_div(y, @region_size_m)
        rz = Integer.floor_div(z, @region_size_m)
        lx = x - rx * @region_size_m
        ly = y - ry * @region_size_m
        lz = z - rz * @region_size_m

        rxs = axis_neighbors(rx, lx)
        rys = axis_neighbors(ry, ly)
        rzs = axis_neighbors(rz, lz)

        for ax <- rxs, ay <- rys, az <- rzs, do: {0, {ax, ay, az}}
      end)
      |> Enum.uniq()

    promote_coarse_regions(l0)
  end

  defp promote_coarse_regions(regions) do
    coarse =
      for {0, {rx, ry, rz}} <- regions, level <- [1, 2] do
        shift = Bitwise.bsl(1, level)

        {level,
         {Integer.floor_div(rx, shift), Integer.floor_div(ry, shift),
          Integer.floor_div(rz, shift)}}
      end

    Enum.uniq(regions ++ coarse) |> Enum.sort()
  end

  defp txns_to_dirty_regions(txns) do
    raw =
      Enum.flat_map(txns, fn txn ->
        entries = Map.get(txn, :entries, [])
        coarse = Map.get(txn, :coarse, [])
        liquid_units = Map.get(txn, :liquid_units, %{})

        entry_keys =
          Enum.flat_map(entries, fn
            %{payload: bytes} ->
              case Codec.decode_payload_header(bytes) do
                {:ok, %{level: lvl, region: {rx, ry, rz}}} ->
                  for dx <- -1..1, dy <- -1..1, dz <- -1..1, do: {lvl, {rx + dx, ry + dy, rz + dz}}

                _ ->
                  []
              end

            %{structure: _, level: lvl, cell: cell} ->
              LogProjection.region_keys([{lvl, cell}])

            %{coord: cell} ->
              LogProjection.region_keys([{0, cell}])

            _ ->
              []
          end)

        coarse_keys =
          coarse
          |> Enum.map(&{&1.level, &1.cell})
          |> LogProjection.region_keys()

        liquid_keys =
          liquid_units
          |> Map.keys()
          |> Enum.map(&{0, &1})
          |> LogProjection.region_keys()

        entry_keys ++ coarse_keys ++ liquid_keys
      end)

    raw
    |> Enum.filter(fn {lvl, _} -> lvl in 0..2 end)
    |> promote_coarse_regions()
  end

  defp maybe_probe_telemetry(_state, _seq, nil), do: nil

  defp maybe_probe_telemetry(state, _current_seq, {{px0, py0, pz0}, {px1, py1, pz1}}) do
    {{bx0, by0, bz0}, {bx1, by1, bz1}} = state.box
    x0 = max(bx0, px0)
    y0 = max(by0, py0)
    z0 = max(bz0, pz0)
    x1 = min(bx1, px1)
    y1 = min(by1, py1)
    z1 = min(bz1, pz1)
    vol = max(0, x1 - x0) * max(0, y1 - y0) * max(0, z1 - z0)

    if vol <= 0 or vol > 65_536 do
      nil
    else
      probe_box = {{x0, y0, z0}, {x1, y1, z1}}

      case World.parcel_export(state.world_pid, probe_box) do
        {:ok, parcel} ->
          parcel_cells = Map.get(parcel, :cells, %{})
          liquid_units = Map.get(parcel, :liquid_units, %{})

          # 仅统计真实水体格（材质 ID 21），并排除原本就在场地基线内的既有外部水体不误报为溢出
          {wet_cells, total_units, min_wy, max_wy, overflow_cells} =
            Enum.reduce(liquid_units, {0, 0, nil, nil, 0}, fn {{_x, y, _z} = coord, q},
                                                              {wc, tu, mn, mx, ov} ->
              mat =
                case Map.get(parcel_cells, coord) do
                  {m, _} -> m
                  m when is_integer(m) -> m
                  _ -> 0
                end

              if q > 0 and mat == 21 do
                ov2 =
                  if MapSet.member?(state.last_liquid_cells, coord) or
                       MapSet.member?(state.base_liquid_cells, coord),
                     do: ov,
                     else: ov + 1

                {wc + 1, tu + q, if(mn == nil, do: y, else: min(mn, y)),
                 if(mx == nil, do: y, else: max(mx, y)), ov2}
              else
                {wc, tu, mn, mx, ov}
              end
            end)

          planned_in_box =
            Enum.count(state.last_planned_liquid_cells, fn {x, y, z} ->
              x >= x0 and x < x1 and y >= y0 and y < y1 and z >= z0 and z < z1
            end)

          # voxim_materials.json: 23 = glowstone（荧光石静态发光，51 为 gilded_stone）；与权威属性行严格分列
          luminous_cells =
            Enum.count(parcel_cells, fn
              {_coord, {23, _}} -> true
              {_coord, 23} -> true
              _ -> false
            end)

          %{
            observed_at_seq: Map.get(parcel, :seq, 0),
            probe_box: probe_box,
            wet_cells: wet_cells,
            total_liquid_units: total_units,
            min_water_y: min_wy,
            max_water_y: max_wy,
            planned_water_cells: planned_in_box,
            overflow_cells: overflow_cells,
            property_rows_count: length(Map.get(parcel, :property_rows, [])),
            luminous_material_cells: luminous_cells
          }

        {:error, _} ->
          nil
      end
    end
  end

  defp axis_neighbors(r, 0), do: [r - 1, r]
  defp axis_neighbors(r, 63), do: [r, r + 1]
  defp axis_neighbors(r, _), do: [r]

  defp all_box_regions({{x0, y0, z0}, {x1, y1, z1}}) do
    # 计入 64³ 边界 1 格邻环（ring）以与 coords_to_dirty_regions 对齐（P1-2）
    rx0 = Integer.floor_div(x0 - 1, @region_size_m)
    ry0 = Integer.floor_div(y0 - 1, @region_size_m)
    rz0 = Integer.floor_div(z0 - 1, @region_size_m)
    rx1 = Integer.floor_div(max(x0, x1), @region_size_m)
    ry1 = Integer.floor_div(max(y0, y1), @region_size_m)
    rz1 = Integer.floor_div(max(z0, z1), @region_size_m)

    l0 =
      for rx <- rx0..rx1, ry <- ry0..ry1, rz <- rz0..rz1 do
        {0, {rx, ry, rz}}
      end

    promote_coarse_regions(l0)
  end

  defp build_summary(state, dirty_regions) do
    %{
      sandbox_id: state.sandbox_id,
      session_nonce: state.session_nonce,
      world_id: state.world_id,
      source_seq: state.source_seq,
      sandbox_seq: World.seq(state.world_pid),
      revision: state.revision,
      bounds_macro_xyz: state.box,
      edits_count: map_size(state.last_edits_map),
      liquid_cells_count: MapSet.size(state.last_liquid_cells),
      prefabs_count: map_size(state.last_prefabs_by_id),
      conflict: state.conflict_reason != nil,
      corrupted: match?({:sandbox_corrupted, _, _}, state.conflict_reason),
      earthwork_summary: state.last_summary,
      skipped_optional: state.last_skipped_optional,
      dirty_regions: dirty_regions
    }
  end

  defp cleanup_resources(world_id, sandbox_root) do
    _ = WorldRegistry.stop_world(world_id)
    _ = File.rm_rf(sandbox_root)
    :ok
  end

  defp generate_sandbox_id(prefix) do
    clean =
      prefix
      |> to_string()
      |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")
      |> String.slice(0, 20)

    token = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)
    "#{clean}_#{token}"
  end
end
