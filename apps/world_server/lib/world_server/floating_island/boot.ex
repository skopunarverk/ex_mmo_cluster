defmodule WorldServer.FloatingIsland.Boot do
  @moduledoc """
  分类：全局系统功能。正式环境/联调环境按环境变量可选引导 Galaxia 浮空岛世界与换泊协调器。

  环境变量（缺省不启动，零侵入单世界测试）：
  - `VOXIM_FLOATING_ISLAND_ROOT`（必填开启开关）：浮空岛 `VoxelRegion.World` 持久化目录；
  - `VOXIM_FLOATING_ISLAND_ID`（可选，默认 `"galaxia"`）；
  - `VOXIM_FLOATING_ISLAND_PREFABS`（可选）：浮空岛 `.vxpd` 预制体目录；
  - `VOXIM_FLOATING_ISLAND_WAYPOINTS`（可选）：分号分隔 `x,y,z` 路径点（如 `"0,3008,0;1600,3008,0"`，均须 64 m 对齐）；
  - `VOXIM_FLOATING_ISLAND_INTERVAL_DAYS`（可选，默认 `7`）；
  - `VOXIM_FLOATING_ISLAND_AUTO_SCHEDULE`（可选，`"0"`/`"false"` 关闭定时自动推进，便于确定性验收）；
  - `VOXIM_FLOATING_ISLAND_PUBLIC_BEACONS`（可选，逗号分隔免调谐公共登岛信标原始 ID，默认 `"skybridge_gate"`，设为 `"none"` 或 `""` 关闭公共免调谐）；
  - `VOXIM_FLOATING_ISLAND_RESIDENCY_IDLE_S`（可选，无人访问后回收岛页缓存的空闲秒数，默认 `300`）。
  """

  require Logger
  alias MmoContracts.FloatingIsland

  @doc "返回 `WorldServer.Supervisor` 可直接挂载的子进程列表（未配置时为空列表）。"
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    case System.get_env("VOXIM_FLOATING_ISLAND_ROOT") do
      nil -> []
      "" -> []
      root -> [%{id: __MODULE__, start: {__MODULE__, :start_link, [root]}, restart: :transient}]
    end
  end

  @doc false
  def start_link(root) when is_binary(root) do
    island_id = env_or("VOXIM_FLOATING_ISLAND_ID", "galaxia")
    prefabs_dir = System.get_env("VOXIM_FLOATING_ISLAND_PREFABS")
    interval_days = parse_int(System.get_env("VOXIM_FLOATING_ISLAND_INTERVAL_DAYS"), 7)
    auto_schedule = System.get_env("VOXIM_FLOATING_ISLAND_AUTO_SCHEDULE") not in ["0", "false"]
    waypoints = parse_waypoints(System.get_env("VOXIM_FLOATING_ISLAND_WAYPOINTS"))
    public_beacons = parse_public_beacons(System.get_env("VOXIM_FLOATING_ISLAND_PUBLIC_BEACONS"))
    residency_idle_s = parse_int(System.get_env("VOXIM_FLOATING_ISLAND_RESIDENCY_IDLE_S"), 300)

    {:ok, island} =
      FloatingIsland.galaxia_default(%{
        id: island_id,
        waypoints: waypoints,
        interval_days: interval_days
      })

    File.mkdir_p!(root)
    :ok = VoxelRegion.FloatingIslandStore.ensure_tables()

    world_opts =
      [
        source: VoxelRegion.FloatingIslandStore,
        root: root,
        claim_policy: %{forbidden_radius_m: 440, required_guild_id: resolve_required_guild_id()},
        residency_idle_s: residency_idle_s,
        log: VoxelRegion.OverlayLog.File
      ]
      |> maybe_put(:prefab_catalog_path, prefabs_dir)

    island_world_pid =
      case VoxelRegion.WorldRegistry.whereis(island_id) do
        pid when is_pid(pid) ->
          pid

        nil ->
          {:ok, pid} = VoxelRegion.WorldRegistry.start_world(island_id, world_opts)
          pid
      end

    main_world =
      VoxelRegion.WorldRegistry.whereis("main") ||
        Process.whereis(VoxelRegion.World) ||
        VoxelRegion.World

    Logger.info(
      "floating_island_boot island=#{island_id} root=#{root} waypoints=#{inspect(waypoints)} " <>
        "interval_days=#{interval_days} auto_schedule=#{auto_schedule} public_beacons=#{inspect(public_beacons)}"
    )

    WorldServer.FloatingIsland.start_link(
      name: WorldServer.FloatingIsland.default_name(),
      register_global: true,
      island: island,
      main_world: main_world,
      island_world: island_world_pid,
      public_beacons: public_beacons,
      auto_schedule: auto_schedule
    )
  end

  defp env_or(key, default) do
    case System.get_env(key) do
      nil -> default
      "" -> default
      val -> val
    end
  end

  defp parse_int(nil, default), do: default

  defp parse_int(raw, default) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp parse_waypoints(nil),
    do: [{0, 3008, 0}, {1600, 3008, 0}, {1600, 3008, 1600}, {0, 3008, 1600}]

  defp parse_waypoints(""), do: parse_waypoints(nil)

  defp parse_waypoints(raw) do
    raw
    |> String.split(";", trim: true)
    |> Enum.map(fn part ->
      [x, y, z] =
        part
        |> String.split(",", trim: true)
        |> Enum.map(&String.to_integer(String.trim(&1)))

      {x, y, z}
    end)
  end

  defp parse_public_beacons(nil), do: ["skybridge_gate"]
  defp parse_public_beacons(""), do: []

  defp parse_public_beacons(raw) do
    trimmed = String.trim(raw)

    if String.downcase(trimmed) in ["", "none", "false", "0"] do
      []
    else
      trimmed
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, _key, ""), do: opts
  defp maybe_put(opts, key, val), do: Keyword.put(opts, key, val)

  # 按自然名优先解析浮空岛特许公会 ID（与 World Genesis 创世包对齐），避免硬编码 guild_id=1 产生悬空引用。
  defp resolve_required_guild_id do
    case System.get_env("VOXIM_FLOATING_ISLAND_REQUIRED_GUILD_NAME") do
      name when is_binary(name) and name != "" ->
        trimmed = String.trim(name)

        if Process.whereis(DataService.Repo) do
          case DataService.Orgs.find_id_by_name(trimmed) do
            {:ok, id} ->
              id

            :error ->
              raise "floating_island_required_guild_not_found: #{inspect(trimmed)}"
          end
        else
          parse_int(System.get_env("VOXIM_FLOATING_ISLAND_REQUIRED_GUILD_ID"), 1)
        end

      _ ->
        parse_int(System.get_env("VOXIM_FLOATING_ISLAND_REQUIRED_GUILD_ID"), 1)
    end
  end
end
