defmodule MmoContracts.FloatingIsland do
  @moduledoc """
  分类：全局系统功能（大规模定时移动浮空岛的纯空间与调度契约，单一事实源）。

  决策稿：`docs/10-active/floating-island/2026-12-07-galaxia-floating-island-design.md`。
  纯函数模块，不持有进程状态、不碰数据库与网络，供服务端多体素域调度、航道清障、
  跨世界坐标换算及客户端双域 LOD 视图对账共用：

  - 浮空岛自身拥有静止的局部体素坐标系（独立 `VoxelRegion.World`），外部移动只改变相对主世界的对齐锚点 `anchor`；
  - 所有锚点强制按 `alignment_m`（默认 16 m = 1 chunk）三轴整除对齐，确保大陆直达大桥与岛体格网严丝合缝；
  - 定时步进直接复用 `MmoContracts.WorldTime` 全服唯一昼夜钟，任意节点对同一 `t_us` 算出完全相同的步号、锚点与下次换泊时刻；
  - 离开旧锚点不清理主世界体素（原直达桥保留为断桥），落位新锚点时由 3D 岛体包络精确派生主世界障碍拆除范围。
  """

  alias MmoContracts.WorldTime

  @default_alignment_m 16
  @galaxia_default_radius_m 2_500
  @galaxia_default_altitude_m 3_000
  @galaxia_default_min_y -640
  @galaxia_default_max_y 384

  @day_seconds 24 * 60 * 60
  @minute_us 60_000_000
  @day_us 24 * 60 * @minute_us

  @type vec3i :: {integer(), integer(), integer()}
  @type vec3f :: {number(), number(), number()}
  @type box3i :: {vec3i(), vec3i()}
  @type mode :: :loop | :ping_pong
  @type envelope ::
          %{shape: :cylinder, radius_m: pos_integer(), min_y: integer(), max_y: integer()}
          | %{shape: :box, bounds: box3i()}

  @enforce_keys [
    :id,
    :alignment_m,
    :waypoints,
    :mode,
    :start_day,
    :move_minute_of_day,
    :interval_days,
    :envelope
  ]
  defstruct [
    :id,
    :alignment_m,
    :waypoints,
    :mode,
    :start_day,
    :move_minute_of_day,
    :interval_days,
    :envelope
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          alignment_m: pos_integer(),
          waypoints: [vec3i(), ...],
          mode: mode(),
          start_day: integer(),
          move_minute_of_day: 0..1439,
          interval_days: pos_integer(),
          envelope: envelope()
        }

  @doc "默认锚点对齐步长（米）：16 m = 1 canonical chunk。"
  @spec default_alignment_m() :: pos_integer()
  def default_alignment_m, do: @default_alignment_m

  @doc """
  信任边界一次校验并构造合法的浮空岛配置。

  必填字段：`id`（非空字符串）、`waypoints`（非空三轴整除对齐的锚点列表）、`envelope`（合法 3D 包络）。
  可选字段：`alignment_m`（默认 16）、`mode`（`:loop | :ping_pong`，默认 `:loop`）、
  `start_day`（默认 0）、`move_minute_of_day`（`0..1439`，默认 360 = 06:00）、`interval_days`（默认 1）。
  """
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    id = Map.get(attrs, :id)
    alignment = Map.get(attrs, :alignment_m, @default_alignment_m)
    waypoints = Map.get(attrs, :waypoints)
    mode = Map.get(attrs, :mode, :loop)
    start_day = Map.get(attrs, :start_day, 0)
    move_minute = Map.get(attrs, :move_minute_of_day, 360)
    interval_days = Map.get(attrs, :interval_days, 1)
    envelope = Map.get(attrs, :envelope)

    with :ok <- validate_id(id),
         :ok <- validate_alignment(alignment),
         :ok <- validate_waypoints(waypoints, alignment),
         :ok <- validate_mode(mode),
         :ok <- validate_schedule(start_day, move_minute, interval_days),
         :ok <- validate_envelope(envelope) do
      {:ok,
       %__MODULE__{
         id: id,
         alignment_m: alignment,
         waypoints: waypoints,
         mode: mode,
         start_day: start_day,
         move_minute_of_day: move_minute,
         interval_days: interval_days,
         envelope: envelope
       }}
    end
  end

  def new(_), do: {:error, :invalid_config}

  @doc """
  按 Galaxia 公会本部已拍板尺度（方案 A 浮空群岛）构造配置：领地外接直径 5 km（半径 2500 m，
  中央 ~2.3 km 主城巨岛 + 9 座环绕卫星浮岛）、默认高度 ~3 km（3008 m，严格 16 m chunk 对齐）、底部包络覆盖 520 m+ 倒锥岩底。
  仍经 `new/1` 统一校验。
  """
  @spec galaxia_default(map()) :: {:ok, t()} | {:error, term()}
  def galaxia_default(overrides \\ %{}) when is_map(overrides) do
    # 3000 m 按 16 m 最近对齐为 3008 m（188 × 16 m），高悬云海之上，地面仰望更具神域天际线比例。
    altitude = aligned_nearest(@galaxia_default_altitude_m, @default_alignment_m)

    defaults = %{
      id: "galaxia",
      alignment_m: @default_alignment_m,
      waypoints: [{0, altitude, 0}],
      mode: :loop,
      start_day: 0,
      move_minute_of_day: 360,
      interval_days: 1,
      envelope: %{
        shape: :cylinder,
        radius_m: @galaxia_default_radius_m,
        min_y: @galaxia_default_min_y,
        max_y: @galaxia_default_max_y
      }
    }

    new(Map.merge(defaults, overrides))
  end

  @doc """
  判断锚点是否三轴严格整除 `alignment_m`（支持负坐标，使用整数取模语义）。
  """
  @spec aligned?(vec3i(), pos_integer()) :: boolean()
  def aligned?(coord, alignment \\ @default_alignment_m)

  def aligned?({x, y, z}, alignment)
      when is_integer(x) and is_integer(y) and is_integer(z) and is_integer(alignment) and
             alignment > 0 do
    rem(x, alignment) == 0 and rem(y, alignment) == 0 and rem(z, alignment) == 0
  end

  def aligned?(_, _), do: false

  @doc """
  构造辅助：将首尾对齐点按给定对齐步数展开为离散对齐路径点序列（用于“每天移动若干格”的巡航配置）。
  每一步在三轴上按 `step_m`（须为 `alignment_m` 的正整数倍）朝终点逼近，直到精确到达 `to`。
  """
  @spec expand_linear_waypoints(vec3i(), vec3i(), keyword()) ::
          {:ok, [vec3i()]} | {:error, term()}
  def expand_linear_waypoints({fx, fy, fz} = from, {tx, ty, tz} = to, opts \\ []) do
    alignment = Keyword.get(opts, :alignment_m, @default_alignment_m)
    step_m = Keyword.get(opts, :step_m, alignment)

    cond do
      not (is_integer(alignment) and alignment > 0) ->
        {:error, :invalid_alignment}

      not (is_integer(step_m) and step_m > 0 and rem(step_m, alignment) == 0) ->
        {:error, :invalid_step_m}

      not aligned?(from, alignment) or not aligned?(to, alignment) ->
        {:error, :unaligned_endpoint}

      true ->
        dx = tx - fx
        dy = ty - fy
        dz = tz - fz
        max_delta = Enum.max([abs(dx), abs(dy), abs(dz)])

        if max_delta == 0 do
          {:ok, [from]}
        else
          steps = div(max_delta + step_m - 1, step_m)

          points =
            for i <- 0..steps do
              {
                snap_step(fx, tx, i, steps, alignment),
                snap_step(fy, ty, i, steps, alignment),
                snap_step(fz, tz, i, steps, alignment)
              }
            end
            |> Enum.dedup()

          {:ok, points}
        end
    end
  end

  @doc """
  基于 `MmoContracts.WorldTime` 计算 `t_us` 时刻对应的离散步号（非负整数）。
  首次换泊时刻之前为 0；从 `start_day` 当日 `move_minute_of_day` 起为 1，之后每 `interval_days` 日加 1。
  """
  @spec step_at(t(), integer(), map()) :: non_neg_integer()
  def step_at(%__MODULE__{} = island, t_us, clock_params \\ WorldTime.params())
      when is_integer(t_us) do
    %{day: day, minute_of_day: minute} = WorldTime.at(t_us, clock_params)
    effective_day = if minute >= island.move_minute_of_day, do: day, else: day - 1

    if effective_day < island.start_day do
      0
    else
      div(effective_day - island.start_day, island.interval_days) + 1
    end
  end

  @doc """
  返回 `t_us` 时刻的完整确定性状态：当前步号、路径点下标、当前对齐锚点、下一步号及精确的下次换泊 Unix 微秒时刻。
  """
  @spec state_at(t(), integer(), map()) :: %{
          step: non_neg_integer(),
          waypoint_index: non_neg_integer(),
          anchor: vec3i(),
          next_step: pos_integer(),
          next_move_at_us: integer()
        }
  def state_at(%__MODULE__{} = island, t_us, clock_params \\ WorldTime.params())
      when is_integer(t_us) do
    step = step_at(island, t_us, clock_params)
    idx = waypoint_index(island, step)

    %{
      step: step,
      waypoint_index: idx,
      anchor: Enum.at(island.waypoints, idx),
      next_step: step + 1,
      next_move_at_us: move_at_us(island, step + 1, clock_params)
    }
  end

  @doc """
  精确求第 `step` 次换泊（`step >= 1`，即从 `step - 1` 切到 `step`）发生的最小现实 Unix 微秒时刻。
  严格满足：`step_at(island, t - 1, clock) == step - 1` 且 `step_at(island, t, clock) == step`。
  """
  @spec move_at_us(t(), pos_integer(), map()) :: integer()
  def move_at_us(
        %__MODULE__{} = island,
        step,
        %{epoch_us: epoch_us, game0: game0, day_duration_s: day_duration_s} \\ WorldTime.params()
      )
      when is_integer(step) and step >= 1 and is_integer(day_duration_s) and day_duration_s > 0 do
    target_day = island.start_day + (step - 1) * island.interval_days
    target_game_us = target_day * @day_us + island.move_minute_of_day * @minute_us
    delta_game_us = target_game_us - game0
    # 向下取整等价不等式：floor((t - epoch) * 86400 / day_duration_s) >= delta_game_us
    # 最小整数解 t = epoch + ceil(delta_game_us * day_duration_s / 86400)。
    numerator = delta_game_us * day_duration_s
    epoch_us - Integer.floor_div(-numerator, @day_seconds)
  end

  @doc "将非负步号按 `:loop` 或 `:ping_pong` 映射为路径点下标 `0..(length - 1)`。"
  @spec waypoint_index(t(), non_neg_integer()) :: non_neg_integer()
  def waypoint_index(%__MODULE__{waypoints: [_single]}, step)
      when is_integer(step) and step >= 0,
      do: 0

  def waypoint_index(%__MODULE__{waypoints: waypoints, mode: :loop}, step)
      when is_integer(step) and step >= 0 do
    rem(step, length(waypoints))
  end

  def waypoint_index(%__MODULE__{waypoints: waypoints, mode: :ping_pong}, step)
      when is_integer(step) and step >= 0 do
    n = length(waypoints)
    period = 2 * (n - 1)
    pos = rem(step, period)
    if pos < n, do: pos, else: period - pos
  end

  @doc "返回指定步号对应的对齐锚点 `{x, y, z}`。"
  @spec anchor_at_step(t(), non_neg_integer()) :: vec3i()
  def anchor_at_step(%__MODULE__{} = island, step) when is_integer(step) and step >= 0 do
    Enum.at(island.waypoints, waypoint_index(island, step))
  end

  @doc "将浮空岛局部坐标（整数宏格或浮点米坐标）换算为主世界坐标。"
  @spec local_to_main(vec3f(), vec3i()) :: vec3f()
  def local_to_main({lx, ly, lz}, {ax, ay, az}), do: {lx + ax, ly + ay, lz + az}

  @doc "将主世界坐标（整数宏格或浮点米坐标）换算为浮空岛局部坐标。"
  @spec main_to_local(vec3f(), vec3i()) :: vec3f()
  def main_to_local({mx, my, mz}, {ax, ay, az}), do: {mx - ax, my - ay, mz - az}

  @doc """
  将浮空岛局部 chunk 坐标（`16³ m`）换算为主世界 chunk 坐标。
  要求锚点满足 16 m 对齐，确保双域接缝处碰撞 chunk 零亚格错位。
  """
  @spec local_chunk_to_main(vec3i(), vec3i()) ::
          {:ok, vec3i()} | {:error, :unaligned_chunk_anchor}
  def local_chunk_to_main({cx, cy, cz}, {ax, ay, az} = anchor) do
    if aligned?(anchor, 16) do
      {:ok, {cx + div(ax, 16), cy + div(ay, 16), cz + div(az, 16)}}
    else
      {:error, :unaligned_chunk_anchor}
    end
  end

  @doc "将主世界 chunk 坐标换算为浮空岛局部 chunk 坐标（要求锚点 16 m 对齐）。"
  @spec main_chunk_to_local(vec3i(), vec3i()) ::
          {:ok, vec3i()} | {:error, :unaligned_chunk_anchor}
  def main_chunk_to_local({cx, cy, cz}, {ax, ay, az} = anchor) do
    if aligned?(anchor, 16) do
      {:ok, {cx - div(ax, 16), cy - div(ay, 16), cz - div(az, 16)}}
    else
      {:error, :unaligned_chunk_anchor}
    end
  end

  @doc "返回岛体包络在局部坐标系下的紧致半开宏格包围盒 `[min, max)`（可外扩非负 `margin_m`）。"
  @spec local_bounds(t() | envelope(), non_neg_integer()) :: box3i()
  def local_bounds(%__MODULE__{envelope: env}, margin_m), do: local_bounds(env, margin_m)

  def local_bounds(%{shape: :cylinder, radius_m: r, min_y: min_y, max_y: max_y}, margin_m)
      when is_integer(margin_m) and margin_m >= 0 do
    rm = r + margin_m
    {{-rm, min_y - margin_m, -rm}, {rm, max_y + margin_m, rm}}
  end

  def local_bounds(%{shape: :box, bounds: {{x0, y0, z0}, {x1, y1, z1}}}, margin_m)
      when is_integer(margin_m) and margin_m >= 0 do
    {{x0 - margin_m, y0 - margin_m, z0 - margin_m}, {x1 + margin_m, y1 + margin_m, z1 + margin_m}}
  end

  @doc "返回岛体在给定 `anchor`（或 `step`）下投射到主世界的半开清障包围盒 `[min, max)`。"
  @spec clearance_bounds(t(), vec3i() | non_neg_integer(), non_neg_integer()) :: box3i()
  def clearance_bounds(island, anchor_or_step, margin_m \\ 0)

  def clearance_bounds(%__MODULE__{} = island, step, margin_m)
      when is_integer(step) and step >= 0 do
    clearance_bounds(island, anchor_at_step(island, step), margin_m)
  end

  def clearance_bounds(%__MODULE__{} = island, {_, _, _} = anchor, margin_m)
      when is_integer(margin_m) and margin_m >= 0 do
    {lo, hi} = local_bounds(island, margin_m)
    {local_to_main(lo, anchor), local_to_main(hi, anchor)}
  end

  @doc """
  判断主世界宏格 `main_cell` 在岛落位 `anchor`（或 `step`）时是否构成航道障碍而应被拆除。

  纯整数精确判定：圆柱包络以宏格中心 `(lx + 0.5, lz + 0.5)` 距局部原点水平距离 `<= radius_m + margin_m`
  且 `ly` 落入 `[min_y - margin_m, max_y + margin_m)` 为准。离开旧锚点后不在新包络内的主世界大桥返回 `false`，自然保留为断桥。
  """
  @spec obstructs_at?(t(), vec3i(), vec3i() | non_neg_integer(), non_neg_integer()) :: boolean()
  def obstructs_at?(island, main_cell, anchor_or_step, margin_m \\ 0)

  def obstructs_at?(%__MODULE__{} = island, main_cell, step, margin_m)
      when is_integer(step) and step >= 0 do
    obstructs_at?(island, main_cell, anchor_at_step(island, step), margin_m)
  end

  def obstructs_at?(%__MODULE__{envelope: env}, {mx, my, mz}, {_, _, _} = anchor, margin_m)
      when is_integer(mx) and is_integer(my) and is_integer(mz) and is_integer(margin_m) and
             margin_m >= 0 do
    {lx, ly, lz} = main_to_local({mx, my, mz}, anchor)
    in_local_envelope?(env, {lx, ly, lz}, margin_m)
  end

  @doc """
  从 `from_step` 推进到 `to_step` 的换泊计划：供调度器执行“主世界障碍拆除 → 广播新锚点”原子编排。
  `moved?` 为 `false`（起止锚点相同）时无需清障。
  """
  @spec transition_plan(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: %{
          island_id: String.t(),
          from_step: non_neg_integer(),
          to_step: non_neg_integer(),
          from_anchor: vec3i(),
          to_anchor: vec3i(),
          moved?: boolean(),
          clearance_bounds: box3i() | nil
        }
  def transition_plan(%__MODULE__{} = island, from_step, to_step, margin_m \\ 0)
      when is_integer(from_step) and from_step >= 0 and is_integer(to_step) and to_step >= 0 and
             is_integer(margin_m) and margin_m >= 0 do
    from_anchor = anchor_at_step(island, from_step)
    to_anchor = anchor_at_step(island, to_step)
    moved? = from_anchor != to_anchor

    %{
      island_id: island.id,
      from_step: from_step,
      to_step: to_step,
      from_anchor: from_anchor,
      to_anchor: to_anchor,
      moved?: moved?,
      clearance_bounds: if(moved?, do: clearance_bounds(island, to_anchor, margin_m), else: nil)
    }
  end

  @doc """
  将任意域（主世界 `"main"` 或该浮空岛域 `island_id`）的局部坐标换算为主世界统一浮点坐标（米），
  供跨世界传送信标按实时锚点计算距离与读条时长。
  """
  @spec resolve_world_position(String.t(), vec3f(), String.t(), vec3i()) ::
          {:ok, {float(), float(), float()}} | {:error, :unknown_world}
  def resolve_world_position("main", {x, y, z}, _island_id, _anchor),
    do: {:ok, {x * 1.0, y * 1.0, z * 1.0}}

  def resolve_world_position(world_id, {_, _, _} = pos, world_id, {_, _, _} = anchor),
    do: {:ok, to_float_vec(local_to_main(pos, anchor))}

  def resolve_world_position(_world_id, _pos, _island_id, _anchor),
    do: {:error, :unknown_world}

  @doc "按实时锚点计算任意两域坐标之间的三维欧氏距离（米）。"
  @spec cross_world_distance_m(String.t(), vec3f(), String.t(), vec3f(), String.t(), vec3i()) ::
          {:ok, float()} | {:error, :unknown_world}
  def cross_world_distance_m(from_world, from_pos, to_world, to_pos, island_id, anchor) do
    with {:ok, {ax, ay, az}} <- resolve_world_position(from_world, from_pos, island_id, anchor),
         {:ok, {bx, by, bz}} <- resolve_world_position(to_world, to_pos, island_id, anchor) do
      dx = ax - bx
      dy = ay - by
      dz = az - bz
      {:ok, :math.sqrt(dx * dx + dy * dy + dz * dz)}
    end
  end

  @doc """
  带滞回区的双域无感切换裁决（F4 / F6 单一契约）：

  - 在浮空岛域内（`current_world == island.id`）：
    - 当 `y < env.min_y - fall_margin_m`（默认 32 m，已跌出倒锥底之下）时切回 `"main"`，原样保留速度向量，原因 `:island_fall_off`；
    - 当水平或顶部越出包络外扩 `exit_margin_m`（默认 24 m）时切回 `"main"`，原因 `:island_bridge_exit`；
  - 在主世界内（`current_world == "main"`）：
    - 当沿大桥或飞行进入包络内缩 `entry_inset_m`（默认 0 m）时切入 `island.id`，原因 `:island_bridge_entry`；
  - 入口与出口之间存在 `exit_margin_m > 0` 的滞回带，防止在桥头接缝往返走动产生切域抖动。
  """
  @spec domain_transition(String.t(), vec3f(), vec3f(), t(), vec3i(), keyword()) ::
          :stay
          | {:transfer,
             %{
               from_world: String.t(),
               to_world: String.t(),
               position: {float(), float(), float()},
               velocity: vec3f(),
               reason: :island_fall_off | :island_bridge_exit | :island_bridge_entry
             }}
  def domain_transition(current_world, pos, vel, island, anchor, opts \\ [])

  def domain_transition(
        current_world,
        {_lx, ly, _lz} = pos,
        vel,
        %__MODULE__{id: island_id, envelope: env},
        anchor,
        opts
      )
      when current_world == island_id do
    fall_margin = Keyword.get(opts, :fall_margin_m, 32)
    exit_margin = Keyword.get(opts, :exit_margin_m, 24)
    min_y = envelope_min_y(env)

    cond do
      ly < min_y - fall_margin ->
        {:transfer,
         %{
           from_world: island_id,
           to_world: "main",
           position: to_float_vec(local_to_main(pos, anchor)),
           velocity: vel,
           reason: :island_fall_off
         }}

      not in_local_envelope_f?(env, pos, exit_margin) ->
        {:transfer,
         %{
           from_world: island_id,
           to_world: "main",
           position: to_float_vec(local_to_main(pos, anchor)),
           velocity: vel,
           reason: :island_bridge_exit
         }}

      true ->
        :stay
    end
  end

  def domain_transition(
        "main",
        pos,
        vel,
        %__MODULE__{id: island_id, envelope: env},
        anchor,
        opts
      ) do
    entry_inset = Keyword.get(opts, :entry_inset_m, 0)
    local_pos = to_float_vec(main_to_local(pos, anchor))

    if in_local_envelope_f?(env, local_pos, -entry_inset) do
      {:transfer,
       %{
         from_world: "main",
         to_world: island_id,
         position: local_pos,
         velocity: vel,
         reason: :island_bridge_entry
       }}
    else
      :stay
    end
  end

  def domain_transition(_other_world, _pos, _vel, _island, _anchor, _opts), do: :stay

  @doc """
  判断角色是否处于两域接缝碰撞注入带内（距浮空岛包络 `<= seam_margin_m`，默认 64 m）。

  - 远离浮空岛（例如主世界 3 km 下的普通地面玩家）直接返回 `:none`，零碰撞开销；
  - 进入接缝带时返回 `{:inject, %{other_world, other_center_chunk, chunk_offset_to_current, radius_chunks}}`，
    其中 `chunk_offset_to_current` 可直接把对面域的 chunk 坐标平移到当前域（`16 m` 严格整除对齐）。
  """
  @spec seam_collision_query(String.t(), vec3f(), t(), vec3i(), keyword()) ::
          :none
          | {:inject,
             %{
               other_world: String.t(),
               other_center_chunk: vec3i(),
               chunk_offset_to_current: vec3i(),
               radius_chunks: pos_integer()
             }}
  def seam_collision_query(current_world, pos, %__MODULE__{} = island, anchor, opts \\ []) do
    seam_margin = Keyword.get(opts, :seam_margin_m, 64)
    radius_chunks = Keyword.get(opts, :radius_chunks, 2)

    if not aligned?(anchor, 16) do
      :none
    else
      {ax, ay, az} = anchor
      chunk_shift = {div(ax, 16), div(ay, 16), div(az, 16)}

      case current_world do
        "main" ->
          local_pos = to_float_vec(main_to_local(pos, anchor))

          if in_local_envelope_f?(island.envelope, local_pos, seam_margin) do
            {:inject,
             %{
               other_world: island.id,
               other_center_chunk: float_chunk_coord(local_pos),
               chunk_offset_to_current: chunk_shift,
               radius_chunks: radius_chunks
             }}
          else
            :none
          end

        id when id == island.id ->
          # 在岛内只要靠近边缘或整个岛域内（桥可能接在任何一处）且靠近包络壳，按 seam_margin 判断是否需要注入主世界桥头碰撞。
          if near_envelope_shell_f?(island.envelope, pos, seam_margin) do
            main_pos = to_float_vec(local_to_main(pos, anchor))
            {sx, sy, sz} = chunk_shift

            {:inject,
             %{
               other_world: "main",
               other_center_chunk: float_chunk_coord(main_pos),
               chunk_offset_to_current: {-sx, -sy, -sz},
               radius_chunks: radius_chunks
             }}
          else
            :none
          end

        _ ->
          :none
      end
    end
  end

  # ---- 内部校验与纯几何

  defp to_float_vec({x, y, z}), do: {x * 1.0, y * 1.0, z * 1.0}

  defp envelope_min_y(%{shape: :cylinder, min_y: min_y}), do: min_y
  defp envelope_min_y(%{shape: :box, bounds: {{_, y0, _}, _}}), do: y0

  defp float_chunk_coord({x, y, z}),
    do:
      {Integer.floor_div(floor(x), 16), Integer.floor_div(floor(y), 16),
       Integer.floor_div(floor(z), 16)}

  defp in_local_envelope_f?(
         %{shape: :cylinder, radius_m: r, min_y: min_y, max_y: max_y},
         {lx, ly, lz},
         margin_m
       ) do
    eff_r = r + margin_m

    eff_r > 0 and ly >= min_y - margin_m and ly <= max_y + margin_m and
      lx * lx + lz * lz <= eff_r * eff_r
  end

  defp in_local_envelope_f?(
         %{shape: :box, bounds: {{x0, y0, z0}, {x1, y1, z1}}},
         {lx, ly, lz},
         margin_m
       ) do
    lx >= x0 - margin_m and lx <= x1 + margin_m and
      ly >= y0 - margin_m and ly <= y1 + margin_m and
      lz >= z0 - margin_m and lz <= z1 + margin_m
  end

  defp near_envelope_shell_f?(env, pos, seam_margin) do
    in_local_envelope_f?(env, pos, seam_margin) and
      not in_local_envelope_f?(env, pos, -seam_margin)
  end

  defp in_local_envelope?(
         %{shape: :cylinder, radius_m: r, min_y: min_y, max_y: max_y},
         {lx, ly, lz},
         margin_m
       ) do
    if ly >= min_y - margin_m and ly < max_y + margin_m do
      # 格中心 (lx + 0.5, lz + 0.5) 放大 2 倍为精确整数，避免浮点误差与原点偏移不对称。
      cx2 = 2 * lx + 1
      cz2 = 2 * lz + 1
      limit2 = 2 * (r + margin_m)
      cx2 * cx2 + cz2 * cz2 <= limit2 * limit2
    else
      false
    end
  end

  defp in_local_envelope?(%{shape: :box} = env, {lx, ly, lz}, margin_m) do
    {{x0, y0, z0}, {x1, y1, z1}} = local_bounds(env, margin_m)
    lx >= x0 and lx < x1 and ly >= y0 and ly < y1 and lz >= z0 and lz < z1
  end

  defp snap_step(_from, to, steps, steps, _alignment), do: to

  defp snap_step(from, to, i, steps, alignment) do
    raw = from + div((to - from) * i, steps)
    Integer.floor_div(raw, alignment) * alignment
  end

  defp aligned_nearest(value, alignment) do
    div(value + div(alignment, 2), alignment) * alignment
  end

  defp validate_id(id) when is_binary(id) and byte_size(id) > 0, do: :ok
  defp validate_id(_), do: {:error, :invalid_id}

  defp validate_alignment(a) when is_integer(a) and a > 0, do: :ok
  defp validate_alignment(_), do: {:error, :invalid_alignment}

  defp validate_waypoints(waypoints, alignment) when is_list(waypoints) and waypoints != [] do
    if Enum.all?(waypoints, &aligned?(&1, alignment)),
      do: :ok,
      else: {:error, :unaligned_waypoint}
  end

  defp validate_waypoints(_, _), do: {:error, :empty_waypoints}

  defp validate_mode(mode) when mode in [:loop, :ping_pong], do: :ok
  defp validate_mode(_), do: {:error, :invalid_mode}

  defp validate_schedule(start_day, move_minute, interval_days)
       when is_integer(start_day) and is_integer(move_minute) and move_minute >= 0 and
              move_minute <= 1439 and is_integer(interval_days) and interval_days > 0,
       do: :ok

  defp validate_schedule(_, _, _), do: {:error, :invalid_schedule}

  defp validate_envelope(%{shape: :cylinder, radius_m: r, min_y: min_y, max_y: max_y})
       when is_integer(r) and r > 0 and is_integer(min_y) and is_integer(max_y) and min_y < max_y,
       do: :ok

  defp validate_envelope(%{shape: :box, bounds: {{x0, y0, z0}, {x1, y1, z1}}})
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
              is_integer(y1) and is_integer(z1) and x0 < x1 and y0 < y1 and z0 < z1,
       do: :ok

  defp validate_envelope(_), do: {:error, :invalid_envelope}

  @doc "判断主世界浮点坐标 `{x, y, z}` 是否位于给定锚点下浮空岛三维包络内。"
  @spec contains_main_point?(vec3f(), t(), vec3i(), number()) :: boolean()
  def contains_main_point?({mx, my, mz}, %__MODULE__{envelope: env}, {ax, ay, az}, margin_m \\ 0) do
    {lx, ly, lz} = {mx - ax, my - ay, mz - az}

    case env do
      %{shape: :cylinder, radius_m: r, min_y: min_y, max_y: max_y} ->
        rm = r + margin_m
        ly >= min_y - margin_m and ly <= max_y + margin_m and lx * lx + lz * lz <= rm * rm

      %{shape: :box, bounds: {{x0, y0, z0}, {x1, y1, z1}}} ->
        lx >= x0 - margin_m and lx <= x1 + margin_m and
          ly >= y0 - margin_m and ly <= y1 + margin_m and
          lz >= z0 - margin_m and lz <= z1 + margin_m
    end
  end

  @doc "将浮空岛快照投影为 Hello 62 `:control` 流 `%Session.FloatingIslandState{}`。"
  def wire_state_msg(identity, %{
        island_id: island_id,
        active_step: active_step,
        active_anchor: {ax, ay, az},
        next_move_at_us: next_move_at_us
      }) do
    %MmoContracts.Session.FloatingIslandState{
      identity: identity,
      island_id: island_id,
      active_step: active_step,
      anchor_x: ax,
      anchor_y: ay,
      anchor_z: az,
      next_move_at_us: next_move_at_us,
      flags: 1
    }
  end

  @doc "解析 `0x87` 跨世界线信标 ID 为 `{world_id, raw_beacon_id}`。"
  @spec parse_wire_beacon_id(String.t(), String.t()) :: {String.t(), String.t()}
  def parse_wire_beacon_id(wire_id, island_id) when is_binary(wire_id) and is_binary(island_id) do
    prefix = island_id <> ":"
    prefix_size = byte_size(prefix)

    case wire_id do
      <<^prefix::binary-size(^prefix_size), raw_id::binary>> when byte_size(raw_id) > 0 ->
        {island_id, raw_id}

      _ ->
        {"main", wire_id}
    end
  end
end
