defmodule VoxelRegion.Magic.Semblance do
  @moduledoc """
  全局系统功能（魔法）：结构物理体的纯几何规则——运动学弹道、canonical 求交后的落点、热内核外部节点的接触与辐射项。
  不读 World；canonical 求交由调用方以 `cast` 回调提供。能量与寿命不在这里：结构的储能、出账与终止全部归
  `VoxelRegion.Magic.Structure`（符号组合魔法 v2；拟态的能量运行时已随切片 4c 删除，旧存档由
  `VoxelRegion.World.SemblanceMigration` 一次散解）。

  物理体（World 的 `World.Structures` 持有）用到的字段：形状 `shape`（0 球 / 1 块 / 2 板）、世界轴 {x, y, z} 上的三轴半尺寸
  `half`（m）、落点 `rest`。`half` 由〈形〉的尺寸按设计 §11.4.2 得出：球 `{r, r, r}`；块 `{size1, size2, size3}`；板
  `{size1, size3, size2}`（size3 是半厚，落在 y 上，板面法线为世界 +Y）。P1 的结构局部系取世界轴（+Y 朝上，没有朝向），
  与客户端 `FVoxelStructure::HalfExtentsM` 一致（已定：实现决策，见 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md`
  §11.3 #7）；本模块只按 `half` 的世界轴计算，不再解释尺寸槽。

  - 弹道：先走眼 → 手直线段，再自手边按 p(t) = hand + v·t − ½·g·t²·ŷ（g = 9.81 m/s²，Y-up；无质量时 g = 0）以 0.05 s
    弦段求交；命中面精确解出穿越时刻（x/z 面线性、y 面二次），物理体中心停在命中点沿面法线外移该轴半尺寸处。`trace/8` 是
    施放时对当时世界的预测，长度到报价推导的预计飞行时长为止（不是射程终点）；切片 5 起真实飞行由 `World.Projectiles`
    按墙钟沿 `flight_segments/2` 的弦段逐段用 `segment/5` 求交（命中点在弦上，与抛物线差不超过拱高 g·Δt²/8 ≈ 3 mm）。
    已知偏差：运动学、无冲量与反冲、预测沿中心线，实际球形弹丸按体积扫掠。
  - 接触（落地后每段按当前世界重算，不绑定命中格）：物理体的包围盒（中心 rest、半尺寸 half）与每个热节点的实占用盒
    （`ThermalGeometry.bounds/2`）贴面或重叠即接触；接触法向取重叠最小的轴，接触面积 = 其余两轴重叠
    （`ThermalGeometry.overlap/3`）× 形状系数（球 π/4 = 内切圆占外切正方形投影，块与板 1）。每条边导热
    G = A / (h / k_s + d / k_o)，h 为物理体沿接触法向的半尺寸，d 为对方节点沿法向的半程（与 `ThermalGeometry` 同一串联式，
    也与报价 T15 的接触上限同一几何，`Magic.Cost`）。
  - 辐射：球与接触节点之间按球对无限平面的角系数 F = 1/2 互换（εσF·A_exp·(T_s⁴ − T_c⁴)，A_exp = 总表面 − 接触面积之和），
    多条接触时按接触面积比例分摊，其余 (1 − F) 对天空；块与板的接触面整面导热，其余面全部对天空（F = 0）。
    飞行中或无接触时全部暴露面对天空。
  """

  alias VoxelRegion.Damage
  alias VoxelRegion.MechanismVector, as: V

  @gravity 9.81
  @step_s 0.05
  # 球静置于平面上对该平面的角系数（经典解 1/2）；块与板以整面贴合导热，不计互见辐射。
  @view_factor %{0 => 0.5, 1 => 0.0, 2 => 0.0}
  # 贴面判据（m）：落点 = 命中面 ± 半尺寸，包围盒的贴面只差浮点舍入。
  @touch 1.0e-9
  # 接触面积 = 包围盒投影重叠 × 形状系数：球取内切圆占外切正方形的 π/4，块与板整面。
  @footprint %{0 => :math.pi() / 4, 1 => 1.0, 2 => 1.0}

  @doc "重力加速度（m/s²，Y-up 向下）；弹道与客户端插值共用。"
  def gravity, do: @gravity

  @doc "弹道位置 p(t) = origin + v·t − ½·g·t²·ŷ；`massless` 为 true 时 g = 0（直线飞行，设计 Q17(a)）。"
  def position(origin, velocity, t, massless \\ false)
  def position({x, y, z}, {vx, vy, vz}, t, true), do: {x + vx * t, y + vy * t, z + vz * t}

  def position({x, y, z}, {vx, vy, vz}, t, false),
    do: {x + vx * t, y + vy * t - @gravity * t * t / 2, z + vz * t}

  @doc "弹道瞬时速度 v(t) = v₀ − g·t·ŷ；`massless` 为 true 时保持 v₀（动量切片 3，设计 §8.2）。"
  def velocity(v0, t, massless \\ false)
  def velocity({vx, vy, vz}, _t, true), do: {vx * 1.0, vy * 1.0, vz * 1.0}
  def velocity({vx, vy, vz}, t, false), do: {vx * 1.0, vy - @gravity * t, vz * 1.0}

  @doc "物理体占据观察窗口的宏格（出发点与落点）。"
  def cells(%{origin: origin, rest: rest}), do: Enum.uniq([macro(origin), macro(rest)])

  @doc "所在宏格（中心点所在）。"
  def macro(point), do: point |> Tuple.to_list() |> Enum.map(&floor/1) |> List.to_tuple()

  @doc """
  自眼睛经手边求首个实占用命中（施放时的飞行**预测**）。体素求交使用
  `cast.(起点, 单位方向, 长度, 终点, state)`，解析平面求交可省去终点。返回
  `{nil | {目标, 进入微格} | :unreadable, state}`；`half` 为物理体三轴半尺寸 `{a, b, c}`（落点沿命中面法线外移该轴的半尺寸）。
  返回 `{{:hit, 落点时刻 s, 落点中心, 目标}, state}`；速度为零且眼 → 手无遮挡时 `{{:free, 手边}, state}`；
  眼至手不可读返回 `:unreadable`，抛出后到预计飞行时长 `horizon_s` 为止无命中 `{{:miss, horizon_s}, state}`；某段弦读不出 canonical（回调返回
  `:unreadable`）时预测在该段起点结束 `{{:miss, 该段起点时刻}, state}`。`massless` 为 true 时自手边以 g = 0 直线求交。

  `horizon_s` 只限定预测（与读取闭包同一上界，`World.Structures.flight_horizon_s/4`），不是飞行终点：投掷结构没有射程
  终点（用户 2026-11-26 批准），真实飞行由 `World.Projectiles` 逐段推进到接触、落地或衰竭。
  """
  def trace(eye, hand, velocity, half, horizon_s, state, cast, massless \\ false) do
    {^eye, d, length} = Damage.segment_ray(eye, hand)

    {hit, state} =
      if length > 0, do: cast_chord(cast, eye, d, length, hand, state), else: {nil, state}

    cond do
      hit == :unreadable ->
        {:unreadable, state}

      hit != nil ->
        {target, micro} = hit
        {axis, sign, s} = entry(eye, d, micro)
        point = eye |> advance(d, s) |> put_elem(axis, plane(micro, axis, sign))
        {{:hit, 0.0, rest(point, axis, sign, half), target}, state}

      velocity == {0.0, 0.0, 0.0} ->
        {{:free, hand}, state}

      true ->
        arc(hand, velocity, half, 0, horizon_s, state, cast, massless)
    end
  end

  defp cast_chord(cast, a, d, length, b, state) when is_function(cast, 5),
    do: cast.(a, d, length, b, state)

  defp cast_chord(cast, a, d, length, _b, state), do: cast.(a, d, length, state)

  # 第 i 段弦 [i·Δt, min((i + 1)·Δt, horizon)]；到达预计飞行时长即结束预测。
  defp arc(_hand, _v, _half, i, horizon, state, _cast, _massless)
       when i * @step_s >= horizon - 1.0e-9,
       do: {{:miss, horizon}, state}

  defp arc(hand, v, half, i, horizon, state, cast, massless) do
    t0 = i * @step_s
    t1 = min(t0 + @step_s, horizon)
    a = position(hand, v, t0, massless)
    b = position(hand, v, t1, massless)
    {^a, d, length} = Damage.segment_ray(a, b)

    case cast_chord(cast, a, d, length, b, state) do
      {nil, state} ->
        arc(hand, v, half, i + 1, horizon, state, cast, massless)

      {:unreadable, state} ->
        {{:miss, t0}, state}

      {{target, micro}, state} ->
        {axis, sign, s} = entry(a, d, micro)
        plane = plane(micro, axis, sign)
        t = crossing(hand, v, axis, plane, t0 + s / length * (t1 - t0), massless)
        point = hand |> position(v, t, massless) |> put_elem(axis, plane)
        {{:hit, t, rest(point, axis, sign, half), target}, state}
    end
  end

  # 弦段进入目标格包围盒的面：最大进入参数所在轴（slab 法）；起点已在格内时取 0。
  # 仅在多个真实外露面平票（物理距离差 ≤ 1e-6 m）时优先取竖直 Y 面，避免完整宏格的内部微格横界面或被邻格遮蔽的接缝面抢走真实外表面。
  defp entry(a, d, micro, scale \\ 1.0) do
    {mx, my, mz} = micro

    {:ok, hit} =
      entry_box(a, d, {mx / 8, my / 8, mz / 8}, 1 / 8, scale, fn _, _ -> {:ok, true} end, false)

    hit
  end

  defp entry_box(a, d, lo, size, scale, exposed?, reject_interior?) do
    candidates = for i <- 0..2, elem(d, i) != 0.0, do: {i, near_box(a, d, lo, size, i)}
    {_, max_s} = Enum.max_by(candidates, &elem(&1, 1))

    # 魔法首面禁止起射点严格位于实占包围盒内部（所有运动轴进入参数均 < 0，无正向入口）：
    # 在任何邻格暴露性读取之前直接拒绝，既消除冷/热页读差异，又保证成功命中恒落在正向射线（s ≥ 0）上。
    if reject_interior? and max_s < 0.0 do
      {:error, :cast_obstructed}
    else
      tied =
        Enum.filter(candidates, fn {_, s} ->
          (not reject_interior? or s >= 0.0) and abs(s - max_s) * scale <= 1.0e-6
        end)

      with {:ok, pool} <- filter_exposed_faces(tied, d, exposed?) do
        {axis, s} =
          case Enum.find(pool, fn {i, _} -> i == 1 end) do
            nil -> Enum.max_by(pool, &elem(&1, 1))
            vertical -> vertical
          end

        {:ok, {axis, if(elem(d, axis) > 0, do: 1, else: -1), max(s, 0.0)}}
      end
    end
  end

  # 仅单个非零入口面（光线确从外侧自由空间正向穿过该面）可免检外露性；
  # 零距离单候选（s == 0.0，起点恰贴在公共面上）必须继续经 exposed? 核验外侧邻格，避免把两实心格间的内部接缝当成外表面。
  defp filter_exposed_faces([{_, s}] = single, _d, _exposed?) when s != 0.0, do: {:ok, single}

  defp filter_exposed_faces(tied, d, exposed?) do
    tied
    |> Enum.reduce_while({:ok, [], false}, fn {i, _} = cand, {:ok, open, saw_outside} ->
      sign = if elem(d, i) > 0, do: 1, else: -1

      case exposed?.(i, sign) do
        {:ok, true} -> {:cont, {:ok, [cand | open], saw_outside}}
        {:ok, false} -> {:cont, {:ok, open, saw_outside}}
        :outside_shard -> {:cont, {:ok, open, true}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {:ok, [], true} -> {:error, :outside_shard}
      {:ok, [], false} -> {:error, :cast_obstructed}
      {:ok, open, _} -> {:ok, Enum.reverse(open)}
    end
  end

  defp near_box(a, d, lo, size, i) do
    min_c = elem(lo, i)
    min((min_c - elem(a, i)) / elem(d, i), (min_c + size - elem(a, i)) / elem(d, i))
  end

  # 按目标实际粒度裁定射线入口面：granularity=0 的完整宏格按 1 m 宏格包围盒求交（内部微格横面不是外表面），
  # 其余细分粒度按 0.125 m 微格包围盒求交；起点严格在实占盒内部（无正向入口）或平票面全被实心邻格遮蔽时返回 {:error, :cast_obstructed}。
  def face_hit(a, d, micro, granularity \\ 1, exposed? \\ fn _, _ -> {:ok, true} end)

  def face_hit(a, d, {ux, uy, uz}, 0, exposed?) do
    lo =
      {Integer.floor_div(ux, 8) * 1.0, Integer.floor_div(uy, 8) * 1.0,
       Integer.floor_div(uz, 8) * 1.0}

    scale = VoxelRegion.MechanismVector.norm(d)

    with {:ok, {axis, sign, s}} <- entry_box(a, d, lo, 1.0, max(scale, 1.0e-9), exposed?, true) do
      plane = elem(lo, axis) + if(sign > 0, do: 0.0, else: 1.0)
      point = a |> advance(d, s) |> put_elem(axis, plane)
      {:ok, {point, put_elem({0.0, 0.0, 0.0}, axis, -1.0 * sign)}}
    end
  end

  def face_hit(a, d, {mx, my, mz} = micro, _granularity, exposed?) do
    scale = VoxelRegion.MechanismVector.norm(d)

    with {:ok, {axis, sign, s}} <-
           entry_box(a, d, {mx / 8, my / 8, mz / 8}, 1 / 8, max(scale, 1.0e-9), exposed?, true) do
      point = a |> advance(d, s) |> put_elem(axis, plane(micro, axis, sign))
      {:ok, {point, put_elem({0.0, 0.0, 0.0}, axis, -1.0 * sign)}}
    end
  end

  def rest_on_face({x, y, z}, {nx, ny, nz}, {hx, hy, hz}),
    do: {x + nx * hx, y + ny * hy, z + nz * hz}

  defp plane(micro, axis, sign), do: (elem(micro, axis) + if(sign > 0, do: 0, else: 1)) / 8

  # 弹道穿越命中面的精确时刻：水平轴或无重力时线性（速度分量为 0 则退回弦段估计）；有重力的竖直轴取二次方程中最接近弦段估计的根。
  defp crossing(hand, v, axis, plane, estimate, massless) when axis != 1 or massless do
    va = elem(v, axis)
    if va == 0.0, do: estimate, else: (plane - elem(hand, axis)) / va
  end

  defp crossing({_, y, _}, {_, vy, _}, 1, plane, estimate, false) do
    disc = vy * vy + 2 * @gravity * (y - plane)

    if disc < 0,
      do: estimate,
      else:
        Enum.min_by(
          [(vy - :math.sqrt(disc)) / @gravity, (vy + :math.sqrt(disc)) / @gravity],
          &abs(&1 - estimate)
        )
  end

  defp rest(point, axis, sign, half),
    do: put_elem(point, axis, elem(point, axis) - sign * elem(half, axis))

  @doc """
  一条弦段 a → b 的 canonical 首接触：`{{进入参数（0..1）, 物理体中心落点, 目标}, state}`，无命中为 `{nil, state}`。
  `cast.(起点, 单位方向, {长度, 原始终点}, state)` 将闭端传给微格遍历。
  落点 = 进入面上的交点沿面法线外移该轴半尺寸（同 `trace/8`）。
  """
  def segment(a, b, half, state, cast) do
    {^a, d, length} = Damage.segment_ray(a, b)

    if length == 0.0 do
      {nil, state}
    else
      case cast.(a, d, {length, b}, state) do
        {nil, state} ->
          {nil, state}

        {{target, micro}, state} ->
          # 在原始弦段上直接求比例，闭端命中时分子与分母完全相同。棱边平票仍按米判断。
          delta = VoxelRegion.MechanismVector.sub(b, a)
          {axis, sign, fraction} = entry(a, delta, micro, length)
          point = if fraction == 1, do: b, else: advance(a, delta, fraction)
          point = put_elem(point, axis, plane(micro, axis, sign))
          {{fraction, rest(point, axis, sign, half), target}, state}
      end
    end
  end

  @doc """
  按飞行时长把飞行切成最多 0.05 s 的弹道弦段 `[{t0, t1, a, b}]`（自 `age_s` 到 `ending`）。`s` 带 `origin`、`velocity`、
  `age_s` 与 `massless`（无质量者 g = 0，Q17(a)）。World 的飞行驱动（`World.Projectiles`）沿这些弦段求地形，人物采样后端
  `WorldServer.Movement.Projectile` 沿同一组弦段扫掠人物：两侧弦段同源，命中先后可比。
  """
  def flight_segments(%{massless: massless} = s, ending) do
    Stream.unfold(s.age_s, fn t ->
      if t >= ending - 1.0e-9 do
        nil
      else
        next = min(t + @step_s, ending)

        {{t, next, position(s.origin, s.velocity, t, massless),
          position(s.origin, s.velocity, next, massless)}, next}
      end
    end)
    |> Enum.to_list()
  end

  defp advance({x, y, z}, {dx, dy, dz}, s), do: {x + dx * s, y + dy * s, z + dz * s}

  @doc "总表面积（m²）：球 4πr²；块与板 8(ab + bc + ca)（半尺寸 a、b、c，与报价 `Magic.Cost` 同一几何）。"
  def surface(%{shape: 0, half: {r, _, _}}), do: 4 * :math.pi() * r * r
  def surface(%{half: {a, b, c}}), do: 8 * (a * b + b * c + c * a)

  @doc "包围盒 {低角, 高角}（m）：中心 rest、半尺寸 half。"
  def box(%{rest: {x, y, z}, half: {a, b, c}}), do: {{x - a, y - b, z - c}, {x + a, y + b, z + c}}

  @doc "点 `{px, py, pz}` 是否落在以 `center` 为中心、`half` 为半尺寸的 AABB 内（含边界）。"
  def contains_point?({px, py, pz}, {cx, cy, cz}, {hx, hy, hz}) do
    abs(px - cx) <= hx + @touch and abs(py - cy) <= hy + @touch and abs(pz - cz) <= hz + @touch
  end

  @doc """
  动量切片 3b（C3 结构 ↔ 结构）：飞行体弦段 `a → b`（半尺寸 `half_a`）与目标 AABB（中心 `center_b`、半尺寸 `half_b`）
  的 Minkowski 和扫掠求交（Slab 算法）。
  命中返回 `{fraction, point, normal}`（`fraction ∈ [0, 1]`、`point` 为飞行体中心落点、`normal` 为由目标指向飞行体的单位法线）；
  无命中返回 `nil`。
  """
  def segment_aabb(a, b, {hax, hay, haz}, {cx, cy, cz}, {hbx, hby, hbz}) do
    {ax, ay, az} = a
    {bx, by, bz} = b
    {dx, dy, dz} = {bx - ax, by - ay, bz - az}
    ex = hax + hbx
    ey = hay + hby
    ez = haz + hbz

    axes = [
      {0, ax, dx, cx - ex, cx + ex},
      {1, ay, dy, cy - ey, cy + ey},
      {2, az, dz, cz - ez, cz + ez}
    ]

    result =
      Enum.reduce_while(axes, {0.0, 1.0, nil}, fn {axis, o, d, lo, hi},
                                                  {t_enter, t_exit, hit_face} ->
        cond do
          abs(d) <= 1.0e-12 ->
            if o >= lo and o <= hi, do: {:cont, {t_enter, t_exit, hit_face}}, else: {:halt, :miss}

          true ->
            t1 = (lo - o) / d
            t2 = (hi - o) / d
            {near, far, sign} = if t1 <= t2, do: {t1, t2, -1.0}, else: {t2, t1, 1.0}

            {next_enter, next_face} =
              if near > t_enter, do: {near, {axis, sign}}, else: {t_enter, hit_face}

            next_exit = min(t_exit, far)

            if next_enter > next_exit or next_exit < 0.0 or next_enter > 1.0,
              do: {:halt, :miss},
              else: {:cont, {next_enter, next_exit, next_face}}
        end
      end)

    case result do
      :miss ->
        nil

      {t_enter, _t_exit, hit_face} ->
        point = {ax + dx * t_enter, ay + dy * t_enter, az + dz * t_enter}

        normal =
          case hit_face do
            {0, s} ->
              {s, 0.0, 0.0}

            {1, s} ->
              {0.0, s, 0.0}

            {2, s} ->
              {0.0, 0.0, s}

            nil ->
              # 起点已重叠在扩展盒内：取起点指向外部最浅穿透轴作为法线。
              pen = [
                {ex - abs(ax - cx), {if(ax >= cx, do: 1.0, else: -1.0), 0.0, 0.0}},
                {ey - abs(ay - cy), {0.0, if(ay >= cy, do: 1.0, else: -1.0), 0.0}},
                {ez - abs(az - cz), {0.0, 0.0, if(az >= cz, do: 1.0, else: -1.0)}}
              ]

              pen |> Enum.min_by(&elem(&1, 0)) |> elem(1)
          end

        {t_enter, point, normal}
    end
  end

  @doc """
  线段 `a → b` 与目标 AABB（中心 `center`、半尺寸 `half`）的相交参数区间 `{t_enter, t_exit}`（`0 <= t_enter <= t_exit <= 1`）；
  不相交返回 `nil`。供黏滞场弦段滞留时长计算复用。
  """
  def segment_aabb_interval({ax, ay, az}, {bx, by, bz}, {cx, cy, cz}, {hx, hy, hz}) do
    {dx, dy, dz} = {bx - ax, by - ay, bz - az}

    axes = [
      {ax, dx, cx - hx, cx + hx},
      {ay, dy, cy - hy, cy + hy},
      {az, dz, cz - hz, cz + hz}
    ]

    Enum.reduce_while(axes, {0.0, 1.0}, fn {o, d, lo, hi}, {t_enter, t_exit} ->
      if abs(d) <= 1.0e-12 do
        if o >= lo and o <= hi, do: {:cont, {t_enter, t_exit}}, else: {:halt, nil}
      else
        t1 = (lo - o) / d
        t2 = (hi - o) / d
        next_enter = max(t_enter, min(t1, t2))
        next_exit = min(t_exit, max(t1, t2))

        if next_enter > next_exit or next_exit < 0.0 or next_enter > 1.0,
          do: {:halt, nil},
          else: {:cont, {next_enter, next_exit}}
      end
    end)
  end

  @doc """
  线段 `a → b` 与目标 OBB（中心 `center`、原始半尺寸 `half`、旋转 `nil | {axis, theta_rad}`）的相交参数区间 `{t_enter, t_exit}`；
  不相交返回 `nil`。对旋转盒先反旋转到局部系再复用 `segment_aabb_interval/4`，避免外包盒空角误挡。
  """
  def segment_obb_interval(a, b, center, half, nil),
    do: segment_aabb_interval(a, b, center, half)

  def segment_obb_interval(a, b, center, half, {axis, theta_rad}) do
    a_local = rotate_vec(vec_sub(a, center), axis, -theta_rad)
    b_local = rotate_vec(vec_sub(b, center), axis, -theta_rad)
    segment_aabb_interval(a_local, b_local, {0.0, 0.0, 0.0}, half)
  end

  @doc """
  点 `point` 到 OBB（中心 `center`、原始半尺寸 `half`、旋转 `nil | {axis, theta_rad}`）的最短距离平方（m²）。
  """
  def point_obb_distance_sq(point, center, {hx, hy, hz}, rot) do
    rel = vec_sub(point, center)
    {lx, ly, lz} = if rot, do: rotate_vec(rel, elem(rot, 0), -elem(rot, 1)), else: rel
    dx = max(abs(lx) - hx, 0.0)
    dy = max(abs(ly) - hy, 0.0)
    dz = max(abs(lz) - hz, 0.0)
    dx * dx + dy * dy + dz * dz
  end

  defp vec_sub({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}

  defp rotate_vec({vx, vy, vz}, {kx, ky, kz}, theta) do
    c = :math.cos(theta)
    s = :math.sin(theta)
    one_minus_c = 1.0 - c
    dot = kx * vx + ky * vy + kz * vz
    cx = ky * vz - kz * vy
    cy = kz * vx - kx * vz
    cz = kx * vy - ky * vx

    {
      vx * c + cx * s + kx * dot * one_minus_c,
      vy * c + cy * s + ky * dot * one_minus_c,
      vz * c + cz * s + kz * dot * one_minus_c
    }
  end

  @doc """
  球（半径 `radius`）沿有限线段 `a → b` 扫掠 Y-up 胶囊（中心 `center`、`profile: %{radius, half_height}`），
  返回 `{:ok, fraction}`（`0..1`）或 `:miss`；与 `SceneServer.Movement.ToolHit.sweep/5` 同几何口径，供穿甲余程复判墙后角色。
  """
  def segment_capsule({ax, ay, az}, {bx, by, bz}, radius, {cx, cy, cz}, %{
        radius: pr,
        half_height: ph
      }) do
    r = pr + radius
    h = ph - pr
    dy0 = max(abs(ay - cy) - h, 0.0)
    dx_ab = bx - ax
    dy_ab = by - ay
    dz_ab = bz - az
    len = :math.sqrt(dx_ab * dx_ab + dy_ab * dy_ab + dz_ab * dz_ab)

    cond do
      (ax - cx) * (ax - cx) + dy0 * dy0 + (az - cz) * (az - cz) <= r * r ->
        {:ok, 0.0}

      len <= 1.0e-12 ->
        :miss

      true ->
        {dx, dy, dz} = {dx_ab / len, dy_ab / len, dz_ab / len}
        {x, y, z} = {ax - cx, ay - cy, az - cz}

        cylinder =
          for t <- quad_roots(dx * dx + dz * dz, x * dx + z * dz, x * x + z * z - r * r),
              abs(y + t * dy) <= h,
              do: t

        caps =
          for cap <- [-h, h],
              t <-
                quad_roots(
                  1.0,
                  x * dx + (y - cap) * dy + z * dz,
                  x * x + (y - cap) * (y - cap) + z * z - r * r
                ),
              (cap < 0 and y + t * dy <= -h) or (cap >= 0 and y + t * dy >= h),
              do: t

        case Enum.filter(cylinder ++ caps, &(&1 >= 0.0 and &1 <= len)) do
          [] -> :miss
          hits -> {:ok, Enum.min(hits) / len}
        end
    end
  end

  @doc "同一时间窗内，两端分别扣除胶囊中心，返回相对直线的首次接触比例。"
  def segment_moving_capsule(a, b, r, c0, c1, profile),
    do: segment_capsule(vec_sub(a, c0), vec_sub(b, c1), r, {0, 0, 0}, profile)

  @doc "球与球按相对位移和半径和求首触，包含起点重叠。"
  def segment_moving_sphere(a, b, r, c0, c1, r2) do
    start = vec_sub(a, c0)
    delta = vec_sub(vec_sub(b, c1), start)
    c = V.dot(start, start) - (r + r2) * (r + r2)

    if c <= 0 do
      {:ok, 0.0}
    else
      case quad_roots(V.dot(delta, delta), V.dot(start, delta), c) do
        [t | _] when t >= 0 and t <= 1 -> {:ok, t}
        _ -> :miss
      end
    end
  end

  @doc "线性插值两端位置。"
  def interpolate(a, b, k), do: advance(a, vec_sub(b, a), k)

  @doc "自已提交时刻起按实步推导连续覆盖前缀；出生前无实体，缺失历史不能跨越。"
  def coverage(steps, valid, from, until_us) do
    cursor = min(until_us, max(from, valid))

    Enum.reduce_while(Enum.reverse(steps), {:ok, cursor}, fn {a, b, _, _}, {:ok, c} ->
      cond do
        c >= until_us -> {:halt, {:ok, until_us}}
        a > c -> {:halt, {:gap, c, a}}
        true -> {:cont, {:ok, min(until_us, max(c, b))}}
      end
    end)
  end

  @doc "弹道完整空间包络。穿甲时任一速度分量可随耗能衰减至零，重力仍向下。"
  def flight_box(s, ending) do
    p = position(s.origin, s.velocity, s.age_s, s.massless)
    {vx, vy, vz} = velocity(s.velocity, s.age_s, s.massless)
    dt = ending - s.age_s
    g = if s.massless, do: 0.0, else: @gravity
    peak = if g > 0, do: min(dt, max(0, vy / g)), else: dt
    dy = if s[:piercing], do: min(0, vy) * dt, else: vy * dt

    {V.add(p, {min(0, vx * dt), min(0, dy - g * dt * dt / 2), min(0, vz * dt)}),
     V.add(p, {max(0, vx * dt), max(0, vy * peak - g * peak * peak / 2), max(0, vz * dt)})}
  end

  @doc "比较两个世界轴空间包络，包含代理半径。"
  def intersects?({a, b}, {c, d}, r), do: overlaps?(a, b, c, d, r)

  @doc "追踪目标按同一生命与已绑定身份匹配。g5 只携带生命时由调用方要求唯一在场身份。"
  def tracked?(
        %{id: id, life_generation: life} = track,
        %{id: id, life_generation: life} = target
      ),
      do: not is_map_key(track, :identity) or track.identity == target.identity

  def tracked?(_, _), do: false

  @doc "目标宽相包络半径。"
  def extent(%{kind: :vehicle, radius_m: r}), do: r
  def extent(target), do: target.profile.half_height

  @doc "将目标投影到已确认的指定时刻，零步和历史缺口不产生姿态。"
  def at_time(target, us) do
    Enum.find_value(target.trajectory, fn {u, v, a, b} ->
      if u <= us and us <= v do
        Map.merge(target, %{
          position: interpolate(a, b, (us - u) / (v - u)),
          velocity: V.scale(vec_sub(b, a), 1.0e6 / (v - u))
        })
      end
    end)
  end

  @doc "实步和弦段只在共同时间窗求交；穿甲候选另按整段空间筛选。"
  def target_windows(segments, origin_us, r, target) do
    radius = r + extent(target)
    valid = (target.valid_from_us - origin_us) / 1.0e6

    for {start, stop, c, d} <- target.trajectory,
        u0 = (start - origin_us) / 1.0e6,
        u1 = (stop - origin_us) / 1.0e6,
        {t0, t1, a, b} <- segments,
        lo = max(valid, max(t0, u0)),
        hi = min(t1, u1),
        lo < hi,
        p0 = interpolate(a, b, (lo - t0) / (t1 - t0)),
        p1 = interpolate(a, b, (hi - t0) / (t1 - t0)),
        c0 = interpolate(c, d, (lo - u0) / (u1 - u0)),
        c1 = interpolate(c, d, (hi - u0) / (u1 - u0)),
        overlaps?(p0, p1, c0, c1, radius),
        do: {lo, hi, p0, p1, c0, c1, V.scale(vec_sub(d, c), 1.0e6 / (stop - start))}
  end

  defp overlaps?(a, b, c, d, r) do
    Enum.all?(0..2, fn i ->
      min(elem(a, i), elem(b, i)) - r <= max(elem(c, i), elem(d, i)) and
        max(elem(a, i), elem(b, i)) + r >= min(elem(c, i), elem(d, i))
    end)
  end

  @doc "初段与穿甲余程共用同窗窄相，返回首触时长、弹心与目标接触时位置。"
  def target_hit(windows, r, target) do
    hits =
      for {lo, hi, a, b, c, d, velocity} <- windows,
          {:ok, f} <- [
            case target do
              %{kind: :vehicle, radius_m: radius} -> segment_moving_sphere(a, b, r, c, d, radius)
              _ -> segment_moving_capsule(a, b, r, c, d, target.profile)
            end
          ],
          do:
            {lo + (hi - lo) * f, interpolate(a, b, f),
             Map.merge(target, %{position: interpolate(c, d, f), velocity: velocity})}

    Enum.min(hits, fn -> nil end)
  end

  @doc "初段与穿甲余程的统一代理比较；同时接触优先船体阻挡。"
  def first_target(candidates, radius, origin_us) do
    hits =
      for {target, windows} <- candidates,
          {t, point, contact} <- [target_hit(windows, radius, target)] do
        {t,
         Map.merge(contact, %{impact_time_us: origin_us + round(t * 1.0e6), impact_point: point})}
      end

    Enum.min_by(hits, fn {t, target} -> {t, target[:kind] != :vehicle, target.id} end, fn ->
      nil
    end)
  end

  @doc "球体弦段需要的完整三维 L0 走廊，点弹保持原闭端 DDA。"
  def sphere_regions(a, b, r) when r == 0, do: Damage.segment_regions(a, b)

  def sphere_regions(a, b, r) do
    cells(a, b, r, VoxelRegion.Spatial.region_size(), [], fn cell, acc -> [cell | acc] end)
    |> Enum.reverse()
  end

  @doc "用同一个球盒求交器枚举真正触及的片外宏格，剔除仅包围盒相交的角格。"
  def border_cells(bounds, a, b, r) do
    delta = vec_sub(b, a)

    cells(a, b, r, 1, [], fn cell, acc ->
      if VoxelRegion.ShardBounds.owns_cell?(bounds, cell) do
        acc
      else
        case sphere_box(a, delta, r, cell, 1) do
          nil -> acc
          f -> [{f, cell} | acc]
        end
      end
    end)
  end

  @doc "球心沿弦段扫过实占微格的首触，返回比例、球心和占用目标。零半径沿用中心线 DDA。"
  def segment_sphere(a, b, shape, state, _at, cast) when is_tuple(shape) or shape == 0 do
    half = if is_tuple(shape), do: shape, else: {0, 0, 0}
    segment(a, b, half, state, cast)
  end

  def segment_sphere(a, b, r, state, at, _cast) do
    width = 1 / VoxelRegion.Spatial.micro_resolution()
    delta = vec_sub(b, a)

    cells(a, b, r, width, {nil, state}, fn cell, {best, s} ->
      {target, s} = at.(cell, s)

      if target do
        case sphere_box(a, delta, r, V.scale(cell, width), width) do
          t when is_number(t) and (best == nil or t < elem(best, 0)) ->
            {{t, advance(a, delta, t), target}, s}

          _ ->
            {best, s}
        end
      else
        {best, s}
      end
    end)
  end

  # 逐主轴格层裁剪弦段，再扩展其余两轴；每个 XYZ 只访问一次，长斜线不枚举全包围盒。
  defp cells(a, b, r, w, acc, visit) do
    delta = vec_sub(b, a)
    i = Enum.max_by(0..2, &abs(elem(delta, &1)))
    j = rem(i + 1, 3)
    k = rem(i + 2, 3)
    x = elem(a, i)
    v = elem(delta, i)
    range = fn x, y -> (ceil((min(x, y) - r) / w) - 1)..floor((max(x, y) + r) / w) end

    for slab <- range.(x, elem(b, i)), reduce: acc do
      acc ->
        {lo, hi} =
          if v == 0 do
            {a, b}
          else
            t = (slab * w - r - x) / v
            u = ((slab + 1) * w + r - x) / v
            {advance(a, delta, max(0, min(t, u))), advance(a, delta, min(1, max(t, u)))}
          end

        for y <- range.(elem(lo, j), elem(hi, j)),
            z <- range.(elem(lo, k), elem(hi, k)),
            reduce: acc do
          acc -> visit.({0, 0, 0} |> put_elem(i, slab) |> put_elem(j, y) |> put_elem(k, z), acc)
        end
    end
  end

  # 穿越任一盒面时最近点的分区才会改变。分区内只累加落在盒外的轴，
  # 一、二、三轴分别对应面、棱、顶点，距离平方为 A t² + 2B t + C。
  @doc "局部球心相对弦扫过立方格，返回首触比例或 nil。"
  def sphere_cell(a, b, r, center, width) do
    h = width / 2
    sphere_box(a, vec_sub(b, a), r, vec_sub(center, {h, h, h}), width)
  end

  defp sphere_box(a, d, r, low, w) do
    axes = for i <- 0..2, do: {elem(a, i) - elem(low, i), elem(d, i)}
    cuts = for {x, v} <- axes, v != 0, face <- [0, w], t = (face - x) / v, t > 0 and t < 1, do: t

    [0.0, 1.0 | cuts]
    |> Enum.sort()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn [lo, hi] ->
      {aa, bb, cc} =
        Enum.reduce(axes, {0.0, 0.0, -r * r}, fn {x, v}, {aa, bb, cc} = acc ->
          mid = x + v * (lo + hi) / 2

          if mid < 0 or mid > w do
            e = x + v * lo - if(mid < 0, do: 0, else: w)
            {aa + v * v, bb + e * v, cc + e * e}
          else
            acc
          end
        end)

      if cc <= 0 do
        lo
      else
        case quad_roots(aa, bb, cc) do
          [t | _] when t >= 0 and t <= hi - lo -> lo + t
          _ -> nil
        end
      end
    end)
  end

  defp quad_roots(a, b, c) do
    disc = b * b - a * c

    if a == 0.0 or disc < 0.0,
      do: [],
      else: [(-b - :math.sqrt(disc)) / a, (-b + :math.sqrt(disc)) / a]
  end

  @doc "接触候选宏格：包围盒覆盖或贴面的全部宏格（热内核的种子与接触查找范围）。"
  def span(body) do
    {lo, hi} = box(body)
    [xs, ys, zs] = for i <- 0..2, do: floor(elem(lo, i) - @touch)..floor(elem(hi, i) + @touch)//1
    for x <- xs, y <- ys, z <- zs, do: {x, y, z}
  end

  @doc """
  与一个实占用盒 `{低角, 高角}` 的接触：`{面积 m², 法向轴}`，不接触为 nil。任一轴分离即不接触；贴面或重叠时取重叠最小的轴
  为法向（贴面时该轴重叠为 0），面积 = 其余两轴重叠 × 形状系数。
  """
  def contact(body, other) do
    {lo, hi} = cube = box(body)
    {blo, bhi} = other

    {depth, axis} =
      for(i <- 0..2, do: min(elem(hi, i), elem(bhi, i)) - max(elem(lo, i), elem(blo, i)))
      |> Enum.with_index()
      |> Enum.min()

    area = VoxelRegion.ThermalGeometry.overlap(cube, other, axis) * @footprint[body.shape]
    if depth >= -@touch and area > 0, do: {area, axis}
  end

  @doc """
  热内核外部节点元组 `{T, 1, 1, C, k_s, 1e6, 对流暴露面积, 0, 0, true}`（耐热阈值 1e6 K 使 HP 恒不变；无功率、无源余能、
  恒为活动种子）；`contact` 为本段全部接触面积之和（接触面不对流）。
  """
  def node(body, temperature, capacity, conductivity, contact),
    do:
      {temperature, 1.0, 1.0, capacity, conductivity, 1.0e6, max(surface(body) - contact, 0.0),
       0.0, 0.0, true}

  @doc "沿法向轴 `axis` 的一条接触边导热 G = A / (h / k_s + d / k_o)（W/K）；任一导热率为 0 时不导热。"
  def conductance(body, axis, conductivity, other_k, other_half, area),
    do:
      if(conductivity == 0 or other_k == 0,
        do: 0.0,
        else: area / (elem(body.half, axis) / conductivity + other_half / other_k)
      )

  @doc """
  辐射项 {与全部接触节点互换的 εF·A_exp 合计, 对天空 ε(1 − F)·A_exp}；`contact` 为接触面积之和，为 0 时全部对天空。
  互换项由调用方按各接触面积比例分摊；ε 取热环境发射率。
  """
  def radiation(body, emissivity, contact) do
    if contact > 0 do
      exposed = max(surface(body) - contact, 0.0)
      f = @view_factor[body.shape]
      {emissivity * f * exposed, emissivity * (1 - f) * exposed}
    else
      {0.0, emissivity * surface(body)}
    end
  end
end
