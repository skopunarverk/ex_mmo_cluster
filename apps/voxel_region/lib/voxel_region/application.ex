defmodule VoxelRegion.Application do
  @moduledoc """
  Voxim R6 的 region 真值应用（S4 在线生成基底 + overlay 日志）。

  `config :voxel_region, :root` 与 `:manifest_path` 非空时先跑 `VoxelRegion.Bake`（构建 `L1–L5` 紧凑列边界
  `col_bounds.vxb` 并预烘 `bake_min_level..5`（默认 `L3–L5`）的 `8×8` 分片 baseline 齐全才算 ready；`L0–L2`
  按需生成并受有界磁盘 LRU 约束；就绪前本应用不完成启动、依赖它的 auth/gate 也不会开始监听），再启动一个 `VoxelRegion.World`：
  truth = 显式生成 manifest ⊕ overlay 日志。auth_server 的 `POST /ingame/voxel/regions` 与 gate_server 的
  `0x76 OverlaySubscribe` / `0x70 VoxelEditIntent`（Voxim 会话）/ `0x77 VoxelLogEntry` 都打到它。

  显式配置 `:replica` 时改为启动本地只读区域服务，优先于 root；该节点不启动第二个 World。
  主节点的 `:pg` scope 与 `VoxelRegion.Weather` 挂在独立的 `:rest_for_one` 子监督树下：
  `:pg` 重启时自动带动 `Weather` 重启、重新 `:pg.monitor` 并广播，不波及 `VoxelRegion.World`。
  """

  use Application

  @impl true
  def start(_type, _args) do
    # 常驻只读天气帧 ETS 表由本应用持有（与 GeneratedStore.ensure_tables/0 同惯例），Weather 短暂重启不闪断读。
    :ok = VoxelRegion.Weather.ensure_table()
    :ok = VoxelRegion.OverlayLog.File.ensure_cache_table()
    :ok = VoxelRegion.CharacterBridge.ensure_table()

    # 主节点与 M4a peer（:replica）节点均启动同名 :pg scope，保障跨节点天气订阅活性由 OTP 原生维护（决策稿 D3）。
    pg_scope = VoxelRegion.Weather.default_pg_scope()
    pg_child = %{id: :voxim_weather_pg, start: {:pg, :start_link, [pg_scope]}}

    registry_children = [
      {Registry, keys: :unique, name: VoxelRegion.WorldRegistry.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.WorldSupervisor},
      {Registry, keys: :unique, name: VoxelRegion.CityPlan.Sandbox.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.CityPlan.SandboxSupervisor},
      VoxelRegion.ServeGate
    ]

    children =
      case Application.get_env(:voxel_region, :replica) do
        nil ->
          weather_sup = %{
            id: VoxelRegion.WeatherSupervisor,
            type: :supervisor,
            start:
              {Supervisor, :start_link,
               [
                 [pg_child | weather_children()],
                 [strategy: :rest_for_one, name: VoxelRegion.WeatherSupervisor]
               ]}
          }

          registry_children ++ [weather_sup | authority_children()]

        opts ->
          registry_children ++ [pg_child, {VoxelRegion.Replica, opts}]
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: VoxelRegion.Supervisor)
  end

  # 主节点组合根显式配置 `:voxel_region, :weather` 时启动独立平级 `VoxelRegion.Weather`；replica 节点永不启动第二份。
  # 若同时启用了 Sekai `.vxatlas` 图集与空间气候配置，启动前强制执行同源指纹与锚点一致性门禁。
  defp weather_children do
    case Application.get_env(:voxel_region, :weather) do
      opts when is_list(opts) and opts != [] ->
        with atlas_dir when is_binary(atlas_dir) and atlas_dir != "" <-
               Application.get_env(:voxel_region, :sekai_atlas_dir),
             weather_path when is_binary(weather_path) and weather_path != "" <-
               Keyword.get(opts, :config_path) do
          :ok = VoxelRegion.SekaiProvenance.verify_weather_file!(atlas_dir, weather_path)
        end

        [{VoxelRegion.Weather, opts}]

      _ ->
        []
    end
  end

  defp authority_children do
    case Application.get_env(:voxel_region, :root) do
      nil ->
        []

      "" ->
        []

      root ->
        log = Application.get_env(:voxel_region, :log_backend, VoxelRegion.OverlayLog.Db)

        case Application.get_env(:voxel_region, :sekai_atlas_dir) do
          atlas_dir when is_binary(atlas_dir) and atlas_dir != "" ->
            opts =
              [
                source: VoxelRegion.SekaiStore,
                root: root,
                atlas_dir: atlas_dir,
                log: log
              ] ++
                case Application.get_env(:voxel_region, :sekai_extent) do
                  extent when is_integer(extent) and extent > 0 -> [extent: extent]
                  _ -> []
                end

            :ok = VoxelRegion.SekaiAtlas.ensure_tables()
            :ok = VoxelRegion.SekaiStore.ensure_tables()
            :ok = Task.async(fn -> bake_sekai(opts) end) |> Task.await(:infinity)
            [{VoxelRegion.World, opts}]

          _ ->
            manifest_path =
              Application.get_env(:voxel_region, :manifest_path) ||
                raise "VOXEL_REGION_MANIFEST is required when VOXEL_REGION_ROOT is set"

            opts = [
              source: VoxelRegion.GeneratedStore,
              root: root,
              manifest_path: manifest_path,
              log: log
            ]

            # 生成锁与列边界缓存是共享的具名 ETS 表，表随创建者消亡：由本进程（随应用常驻）持有，World 重启也不丢。
            :ok = VoxelRegion.GeneratedStore.ensure_tables()

            # Bake 会产生大量临时数据。本进程启动后不再运行、永不触发 GC，在这里跑的话临时数据会一直占着
            # （青岚生产实测约 47 MiB）。所以放进短命进程，跑完随进程整体释放；仍同步等待，Bake 完成前本应用不完成启动。
            :ok = Task.async(fn -> bake(opts) end) |> Task.await(:infinity)
            [{VoxelRegion.World, opts}]
        end
    end
  end

  defp bake(opts) do
    {:ok, store} = VoxelRegion.GeneratedStore.open(opts)
    {:ok, _store, _stats} = VoxelRegion.Bake.run(store)
    :ok
  end

  defp bake_sekai(opts) do
    {:ok, store} = VoxelRegion.SekaiStore.open(opts)
    {:ok, _store, _stats} = VoxelRegion.SekaiStore.bake(store)
    :ok
  end
end
