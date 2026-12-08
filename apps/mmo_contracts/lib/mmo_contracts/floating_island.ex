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

  # ---- 内部校验与纯几何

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
end
