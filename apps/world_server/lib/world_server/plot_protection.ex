defmodule WorldServer.PlotProtection do
  @moduledoc """
  全局系统功能（Sov-5）：主权变更心血保护编排器（冻结宽限期 + Parcel `VXPL` 安全撤离 + 续租解冻 + 到期自动封存）。

  架构边界（系统正交）：
  - `WorldServer.SovereigntyHub` 在主权核心失效或易手时仅回调 `handle_sovereignty_lost/5`，不直接操作体素世界；
  - 本模块按 `WorldServer.Sovereignty.zone_boxes/3` 定位受影响的 32 m 行政格，调用 `VoxelRegion.World.freeze_protection_regions/3`
    将区内玩家/公会地块切入 `:frozen_grace`（绝不冻结中立公共行会飞地 `{:order, _}` 与系统保留区 `:reserved`），并将宽限期持久化到 `DataService.PlotVaults`；
  - 撤离与到期自动封存复用同一条“先导包入库、后清场释放”崩溃安全管线：
    `World.inspect_frozen_box` → `World.parcel_export` → `VoxelRegion.ParcelCodec.encode` → `PlotVaults.store_vault` → `World.release_frozen_region` → `PlotVaults.mark_grace_resolved`。
  """
  use GenServer
  require Logger

  alias DataService.PlotVaults
  alias MmoContracts.OrgPermissions
  alias VoxelRegion.{ParcelCodec, World}
  alias VoxelRegion.World.Parcel
  alias WorldServer.Sovereignty

  @default_grace_seconds 7 * 86_400
  @default_tick_ms 60_000

  defstruct sovereignty_server: Sovereignty,
            world_resolver: nil,
            grace_period_seconds: @default_grace_seconds,
            tick_interval_ms: @default_tick_ms

  @doc "启动主权变更心血保护服务。"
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

  @doc """
  响应主权失效或易手事件：冻结指定行政分区内全部活跃的玩家/公会保护区并登记宽限截止时间。
  """
  @spec handle_sovereignty_lost(
          GenServer.server(),
          String.t(),
          pos_integer(),
          pos_integer() | nil,
          atom() | String.t(),
          keyword()
        ) :: {:ok, [map()]} | {:error, term()}
  def handle_sovereignty_lost(
        server \\ __MODULE__,
        world_id,
        zone_id,
        prev_sovereign_id,
        reason,
        opts \\ []
      ) do
    GenServer.call(
      server,
      {:sovereignty_lost, world_id, zone_id, prev_sovereign_id, reason, opts},
      300_000
    )
  end

  @doc """
  原地块持有者主动触发 Parcel（`VXPL`）打包撤离：校验身份权限 → 导出并持久化安全寄存包 → 还原基线并释放保护区。
  """
  @spec evacuate_plot(GenServer.server(), pos_integer(), map()) ::
          {:ok, map()} | {:error, term()}
  def evacuate_plot(server \\ __MODULE__, grace_record_id, actor)
      when is_integer(grace_record_id) and grace_record_id > 0 and is_map(actor) do
    GenServer.call(server, {:evacuate_plot, grace_record_id, actor}, 300_000)
  end

  @doc "按主权服务配置解析目标世界，供未携带会话引用的单位格操作使用。"
  def resolve_world(server \\ __MODULE__, world_id) do
    GenServer.call(server, {:resolve_world, world_id})
  end

  @doc "将未取出的建筑包重摆到持有人合法地块，省略高度时沿用原盒底。"
  def restore_vault(server \\ __MODULE__, vault_id, actor, target_origin, opts \\ []) do
    GenServer.call(server, {:restore_vault, vault_id, actor, target_origin, opts}, 300_000)
  end

  @doc "新主权方（或运维审批）在宽限期内为冻结地块办理续租解冻，恢复为 `:active`。"
  @spec renew_lease(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def renew_lease(server \\ __MODULE__, grace_record_id)
      when is_integer(grace_record_id) and grace_record_id > 0 do
    GenServer.call(server, {:renew_lease, grace_record_id}, 300_000)
  end

  @doc "按指定 UTC 时间推进到期宽限扫描：所有超期未处理的冻结地块自动打包入库并释放土地。"
  @spec tick(GenServer.server(), DateTime.t()) :: :ok
  def tick(server \\ __MODULE__, %DateTime{} = now_utc \\ DateTime.utc_now()) do
    GenServer.call(server, {:tick, now_utc}, 300_000)
  end

  @impl true
  def init(opts) do
    tick_ms = Keyword.get(opts, :tick_interval_ms, @default_tick_ms)

    state = %__MODULE__{
      sovereignty_server: Keyword.get(opts, :sovereignty_server, Sovereignty),
      world_resolver: Keyword.get(opts, :world_resolver, &default_world_resolver/1),
      grace_period_seconds: Keyword.get(opts, :grace_period_seconds, @default_grace_seconds),
      tick_interval_ms: tick_ms
    }

    schedule_tick(tick_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:auto_tick, state) do
    if Process.whereis(DataService.Repo), do: _ = run_expiry_scan(state, DateTime.utc_now())
    schedule_tick(state.tick_interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_call(
        {:sovereignty_lost, world_id, zone_id, prev_sovereign_id, reason, opts},
        _from,
        state
      ) do
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())
    grace = if reason == :core_destroyed, do: 72 * 3600, else: state.grace_period_seconds
    expires_at = DateTime.add(now_utc, grace, :second)
    boxes = Sovereignty.zone_boxes(state.sovereignty_server, world_id, zone_id)

    reply =
      with {:ok, world_ref} <- state.world_resolver.(world_id),
           {:ok, %{frozen_regions: frozen}} <-
             World.freeze_protection_regions(world_ref, boxes,
               grace_expires_at: expires_at,
               recover: Keyword.get(opts, :recover, false),
               freeze_through_seq: opts[:freeze_through_seq],
               reason: reason
             ) do
        records =
          Enum.map(frozen, fn entry ->
            {:ok, rec} =
              PlotVaults.record_frozen_plot(%{
                world_id: world_id,
                zone_id: zone_id,
                region_id: entry.region_id,
                holder: entry.holder,
                min: entry.min,
                max: entry.max,
                grace_expires_at: expires_at,
                reason: reason
              })

            rec
          end)

        Logger.info(
          "plot_protection_zone_frozen world_id=#{world_id} zone_id=#{zone_id} prev_sovereign=#{inspect(prev_sovereign_id)} reason=#{reason} frozen_count=#{length(records)} grace_expires_at=#{DateTime.to_iso8601(expires_at)}"
        )

        {:ok, records}
      end

    {:reply, reply, state}
  end

  def handle_call({:evacuate_plot, grace_record_id, actor}, _from, state) do
    reply =
      with %{} = record <-
             PlotVaults.get_grace_record(grace_record_id) || {:error, :grace_record_not_found},
           true <- record.status == :frozen || {:error, :grace_record_not_frozen},
           :ok <- authorize_plot_owner(record.holder, actor) do
        evacuate_and_release(state, record, "owner_evacuated", :evacuated)
      end

    {:reply, reply, state}
  end

  def handle_call({:resolve_world, world_id}, _from, state) do
    {:reply, state.world_resolver.(world_id), state}
  end

  def handle_call({:restore_vault, id, actor, origin, opts}, _from, state) do
    result = restore(state, id, actor, origin, opts)

    case result do
      {:ok, receipt} ->
        Logger.info(
          "plot_vault_restored vault_id=#{id} seq=#{receipt.seq} box=#{inspect(receipt.box)}"
        )

      {:error, reason} ->
        Logger.warning(
          "plot_vault_restore_failed vault_id=#{id} origin=#{inspect(origin)} reason=#{inspect(reason)}"
        )
    end

    {:reply, result, state}
  end

  def handle_call({:renew_lease, grace_record_id}, _from, state) do
    reply =
      with %{} = record <-
             PlotVaults.get_grace_record(grace_record_id) || {:error, :grace_record_not_found},
           true <- record.status == :frozen || {:error, :grace_record_not_frozen},
           {:ok, world_ref} <- state.world_resolver.(record.world_id),
           {:ok, result} <- World.unfreeze_protection_region(world_ref, record.region_id) do
        :ok = PlotVaults.mark_grace_resolved(record.id, :renewed, nil)

        Logger.info(
          "plot_protection_lease_renewed world_id=#{record.world_id} grace_id=#{record.id} region_id=#{inspect(record.region_id)} holder=#{inspect(record.holder)}"
        )

        {:ok, Map.put(result, :grace_record_id, record.id)}
      end

    {:reply, reply, state}
  end

  def handle_call({:tick, now_utc}, _from, state) do
    _ = run_expiry_scan(state, now_utc)
    {:reply, :ok, state}
  end

  defp restore(state, id, actor, origin, opts) do
    with true <-
           (is_integer(id) and id in 1..9_223_372_036_854_775_807) || {:error, :vault_not_found},
         %{} = vault <- PlotVaults.get_vault(id) || {:error, :vault_not_found},
         true <- vault.status == :stored || {:error, :vault_already_restored},
         :ok <- authorize_plot_owner(vault.holder, actor),
         true <-
           Keyword.get(opts, :world_id, vault.world_id) == vault.world_id ||
             {:error, :world_mismatch},
         {:ok, world} <- restore_world(state, vault.world_id, opts[:world_ref]),
         {:ok, parcel} <- ParcelCodec.decode(vault.vxpl_bytes),
         true <- parcel.box == vault.box || {:error, :vault_box_mismatch},
         {:ok, delta, rect} <- translation(parcel.box, origin),
         zones = Sovereignty.zones_for_rect(state.sovereignty_server, vault.world_id, rect),
         :ok <-
           MmoContracts.Sovereignty.evaluate_restore(zones, actor, rect, elem(vault.holder, 0)),
         # 日志提交与数据库更新之间若中断，换落点重试也只能读回首次安装回执。
         key = "plot_vault:#{vault.world_id}:#{id}",
         {:ok, receipt} <-
           World.parcel_install(world, key, parcel, delta, vault_holder: vault.holder),
         {:ok, _} <- PlotVaults.mark_vault_restored(id),
         true <- receipt.delta == delta || {:error, :vault_already_restored} do
      {:ok, Map.put(receipt, :vault_id, id)}
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, {:vault_storage_failed, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:restore_unavailable, reason}}
  end

  defp restore_world(state, world_id, nil), do: state.world_resolver.(world_id)
  defp restore_world(_, _, world), do: {:ok, world}

  # Parcel 以源世界坐标保存格、实例与附件，统一传位移量；分区查询使用闭区间。
  defp translation({{x, y, z}, {x1, _, z1}}, {tx, ty, tz})
       when is_integer(tx) and (is_nil(ty) or is_integer(ty)) and is_integer(tz) do
    delta = {tx - x, (ty || y) - y, tz - z}
    {:ok, delta, {{tx, tz}, {tx + x1 - x - 1, tz + z1 - z - 1}}}
  end

  defp translation(_, _), do: {:error, :invalid_target_origin}

  defp run_expiry_scan(state, now_utc) do
    PlotVaults.list_expired_frozen_records(now_utc)
    |> Enum.each(fn record ->
      case evacuate_and_release(state, record, "grace_expired", :auto_vaulted) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "plot_protection_auto_vault_failed world_id=#{record.world_id} grace_id=#{record.id} reason=#{inspect(reason)}"
          )
      end
    end)
  end

  # 崩溃安全顺序：先导出 VXPL 并持久化落库，确认安全寄存后再清理体素还原基线并释放保护区。
  defp evacuate_and_release(state, record, vault_reason, resolved_status) do
    with {:ok, world_ref} <- state.world_resolver.(record.world_id),
         {:ok, %{box: box}} <- World.inspect_frozen_box(world_ref, record.region_id),
         {:ok, parcel} <- World.parcel_export(world_ref, box),
         {:ok, vxpl_bytes} <- ParcelCodec.encode(parcel),
         fingerprint = Base.encode16(Parcel.fingerprint(parcel), case: :lower),
         {:ok, vault} <-
           PlotVaults.store_vault(%{
             world_id: record.world_id,
             zone_id: record.zone_id,
             region_id: record.region_id,
             holder: record.holder,
             box: box,
             reason: vault_reason,
             fingerprint: fingerprint,
             vxpl_bytes: vxpl_bytes
           }),
         {:ok, release_res} <- World.release_frozen_region(world_ref, record.region_id, box) do
      :ok = PlotVaults.mark_grace_resolved(record.id, resolved_status, vault.id)

      Logger.info(
        "plot_protection_evacuated world_id=#{record.world_id} grace_id=#{record.id} vault_id=#{vault.id} holder=#{inspect(record.holder)} status=#{resolved_status} bytes=#{vault.byte_size} seq=#{release_res.seq}"
      )

      {:ok,
       %{
         grace_record_id: record.id,
         vault_id: vault.id,
         fingerprint: fingerprint,
         byte_size: vault.byte_size,
         seq: release_res.seq
       }}
    end
  end

  defp authorize_plot_owner({:character, cid}, actor) do
    if Map.get(actor, :cid) == cid, do: :ok, else: {:error, :not_plot_owner}
  end

  defp authorize_plot_owner({:guild, guild_id}, actor) do
    perms = Map.get(actor, :guild_permissions, [])

    if Map.get(actor, :guild_id) == guild_id and
         (OrgPermissions.has?(perms, :claim_guild_plot) or
            OrgPermissions.has?(perms, :build_on_guild_plot)) do
      :ok
    else
      {:error, :not_plot_owner}
    end
  end

  @doc "按行政世界标识定位主世界或在线浮空岛。"
  def default_world_resolver("qinglan") do
    if Process.whereis(VoxelRegion.World),
      do: {:ok, VoxelRegion.World},
      else: {:error, :world_not_running}
  end

  def default_world_resolver(world_id) do
    with server when not is_nil(server) <- WorldServer.FloatingIsland.active(),
         %{island: %{id: ^world_id}, island_world: world} when not is_nil(world) <-
           WorldServer.FloatingIsland.routing_info(server) do
      {:ok, world}
    else
      _ -> {:error, :world_not_found}
    end
  end

  defp schedule_tick(:disabled), do: :ok

  defp schedule_tick(ms) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :auto_tick, ms)
    :ok
  end
end
