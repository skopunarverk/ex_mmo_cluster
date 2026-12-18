defmodule WorldServer.Sovereignty.Supervisor do
  @moduledoc """
  全局系统功能（Sov-Ops）：国家主权、主权核心、心血保护与正式宣战的独立正交 OTP 监督树。

  按 `:one_for_one` 托管四个核心子服务，并在组合根自动将 `WorldServer.SovereigntyHub` 的
  `on_sovereignty_lost_fn` 桥接到 `WorldServer.PlotProtection.handle_sovereignty_lost/5`，
  确保主权失守后冻结宽限期与到期自动封存始终作为自维护不变量持续运行。
  """
  use Supervisor

  alias WorldServer.{Enforcement, GuildWars, PlotProtection, Sovereignty, SovereigntyHub}

  @doc "供上层 `WorldServer.Application` 挂载的标准 `child_specs/1` 入口。"
  @spec child_specs(keyword()) :: [Supervisor.child_spec()]
  def child_specs(opts \\ []) do
    [
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [opts]},
        type: :supervisor
      }
    ]
  end

  @doc "启动主权子系统监督树；测试可传入隔离进程名与 `auto_tick_ms: :disabled`。"
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @doc "生成可注入 World 的批量编辑保护入口。"
  def voxel_guard_fn(opts \\ []) do
    hub = Keyword.get(opts, :sovereignty_hub_name, SovereigntyHub)
    &SovereigntyHub.guard_voxel_edits(hub, &1, &2, &3)
  end

  @doc "生成可注入 World 的提交观察入口，按本次实际修改同时分派给主权和战争。"
  def voxel_commit_observer_fn(opts \\ []) do
    hub = Keyword.get(opts, :sovereignty_hub_name, SovereigntyHub)
    wars = Keyword.get(opts, :guild_wars_name, GuildWars)
    &dispatch_commits(hub, wars, &1, &2, &3, &4)
  end

  @doc "正式组合根的提交观察入口。"
  def voxels_committed(world, edits, principal, seq),
    do: dispatch_commits(SovereigntyHub, GuildWars, world, edits, principal, seq)

  defp dispatch_commits(hub, wars, world, edits, principal, seq) do
    try do
      SovereigntyHub.handle_voxels_committed(hub, world, edits, principal, event_seq: seq)
    after
      GuildWars.handle_voxels_committed(wars, world, edits, principal, event_seq: seq)
    end
  end

  @impl true
  def init(opts) do
    sov_name = Keyword.get(opts, :sovereignty_name, Sovereignty)
    pp_name = Keyword.get(opts, :plot_protection_name, PlotProtection)
    hub_name = Keyword.get(opts, :sovereignty_hub_name, SovereigntyHub)
    war_name = Keyword.get(opts, :guild_wars_name, GuildWars)
    enf_name = Keyword.get(opts, :enforcement_name, Enforcement)
    worlds = Keyword.get(opts, :worlds, [])
    auto_tick_ms = Keyword.get(opts, :auto_tick_ms, 60_000)

    resolver = Keyword.get(opts, :world_resolver, &PlotProtection.default_world_resolver/1)
    physical = [world_resolver: resolver] ++ Keyword.take(opts, [:core_material])

    pp_opts =
      [
        name: pp_name,
        sovereignty_server: sov_name,
        tick_interval_ms: auto_tick_ms
      ]
      |> maybe_put(:world_resolver, &WorldServer.Sovereignty.CoreVoxels.resolve(resolver, &1))
      |> maybe_put(:grace_period_seconds, Keyword.get(opts, :grace_period_seconds))

    hub_opts = [
      name: hub_name,
      sovereignty_server: sov_name,
      auto_tick_ms: auto_tick_ms,
      on_sovereignty_lost_fn: fn world_id, zone_id, prev_alliance_id, reason, opts ->
        PlotProtection.handle_sovereignty_lost(
          pp_name,
          world_id,
          zone_id,
          prev_alliance_id,
          reason,
          opts
        )
      end
    ]

    children = [
      {Sovereignty, [name: sov_name, worlds: worlds]},
      {PlotProtection, pp_opts},
      {SovereigntyHub, hub_opts ++ physical},
      {GuildWars, [name: war_name, auto_tick_ms: auto_tick_ms] ++ physical},
      {Enforcement, [name: enf_name]}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, val), do: Keyword.put(kw, key, val)
end
