defmodule VoxelRegion.World.Structures do
  @moduledoc """
  全局系统功能（魔法 v2 切片 4c）：World 持有的运行中结构——物理体、线上记录、持久化与每拍步进的编排。

  决策稿 `docs/10-active/magic/2026-11-26-p1-closure-slices4-8.md` §2、§4（Q4-3 终止记录、Q4-4 状态增量、Q4-5 每人 6 个、
  Q4-7 显式字段 map、Q4-8 热账按去向、Q4-9 整数拍号）；设计 TheWorldBook `docs/2026-11-19-glyph-composition-game-design.md`
  §5.1–5.5、§5.8、§5.9、§11.1–11.3、§12.1 更正 3。

  ## 真值与分工

  - 结构的储能、欠账与规则状态归纯值 `Magic.Structure`（整数 mJ / 1e-6）；本模块只编排：取读数、调用 `step/4` 与
    `respond/3`、执行它返回的请求、记账、产出线上记录。
  - 每个结构在 `thermal.structures` 里是一个条目 `%{structure: %Structure{}, body: 物理体, wire: 最近一次的动态字段}`：
    - 物理体（形状、三轴半尺寸、质量、锚、`ends_on_contact`、运动学弹道与接触格）施放时由程序与当时的世界求出，此后不变；
      几何规则在 `Magic.Semblance`。
    - `wire` 是最近一次出生或步进算出的线上动态字段（`Structure.wire/1` 加 World 判定的飞行位），只用于 Q4-4 的
      “步进前后分箱比较”与观察快照，不是“上次发送值”。
  - 热提交拍号 `thermal.commit_tick`（Q4-9）：有结构参与的热提交每完成一次 +1；结构的第 k 拍即拍号 `born_tick + k`。
    没有结构时拍号不推进也不出现（它的唯一读者是结构；无魔法的世界热状态因此与引入结构前逐位相同）。冷重启从持久化的
    拍号继续，不补算（设计 §5.9）；积压冻结时热提交不开始，结构随之冻结（§5.8）。

  ```mermaid
  flowchart LR
    C[World.Casting 结算] -->|new/4 + 物理体| E[thermal.structures]
    T[World.Thermal 热提交] -->|落地的热结构 = 受限外部节点| K[voxim_thermal]
    K -->|本拍净热、连上的导热边| T
    T -->|settle：按 id 升序| S[Structures.tick/4]
    S -->|step/4 → respond/3| E
    S -->|沉积请求 → 有限热源 / 辐射账| T
    S -->|structures + structure_states| B[热事务 → PropertyBatch]
    S -->|本拍终止 → 释放事件| Q[thermal.structure_releases]
    P[投射物提交点<br/>land / hit_body / deliver / dissipate] -->|终止 → 释放事件| Q
    Q -->|下一热拍拍首取走：第 6 步剂量| S
    S -->|E ≥ 25 kJ 的释放 → bursts| B
    P -->|E ≥ 25 kJ 的释放 → bursts| B
  ```

  ## 能量爆发（Hello 49，决策稿 `docs/10-active/magic/2026-11-29-burst-event-hello49.md`）

  每次终止的释放经同一个私有入口 `release/6`：除了追加上节的剂量事件，还按 `World.Bursts` 判定是否爆发（只看释放能量，
  与终止类型无关）。爆发随终止记录放进同一笔事务的 `bursts` 字段，客户端在同一个 PropertyBatch 里同时收到终止事件与
  爆发；爆发只广播，不落盘（`World.Log.broadcast_only/0`）、不进完整快照。可观测：每次终止一行
  `voxel_burst source=structure sid cid emitted=true|false …`。

  ## 持久化（Q4-7）

  带 `thermal` 的日志按 id 写结构增量；页切点和旧检查点用 `persisted_thermal/1` 写完整显式字段 map（`Structure.to_record/1` 与物理体、
  动态字段的普通 map），World 启动恢复后 `restore/1` 一次校验并换回运行值（`Structure.from_record/2`），同时核对
  `last_tick = commit_tick`（每次提交都步进全部结构，所以这是恢复时必须成立的不变量）。待生效的终止释放队列
  `thermal.structure_releases`（下节）是普通 map 的列表，随同一份 `thermal` 落盘；为空时不写这个键，所以没有魔法的世界
  `thermal` 与引入它之前逐位相同；恢复时 `restore/1` 一并校验一次。

  ## 终止释放剂量：下一热拍生效（决策稿 §11.3 #6，用户 2026-11-26 裁定；设计 §5.5 P3-9）

  设计 §5.5：任何结构终止时，对 3 m 内每个其他结构施加剂量 Δdebt = D0·P·(1 + κx²)·a_X·k_rel·(E/1 kJ)·(1 − d/3 m)²
  （`Structure.step/4` 第 6 步，不计入 `debt_int`）。World 的编排：

  - 每次终止——热拍内（`step_one/10`）、投射物提交点的〈遇〉→〈散〉（`land/5`；`hit_body/5` 触发时先冻结交付，读数丢失时
    停住，都不是终止）、冻结交付的接纳结果（`deliver/3`）、飞行散解（`dissipate/3`，含冷重启恢复时的散解）——产生一条
    释放事件，追加到 World 唯一的待生效队列 `thermal.structure_releases`（本模块拥有；不给每个目标各存一份收件箱）。
  - 下一次结构热拍的第 6 步，按拍首位置（与邻居项、干预场同一快照）对**全部**运行中结构计算剂量，用完清空。连锁因此在
    下一拍发生，每拍一跳；结果与施放先后、结构 id 无关。
  - 收件人只限释放时已经存在的结构（id 的创建事务序号 ≤ 释放时的事务序号）；冻结交付中的结构不受剂量（与冻结语义、
    干预场一致）；作用于他人结构先过 `MmoContracts.Harm`（释放者施放时的战斗范围，与干预场同一判定）。
  - 结构全部移出时队列一并删除，不留残余；可观测：生效那一拍每条事件一行 `voxel_structure_release sid cid tick energy_mj
    targets doses=[{目标, 距离, 是否准许}]`。

  依据（已核对原文）：Robert Nystrom《Game Programming Patterns》Double Buffer 一章
  （<https://gameprogrammingpatterns.com/double-buffer.html>）——就地更新时 “an actor may respond to being slapped in either
  the same frame as the slap or in the next frame based entirely on how the two actors happen to be ordered on the stage”，
  双缓冲后 “an actor will only see a slap in the frame after it was actually slapped”、“the actors will behave the same no
  matter their order in the stage’s array”；Box2D v3 文档 Simulation 页（<https://box2d.org/documentation/md_simulation.html>）
  ——事件在时间步之后缓冲给出（“Sensor events are available after every call to b2World_Step()”），用户改动在下一步处理
  （“User operations may cause overlaps to begin or end. These are processed the next time step.”）。这里只用一个队列而不是
  整份状态双缓冲：拍内其余输入（邻居项、干预场）本来就取拍首快照，只有释放是拍内新产生、要跨结构传播的量。“恰好延迟一个
  热拍”（0.5 s）是本项目的取舍：同拍生效只能按某种处理顺序，结果取决于施放先后（原实现即如此）。退出条件：设计方要求同拍
  连锁（例如需要在一拍内传多跳）时，改为拍内迭代到不动点，并重新定义处理顺序无关性。

  ## 沉积去向与保护区（设计 §5.5 释放形态、§12.1 更正 3、Q4-8）

  请求里的热（泄漏批量沉积、终止释放、动能）只能落进结构的接触格：施放时射线命中、落地后仍是同一未细分热节点、且施法者
  此刻对它可写（执行时复核持有者，`Access.writable?/3`）。否则（手边悬空、飞行中、接触格已变、他人保护区）全部计入灵炁
  辐射账，不写任何格。热份额按端口温度上限沉积：每格至多加热到 T_port，余下计入辐射账（§5.2）。

  ## 实现决策（决策稿 §11.3 收口，理由见该表）

  - 所在格温度：落地且有接触格时取接触格温度，否则取中心所在格（实占用格取其温度，空气取气候区温度）；
    泄漏沉积阈值用接触格热容，没有接触格时为 0（每拍沉积，热半落不进格即计入辐射）。（§11.3 #4）
  - 邻居项的 P_leak 取邻居拍首的运行损耗 `Structure.running_loss_w/3`（与处理顺序无关）。（§11.3 #5）
  - 邻近终止释放剂量：下一热拍按拍首位置作用于释放时已存在的全部运行中结构（见上节）。（§11.3 #6）
  - 〈散〉的线上事件按触发它的规则：读〈遇〉的记 live 2，其余记 live 6（Q4-W3）。（§11.3 #10）

  ## 触发预算与热节点休眠（切片 7，规则在 `World.MagicAdmission`）

  - 每拍拍首按（首次推迟拍号, id）为推迟队列预占预算，步进时先执行本结构的预占项，再为新触发取预算，取不到的写进条目
    `deferred`（随持久化）。投射物提交点上的〈遇〉触发不计入每拍预算。
  - 已落地的热结构拍末判平静，条目 `calm` 记连续平静拍数，达到 2 拍即休眠：不进热内核（`heat_nodes/1` 按当前接触温度
    复核唤醒）、线上 status 位 `:asleep`。还在等首次导热边的〈遇〉结构另有一条唤醒：接触开始即唤醒（见下节）。

  ## 〈遇〉：静止结构的首次导热边（决策稿 §11.3 #16；设计 §5.4〈遇〉行、§2.3 `cond.contact`、§13 #10）

  〈遇〉有两个求值点：投射物提交点的命中端点（`land/5`、`hit_body/5`），以及热拍中本节点首次出现导热边。后者的语义
  （用户 2026-11-26 裁定 ①②③）：

  - 导热边即热内核的接触边：与世界节点（实体、液体、细分构件；受保护区或气候区边界不连边的不算）或人物组织块
    （身体报告触碰结构）相连的边；互见辐射、对天空与对流不算。`World.Thermal` 每次内核调用记下连上边的结构与对端种类，
    提交末交给 `tick/4`。
  - 一生只算一次：条目 `conducted` 记“已出现过”，随持久化；之后边断开再出现、换了对端都不算。出生时就贴着的边（〈附〉贴在
    格面上）在第 1 拍算首次（②）。投射物落地或命中与之后的首次导热边各算一次（③），`land/5`、`hit_body/5` 不因此改变。
  - 读数丢失不消费接触（设计 §5.4 R5）：由 `Structure` 的读数待决保持到下一拍，这里只在首次那一拍给 `contact: true`。
  - 接触开始即唤醒（①）：还在等首次导热边的休眠〈遇〉结构，此刻有世界接触候选或有人物碰到（`touchable/1`）就唤醒，当拍连上
    边。依据 Box2D v2.4.1 `src/dynamics/b2_contact.cpp` `b2Contact::Update`（接触由无到有时 `SetAwake(true)` 两端）。
  - 触发后走热拍既有路径：计入每拍触发预算，〈散〉以 live 2 终止，释放只落进接触格（无接触格时计入辐射账）。
  - 可观测：`voxel_structure_contact sid cid tick peers=cell|body|body,cell woke`（首次导热边那一拍一行）。

  ## 干预场与施法者处剂量（切片 6，决策稿 §6.1；设计 §5.3 第 0′ 步、§7.3）

  每拍在任何结构步进之前，用拍首状态取齐全部干预场：发出者（带〈乱〉、本拍预付存续 t_eff > 0）对半径内其余运行中结构给出
  `Structure.disruption_field/4`（含施法者自己的其他结构，不含发出者自身 R2，不含冻结交付中的结构）；作用于他人结构前按发出者
  施放时的战斗范围（物理体 `combat_scope`）判 `MmoContracts.Harm`（Q6-3、设计 §14.0 Q7）。同一拍给前摇中的施法者累计
  “单位精度、零装载”的扰乱量（`Structure.windup_dose/2`），首次达到 `runtime.windup_interrupt_dose` 时通知前摇 owner（Player，
  落地稿 D7），由它打断。场与剂量只依赖发出者拍首状态，与处理顺序无关。

  ## 飞行（切片 5，决策稿 §5、§14 用户答复）

  - 带初速的结构出生即在飞行（物理体 `flight = %{age_s, source}`），由 `World.Projectiles` 按墙钟 50 ms 拍逐段推进
    （设计 §5.8）；施放时的弹道求交只作线上记录里的预测，长度到报价推导的预计飞行时长为止（`flight_horizon_s/4`）。
    所有投掷结构都没有射程终点（用户 2026-11-26 批准）：无质量者直线匀速、有质量者按弹道，直到接触、落地或飞行中衰竭；
    射程与距离衰减都由能量账推导，目录 `limits.range_m` 只作施法域（形成位置、准星、〈附〉格面）。
  - 显式传输单包由投射物时钟按微格内实距和实际时长结算，不采样人物、不参与机械碰撞。
    传输与解码时仅同步热拍号，显现后从当前拍开始计时。
  - 普通投掷飞行中照常在热拍步进（不进热内核），位置取已推进到的飞行时长；在飞行中终止（衰竭、〈满〉〈时〉触发等）就地释放，
    终态快照的落点即该位置，释放落不进格、计入辐射账。
  - 投射物提交点（`land/5`、`hit_body/5`、`deliver/3`、`dissipate/3`）：动能经 `settle_kinetic/1` 在命中格沉积，〈遇〉按
    `last_tick + 1` 求值（含读数丢失），〈散〉在同一提交点 `respond/3` 结算；人物命中冻结交付，等 Player 接纳后终止。
    落地留下的热结构之后在热拍里出现首次导热边时，〈遇〉再求值一次（见上节，裁定 ③）。
  - 已定（决策稿 §11.3）：Q5-3 命中时不补记不足一拍的维持费（差额随释放入账；实现决策 #13）；离开 World 能读出
    canonical 的范围时以 live 3 散解（实现决策 #14，`World.Projectiles` moduledoc）；人物命中读数丢失时停在命中点而不是
    穿过（手感项，8b 实跑请用户确认，#28）。
  """
  require Logger
  alias MmoContracts.Voxel.{Codec, SolidCollider}
  alias VoxelRegion.{Access, Damage, ShardBounds}
  alias VoxelRegion.Magic.{Catalog, CouplingProgram, Momentum, Semblance, Structure}
  alias VoxelRegion.Magic.Program.Group
  alias VoxelRegion.World.{Bursts, MagicAdmission, Projectiles, Supply, Thermal, Tools, Volley}
  import VoxelRegion.World.Canonical

  # 空间网格边长（m）：每拍开始建一次，邻居查找只看相邻 27 格（设计 §5.3 第 1 步“8 m 空间网格”）。
  @grid_m 8.0
  # 账目科目（整数 mJ；舍入残差为浮点 mJ），决策稿 §4.2 按去向记（Q4-8）。
  # 切片 5 加 `structure_body_mj`：人物命中时进入目标组织的能量（Q5-2），按去向与进格的释放分列。
  @accounts [
    :structure_created_mj,
    :structure_transfer_in_mj,
    :structure_transfer_out_mj,
    :structure_heat_in_mj,
    :structure_gravity_work_mj,
    :structure_light_mj,
    :anima_radiated_mj,
    :structure_leak_heat_mj,
    :structure_released_mj,
    :structure_body_mj,
    :structure_mech_work_mj,
    :structure_feed_mj,
    :chain_paid_mj,
    :chain_waste_mj,
    :chain_loss_mj,
    :chain_absorbed_mj,
    :projectile_absorbed_mj,
    :feed_collapses
  ]

  @doc "账目科目（整数 mJ），观察快照与热提交日志按这张表列出；另有浮点 `structure_rounding_mj`。"
  def accounts, do: @accounts

  @doc "运行中结构（id => 条目）；无热环境时为空。"
  def all(%{thermal: nil}), do: %{}
  def all(%{thermal: thermal}), do: Map.get(thermal, :structures, %{})

  @doc "热提交拍号（Q4-9）：最近一次完成的热提交；没有提交过为 0。"
  def commit_tick(%{thermal: thermal}), do: Map.get(thermal, :commit_tick, 0)

  @body_anchor 2

  @doc "全部结构的存量（mJ）：账目闭合式的 Δstored 项。"
  def stored_mj(structures),
    do:
      Enum.sum(
        for {_, %{structure: s}} <- structures,
            do: s.e_op_mj + s.e_th_mj + s.kinetic_mj + s.pending_leak_mj
      )

  # ---------------------------------------------------------------------------
  # 物理体（施放时求出）
  # ---------------------------------------------------------------------------

  @doc "连施生成通路与出手共用眼点至天顶的预测段，遇阻或不可读均拒绝。"
  def volley_path(state, eye, origin) do
    zero = {0.0, 0.0, 0.0}

    case formation_trace(state, eye, origin, zero, zero, 0.0, false) do
      {{:free, _}, next} -> {:ok, next}
      {_, next} -> {:error, :cast_obstructed, next}
    end
  end

  # 分片是 XZ 半开矩形，眼与生成格同属本片即覆盖整条线段（含零长段）。
  defp owns_formation?(state, eye, origin) do
    bounds = state[:shard_bounds]

    ShardBounds.owns_cell?(bounds, Semblance.macro(eye)) and
      ShardBounds.owns_cell?(bounds, Semblance.macro(origin))
  end

  defp formation_trace(state, eye, origin, velocity, half, horizon, massless) do
    if owns_formation?(state, eye, origin) do
      Semblance.trace(eye, origin, velocity, half, horizon, state, &predict_cast/5, massless)
    else
      {:outside_shard, state}
    end
  end

  @doc "按起手锁定的方向与锚点生成结构。〈附〉直接沿冻结命中面的法线外移半尺寸，弹道按当前世界预测。"
  def launch(state, actor, request, %Group{} = group, effect, quote, %Catalog{} = catalog) do
    direction = Volley.direction(group, effect, request.direction)
    eye = actor.eye
    shape = launch_shape(group, direction)
    has_contact? = has_contact_coupling?(group)
    half = half(shape)
    massless = shape["mass_g"] == nil
    velocity = throw_velocity(group, quote, direction)

    horizon = fn {_, y, _} = point ->
      duration = flight_horizon_s(quote, velocity, massless, drop_m(actor, y))
      Projectiles.prediction_horizon(state[:shard_bounds], point, velocity, duration)
    end

    case group.form_anchor.id do
      anchor when anchor in ["anchor.volley", "anchor.halo", "anchor.sphere"] ->
        target = effect.target

        # 生成点来自 World 锁定的连施阵列（天顶圆盘 / 背后竖直阵 / 目标球壳），眼点至该点不可穿墙。后续飞行走普通结构的首碰路径。
        duration = horizon.(target)

        {trace, state} =
          formation_trace(state, eye, target, velocity, half, duration, massless)

        case trace do
          {:hit, t, _, _} when t == 0 -> {:error, :cast_obstructed, state}
          # 半开下界向外发射时，本片预测时长恰为零，仍须交给飞行驱动。
          reason when reason in [:outside_shard, :unreadable] -> {:error, :cast_obstructed, state}
          {:miss, t} when t == 0 and duration > 0 -> {:error, :cast_obstructed, state}
          _ -> {:ok, launch(trace, target, velocity, massless), state}
        end

      "anchor.body" ->
        {:ok, launch({:free, actor.position}, eye, velocity, massless), state}

      "anchor.hand" when is_map_key(effect, :transmit) ->
        origin = hand_point(actor, direction)

        if owns_formation?(state, eye, origin) do
          rest = Semblance.rest_on_face(effect.site, effect.normal, half)
          delta = vec_sub(rest, origin)
          speed = catalog.infowave.speed_mps
          velocity = VoxelRegion.MechanismVector.scale(unit_velocity(delta, direction), speed)

          wave = %{
            target: effect.target,
            speed: speed,
            mode: effect.transmit["compactness"],
            anchor_lost: false,
            prop_mj: 0,
            maint_mj: 0
          }

          {:ok,
           %{
             origin: origin,
             rest: rest,
             velocity: velocity,
             flight_s: vec_norm(delta) / speed,
             contact: nil,
             infowave: wave
           }, state}
        else
          {:error, :cast_obstructed, state}
        end

      "anchor.hand" ->
        # 静止承力结构（如随身护盾）沿施法者水平面朝方向在正前方展开并贴齐脚下地面，
        # 避免必须低头找地板、刷进角色胶囊或下半截沉入地底；其他手边结构保持原有手边点。
        hand =
          if has_contact? and velocity == {0.0, 0.0, 0.0},
            do: standing_front_point(actor, direction, half),
            else: hand_point(actor, direction)

        case formation_trace(state, eye, hand, velocity, half, horizon.(hand), massless) do
          {reason, next} when reason in [:outside_shard, :unreadable] ->
            {:error, :cast_obstructed, next}

          {trace, next} ->
            {:ok, launch(trace, hand, velocity, massless), next}
        end

      "anchor.surface" ->
        %{site: site, normal: normal, target: hit} = effect
        point = Semblance.rest_on_face(site, normal, half)

        if ShardBounds.owns_cell?(state[:shard_bounds], Semblance.macro(point)) do
          # 〈附〉上的〈投〉自格面点抛出（已定：实现决策，见决策稿 §11.3 #8）；无〈投〉时静止在格面上，接触即目标格。
          {trace, state} =
            Semblance.trace(
              point,
              point,
              velocity,
              half,
              horizon.(point),
              state,
              &predict_cast/5,
              massless
            )

          launch =
            case trace do
              {:free, _} ->
                %{
                  origin: point,
                  velocity: velocity,
                  flight_s: 0.0,
                  rest: point,
                  contact: contact(hit)
                }

              trace ->
                launch(trace, point, velocity, massless)
            end

          {:ok, launch, state}
        else
          {:error, :cast_obstructed, state}
        end
    end
    |> then(fn
      {:ok, launch, state} ->
        launch =
          launch
          |> Map.put(:direction, direction)
          |> attach_track_target(group, request)

        {:ok, launch, state}

      error ->
        error
    end)
  end

  @doc "返回结构组内 `move.track` 符号的转向速率（deg/s），未带则返回 `nil`。"
  def track_turn_deg_per_s(%Group{motion: motion}) do
    Enum.find_value(motion, fn
      %{id: "move.track", params: %{"turn_deg_per_s" => rate}} -> rate
      _ -> nil
    end)
  end

  @doc "结构程序是否包含任意带 `move.track` 跟踪转向符号的结构组。"
  def has_track?(%VoxelRegion.Magic.Program{kind: :structure, groups: groups}),
    do: Enum.any?(groups, &(track_turn_deg_per_s(&1) != nil))

  def has_track?(_), do: false

  defp attach_track_target(launch, group, request) do
    case {track_turn_deg_per_s(group), request} do
      {rate, %{granularity: 5, owner: {target_id, 0}, incarnation: target_life}}
      when is_number(rate) and rate > 0 and is_integer(target_id) and target_id > 0 and
             is_integer(target_life) and target_life > 0 ->
        Map.put(launch, :track_target, %{
          id: target_id,
          life_generation: target_life,
          turn_rad_per_s: rate * :math.pi() / 180.0
        })

      _ ->
        launch
    end
  end

  @doc """
  预计飞行时长 T（s，纯函数）：施放时的弹道预测（`launch/7`）与读取闭包（`flight_plan/6` → `World.Projectiles.corridor_keys/2`）
  共用的上界，由报价推导（用户 2026-11-26 批准：投掷结构没有射程终点，射程与距离衰减由能量账推导，`limits.range_m`
  只作施法域）。T 不是飞行终点——真实飞行到接触、落地或衰竭为止，超出 T 的弦段由飞行驱动的页闸按段装入。

  - 整拍寿命：T_life = (⌊life_s / Δ⌋ + 1)·Δ，Δ = 热拍长 0.5 s，life_s 是报价的能量切片求积寿命。理由：维持在热拍上
    整拍扣费，drain 随储能升高，拍首储能扣整拍只会比连续积分更早耗尽，所以衰竭拍号 k ≤ ⌊life_s/Δ⌋ + 1；出生后第一个
    热拍在墙钟 (0, Δ] 内到来，第 k 拍不晚于 k·Δ。法杖光弹一族（〈蓄〉1296–4095 J 与 4.1–41 kJ 共 2862 个取值）用真实
    `Cost.quote_structure/3` + `Structure.step/4` 逐拍核对，k 均不超过该界（决策稿 §14 切片 5b）。
  - 有质量（按弹道，Q17(a)）：T = min(T_life, t_fall)，t_fall = (v_y + √(v_y² + 2·g·D))/g 是弹道中心自出发点下降 D 的时刻
    （抛体落到低于出发点 D 的水平面的标准解，g = 9.81 m/s²）；D = 出发点高出施法者脚下支撑格底面的高度、至少 1 m
    （`drop_m/2`）。平地上弹道在这之前落地；落进坑谷时预测在 t_fall 截止，真实飞行照常继续。
    带〈热〉者的 life_s 是寿命下界，T_life 不保证上界，由 t_fall 截住。

  无质量者路程 = |v|·T（直线匀速）；有质量者路程 = ∫₀ᵀ |v(t)| dt（弹道弦长和，`flight_segments/2`）。
  """
  def flight_horizon_s(quote, {_, vy, _}, massless, drop_m) do
    tick_s = Structure.tick_ms() / 1000
    life = (Float.floor(quote.life_s / tick_s) + 1) * tick_s

    if massless,
      do: life,
      else:
        min(
          life,
          (vy + :math.sqrt(vy * vy + 2 * Semblance.gravity() * drop_m)) / Semblance.gravity()
        )
  end

  defp launch_shape(group, direction),
    do: oriented_shape(shape_params(group), direction, has_contact_coupling?(group))

  @doc "锁面后与出手共用实际起点、朝向半尺寸和预计飞行时长。未投掷时无走廊。"
  def flight_plan(actor, request, %Group{} = group, quote, %Catalog{}, effect) do
    direction = Volley.direction(group, effect, request.direction)
    velocity = throw_velocity(group, quote, direction)

    if velocity != {0.0, 0.0, 0.0} do
      shape = launch_shape(group, direction)
      massless = shape["mass_g"] == nil

      {_, y, _} =
        start =
        case group.form_anchor.id do
          "anchor.hand" -> hand_point(actor, direction)
          "anchor.surface" -> Semblance.rest_on_face(effect.site, effect.normal, half(shape))
          anchor when anchor in ["anchor.volley", "anchor.sphere", "anchor.halo"] -> effect.target
        end

      %{
        starts: [start],
        velocity: velocity,
        massless: massless,
        horizon_s: flight_horizon_s(quote, velocity, massless, drop_m(actor, y))
      }
    end
  end

  # 〈投〉初速（m/s）：带电磁耦合 `cpl.conduct` 时取报价经 `Electromagnetism.accelerate/5` 算出的加速后终速；
  # 否则取方向 × speed_mmps / 1000；没有〈投〉为零。
  defp throw_velocity(group, quote, {dx, dy, dz}) do
    case {Enum.find(group.motion, &(&1.id == "act.throw")), Map.get(quote, :launch_speed_mps)} do
      {%{}, speed} when is_number(speed) and speed > 0 ->
        {dx * speed, dy * speed, dz * speed}

      {%{params: %{"speed_mmps" => v}}, _} ->
        {dx * v / 1000, dy * v / 1000, dz * v / 1000}

      {nil, _} ->
        {0.0, 0.0, 0.0}
    end
  end

  defp hand_point(%{eye: {ex, ey, ez}}, {dx, dy, dz}),
    do: {ex + dx * hand_reach(), ey + dy * hand_reach(), ez + dz * hand_reach()}

  # 静止承力结构的正前方落地中心：沿施法者水平朝向前推至安全间距（≥1.35 m，避开角色 0.36 m 胶囊），
  # 竖直中心对齐 feet_y + half_y，确保底边贴地、顶边高出头顶而不沉入地下。
  defp standing_front_point(%{eye: {ex, _ey, ez}, feet: {_, fy, _}}, {dx, _dy, dz}, {hx, hy, hz}) do
    {ux, uz} = horizontal_unit(dx, dz)
    facing_half = if abs(dz) > abs(dx), do: hz, else: hx
    dist = max(1.35, 0.60 + facing_half)
    {ex + ux * dist, fy + hy, ez + uz * dist}
  end

  defp horizontal_unit(dx, dz) do
    len = :math.sqrt(dx * dx + dz * dz)
    if len > 1.0e-4, do: {dx / len, dz / len}, else: {1.0, 0.0}
  end

  defp has_contact_coupling?(%Group{quality: quality}),
    do: Enum.any?(quality, &(&1.id == "cpl.contact"))

  # P1 轴对齐盒按施法者水平主轴朝向对齐：带 cpl.contact 且水平长宽不等的块（如薄护盾）
  # 当面朝 ±Z 时自动交换 X/Z 半尺寸，保证薄面始终正对施法者朝向、宽面横挡身前。
  defp oriented_shape(
         %{"shape" => "block", "size1_mm" => s1, "size3_mm" => s3} = shape,
         {dx, _dy, dz},
         true
       )
       when s1 != s3 and abs(dz) > abs(dx),
       do: %{shape | "size1_mm" => s3, "size3_mm" => s1}

  defp oriented_shape(
         %{"shape" => "plate", "size1_mm" => s1, "size2_mm" => s2} = shape,
         {dx, _dy, dz},
         true
       )
       when s1 != s2 and abs(dz) > abs(dx),
       do: %{shape | "size1_mm" => s2, "size2_mm" => s1}

  defp oriented_shape(shape, _dir, _contact?), do: shape

  # 弹道预测的下降高度 D（m）：出发点高出施法者脚下支撑格（与 `Canonical.foot_target/2` 同一格 y = ⌊y_脚 + 0.5⌋ − 1）
  # 底面的高度，至少 1 m（出发点低于该面时仍预测一格下降）。
  defp drop_m(%{feet: {_, fy, _}}, y), do: max(y - (floor(fy + 0.5) - 1), 1.0)

  @doc """
  施放时弹道预测的求交回调：沿求交原射线确认穿过的 L0 页都能读出 canonical，
  读不出返回 `:unreadable`（预测在此结束，真实飞行到这里以 live 3 散解），否则同 `cast/4`。
  """
  def predict_cast(origin, direction, length, finish, state) do
    # 闭弦在正向出口恰含邻片首格。页读取和微格查询都不得越过交接面。
    bounds = state[:shard_bounds]

    pages =
      Damage.ray_regions(origin, direction, {length, finish})
      |> Enum.take_while(&ShardBounds.owns_l0_region?(bounds, &1))

    case Projectiles.readable_regions(state, pages) do
      {:ok, state} -> cast(origin, direction, {length, finish}, state, &owned_target/2)
      {:error, _reason, state} -> {:unreadable, state}
    end
  end

  @doc """
  弹道求交结果 → 运动字段 `%{origin, velocity, flight_s, rest, contact}`（纯函数；线上记录与样本生成器共用）：
  `{:free, 点}` 静止在该点；`{:hit, t, 落点, 目标}` 在 t 秒落到落点并以目标为接触格；`{:miss, t}` 预测到 t 为止
  （预计飞行时长或不可读处）未命中，落点取该时刻的弹道位置。

  切片 5 起，带初速且未在眼 → 手段被挡住（`flight_s > 0`）的结构由 `World.Projectiles` 按墙钟逐段飞行（设计 §5.8），
  这里的 `flight_s`/`rest` 只是施放时对当时世界、到预计飞行时长为止的**预测**（线上记录的飞行字段，客户端在飞行位置位时
  不按它截断，见 `body/5`）；真实终点由飞行驱动在接触、衰竭或离开可读范围时写回。
  """
  def launch({:free, point}, _from, _velocity, _massless),
    do: %{origin: point, velocity: {0.0, 0.0, 0.0}, flight_s: 0.0, rest: point, contact: nil}

  def launch({:hit, t, rest, target}, from, velocity, _massless),
    do: %{origin: from, velocity: velocity, flight_s: t, rest: rest, contact: contact(target)}

  def launch({:miss, t}, from, velocity, massless),
    do: %{
      origin: from,
      velocity: velocity,
      flight_s: t,
      rest: Semblance.position(from, velocity, t, massless),
      contact: nil
    }

  # 细分构件按 g=1 读取接触微格温度，g=2 是构件共享 HP 身份。
  defp heat_target(%{granularity: 2} = target), do: %{target | granularity: 1}
  defp heat_target(target), do: target

  defp contact(kind) when kind in [:vehicle, :mechanism, :halo], do: nil

  defp contact(target) do
    node = heat_target(target)
    %{target: target, key: VoxelRegion.ThermalGeometry.key(node), cell: Damage.macro(target)}
  end

  @doc "热板球心沿法线外移半径，指示灯定位在面心。挂点始终以实占用宿主为接触格。"
  def mounted_launch(mount, target, point, normal, side) do
    {p, fields} =
      case mount.program do
        {:thermal, _} ->
          {radius, _, _} = half(shape_params(mount.source.group))

          {VoxelRegion.MechanismVector.add(
             point,
             VoxelRegion.MechanismVector.scale(normal, radius)
           ), %{}}

        {:indicator, _, _} ->
          axis = Enum.find_index(Tuple.to_list(normal), &(&1 != 0))
          face = 2 * axis + if(elem(normal, axis) < 0, do: 1, else: 2)
          {point, %{mount_face: face, mount_size_m: side, anchor_type: 1}}
      end

    launch = launch({:free, p}, p, {0.0, 0.0, 0.0}, false)
    Map.put(%{launch | contact: Map.put(contact(target), :mounted, true)}, :mount, fields)
  end

  @doc "仅检查本次换格覆盖的挂点。宿主消失就随同一笔事务散解，余能进环境，停止复制。"
  def detach_mounts(state, cells, metadata) do
    lost =
      for {id, %{body: %{contact: %{mounted: true, target: host, cell: cell}}} = entry} <-
            all(state),
          MapSet.member?(cells, cell),
          {current, _} = target_at(host.micro, state),
          is_nil(current) or not same_target?(current, host),
          do: {id, entry}

    Enum.reduce(lost, {state, metadata}, fn {id, entry}, {s, meta} ->
      {ended, out} = Structure.dissipate(entry.structure, s.magic)
      {s, deposit} = execute(s, %{deposit: nil}, out.requests)
      s = account(s, [out.ledger], deposit)
      thermal = Map.update!(s.thermal, :structures, &Map.delete(&1, id))

      thermal =
        if thermal.structures == %{}, do: Map.delete(thermal, :structure_releases), else: thermal

      {:terminated, type} = ended.status
      record = record(entry.body, entry.wire, Codec.structure_end_live(type))
      meta = Map.update(meta, :structures, %{id => record}, &Map.put(&1, id, record))
      {%{s | thermal: thermal}, Map.put(meta, :thermal, thermal)}
    end)
  end

  @doc "手边点到眼睛的距离（m），与 `World.Casting` 的形成位置同一常数。"
  def hand_reach, do: 0.5

  @doc """
  由结构组、目录与发射求物理体（纯函数）：形状枚举序号、三轴半尺寸、`size1_m` 与 `size2_mm`/`size3_mm`、质量、无质量位、
  `ends_on_contact`（有一条读〈遇〉且响应〈散〉的规则，设计 §11.1 v2.11 W5）、耦合位名、锚类型，以及运动字段与 `t0_us`。
  `combat_scope` 是施放时施法者所在场的战斗范围快照（Player 施法快照给出，缺省 nil = 禁伤；决策稿 §6.1、Q6-3）：本结构
  若带〈乱〉，作用于他人结构与他人前摇前按它判 `MmoContracts.Harm`。
  施法者 `%{cid, controller}`：`controller`（`:player | :npc`，切片 7）随物理体持久化，分区准入按它数 NPC 合计
  （`World.MagicAdmission`）。

  飞行（切片 5）：带初速且 `flight_s > 0` 的发射出生即在飞行，`flight = %{age_s: 0.0, source: nil}`（`age_s` 是飞行驱动
  已推进到的墙钟飞行时长；`source` 是人物采样的施法者身份，由 `sampled/2` 填入）。飞行中没有接触格（接触在飞行驱动命中时
  才确定），其余为 `flight = nil`。
  """
  def body(
        %Group{} = group,
        %Catalog{} = catalog,
        %{cid: caster, controller: controller} = actor,
        launch,
        t0_us,
        combat_scope
      ) do
    direction = Map.get(launch, :direction, {1.0, 0.0, 0.0})
    shape = launch_shape(group, direction)
    flying = launch.velocity != {0.0, 0.0, 0.0} and (launch.flight_s > 0 or launch.contact == nil)

    anchor_type =
      Map.fetch!(
        %{
          "anchor.hand" => 0,
          "anchor.surface" => 1,
          "anchor.volley" => 1,
          "anchor.halo" => 1,
          "anchor.sphere" => 1,
          "anchor.body" => @body_anchor
        },
        group.form_anchor.id
      )

    %{
      caster: caster,
      controller: controller,
      combat_scope: combat_scope,
      shape: shape_index(catalog, shape["shape"]),
      half: half(shape),
      size1_m: shape["size1_mm"] / 1000,
      size2_mm: shape["size2_mm"],
      size3_mm: shape["size3_mm"],
      mass_g: shape["mass_g"],
      massless: shape["mass_g"] == nil,
      ends_on_contact:
        Enum.any?(group.rules, fn rule ->
          Enum.any?(rule.readings, fn
            %{id: "cond.contact"} -> true
            %{id: "cond.read", params: %{"signal_id" => "contact.hit"}} -> true
            _ -> false
          end) and
            Enum.any?(rule.responses, &(&1.id == "resp.release"))
        end),
      coupling:
        for(
          {name, id} <- [
            thermal: "cpl.thermal",
            glow: "cpl.glow",
            capacity: "cpl.capacity",
            disrupt: "int.disrupt",
            contact: "cpl.contact",
            rate: "cpl.rate",
            conduct: "cpl.conduct"
          ],
          Enum.any?(
            group.quality,
            &(&1.id == id or
                (name == :disrupt and &1.id == "cpl.anima" and &1.params["mode"] == "disrupt"))
          ),
          do: name
        ),
      anchor_type: anchor_type,
      origin: launch.origin,
      velocity: launch.velocity,
      t0_us: t0_us,
      flight_s: launch.flight_s,
      rest: launch.rest,
      contact: if(flying, do: nil, else: launch.contact),
      flight:
        if flying do
          case Map.get(launch, :track_target) do
            %{} = track -> %{age_s: 0.0, source: nil, track_target: track}
            nil -> %{age_s: 0.0, source: nil}
          end
        end
    }
    |> Map.merge(Map.take(launch, [:infowave]))
    |> Map.merge(Map.get(launch, :mount, %{}))
    |> bind_body_life(anchor_type, actor)
  end

  defp bind_body_life(body, @body_anchor, actor),
    do: Map.put(body, :target_life_generation, actor.life_generation)

  defp bind_body_life(body, _anchor_type, _actor), do: body

  @doc """
  人物采样的来源（决策稿 Q5-4：只对 `ends_on_contact` 结构；沿 v1 只有 Player 形状的施法者——带 `life_generation`——才采样，
  NPC 与测试施法者不采样）：飞行中的物理体记下施法者的 cid、会话身份、生命代次与施放时位置，采样后端据此找施法者的当前
  owner 并判战斗范围（`Harm`，设计 §12.1 的 World 侧判定点）。
  """
  def sampled(%{infowave: _} = body, _actor), do: body

  def sampled(
        %{flight: %{} = flight, ends_on_contact: ends} = body,
        %{life_generation: _} = actor
      )
      when ends == true or is_map_key(flight, :track_target),
      do: %{
        body
        | flight: %{
            flight
            | source:
                Map.take(actor, [
                  :cid,
                  :identity,
                  :life_generation,
                  :position,
                  :controller,
                  :guild_id,
                  :nation_id
                ])
          }
      }

  def sampled(body, _actor), do: body

  @doc "按施法者水平方向取主轴朝向 `(fx, fz) ∈ {(±1, 0), (0, ±1)}`。"
  def primary_facing({dx, _dy, dz}) do
    if abs(dz) > abs(dx) do
      {0.0, if(dz >= 0.0, do: 1.0, else: -1.0)}
    else
      {if(dx >= 0.0, do: 1.0, else: -1.0), 0.0}
    end
  end

  @doc """
  为带〈铰〉`geo.hinge` 的结构绑定世界空间枢轴、臂向量、轴方向与起始时间戳（动量切片 4b）：
  - `:revolute`：枢轴放在施法者左侧边沿，`arm_m` 由枢轴指向初始盒心，正角旋转沿朝向前扫；
  - `:slider`：`yaw` 沿 `+Y`（升降平台）、`pitch` 沿朝向 `{fx, 0, fz}`（冲刺滑板）、`roll` 沿右侧 `{-fz, 0, fx}`。
  """
  def bind_hinge(%Structure{hinge: nil} = s, _body, _launch), do: s

  def bind_hinge(%Structure{hinge: h} = s, body, launch) do
    direction = Map.get(launch, :direction, {1.0, 0.0, 0.0})
    {fx, fz} = primary_facing(direction)
    {sx, sz} = {-fz, fx}
    {cx, cy, cz} = body.rest
    {hx, _hy, hz} = body.half
    t0_us = body.t0_us

    case h.motion_kind do
      :revolute ->
        axis_vec =
          case h.axis do
            :yaw -> {0.0, 1.0, 0.0}
            :pitch -> {sx, 0.0, sz}
            :roll -> {fx, 0.0, fz}
          end

        half_wide = abs(sx) * hx + abs(sz) * hz
        pivot_m = {cx - sx * half_wide, cy * 1.0, cz - sz * half_wide}
        arm_m = {sx * half_wide, 0.0, sz * half_wide}

        Structure.bind_hinge(s, %{
          axis_vec: axis_vec,
          pivot_m: pivot_m,
          arm_m: arm_m,
          t0_us: t0_us
        })

      :slider ->
        axis_vec =
          case h.axis do
            :yaw -> {0.0, 1.0, 0.0}
            :pitch -> {fx, 0.0, fz}
            :roll -> {sx, 0.0, sz}
          end

        Structure.bind_hinge(s, %{
          axis_vec: axis_vec,
          pivot_m: {cx * 1.0, cy * 1.0, cz * 1.0},
          arm_m: {0.0, 0.0, 0.0},
          t0_us: t0_us
        })
    end
  end

  # 投掷带〈铰〉结构落地后按实际落点重绑枢轴，保持 pivot_m + arm_m == point；
  # 统一起始角为 0，避免飞行中调角后零时长落地导致 World（取 target）与 SolidCollider（取 angle0）分叉。
  defp rebind_hinge(%Structure{hinge: nil} = s, _point, _now_us), do: s

  defp rebind_hinge(%Structure{hinge: %{arm_m: {ax, ay, az}} = h} = s, {px, py, pz}, now_us) do
    target = h.target_cdeg

    duration_us =
      if target > 1.0e-6 and h.speed_cdeg_s > 0.0 do
        max(1, round(target / h.speed_cdeg_s * 1_000_000))
      else
        0
      end

    %{
      s
      | hinge: %{
          h
          | pivot_m: {px * 1.0 - ax, py * 1.0 - ay, pz * 1.0 - az},
            angle0_cdeg: 0.0,
            target_cdeg: if(duration_us > 0, do: target, else: 0.0),
            t0_us: now_us,
            t1_us: now_us + duration_us
        }
    }
  end

  @doc "物理体或结构条目此刻的中心：飞行中取弹道位置，〈铰〉结构按 `now_us` 解析求值，否则取落点。"
  def position(%{structure: %Structure{hinge: %{} = h} = s, body: %{flight: nil}}),
    do: hinge_center(s, h.t1_us)

  def position(%{body: body}), do: position(body)

  def position(%{infowave: _, flight: %{age_s: age}} = body),
    do: Semblance.position(body.origin, body.velocity, age, true)

  def position(%{flight: %{age_s: age}} = body),
    do: Semblance.position(body.origin, body.velocity, age, body.massless)

  def position(%{rest: rest}), do: rest

  @doc "在指定服务器时间 `now_us` 求值结构条目中心（带〈铰〉时返回当前位姿中心）。"
  def position(%{structure: %Structure{hinge: %{}} = s, body: %{flight: nil}}, now_us),
    do: hinge_center(s, now_us)

  def position(%{body: body}, _now_us), do: position(body)
  def position(body, _now_us), do: position(body)

  defp hinge_center(%Structure{hinge: %{motion_kind: :slider} = h} = s, now_us) do
    dist_m = Structure.hinge_angle_cdeg(s, now_us) / 1000.0
    {px, py, pz} = h.pivot_m
    {ax, ay, az} = h.axis_vec
    {px + ax * dist_m, py + ay * dist_m, pz + az * dist_m}
  end

  defp hinge_center(%Structure{hinge: %{motion_kind: :revolute} = h} = s, now_us) do
    theta = Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0
    {px, py, pz} = h.pivot_m
    {rx, ry, rz} = rotate_vec(h.arm_m, h.axis_vec, theta)
    {px + rx, py + ry, pz + rz}
  end

  # Rodrigues 旋转公式：绕单位轴 k 旋转角度 theta（弧度）。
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

  defp rotated_half({hx, hy, hz}, axis_vec, theta) do
    {exx, exy, exz} = rotate_vec({1.0, 0.0, 0.0}, axis_vec, theta)
    {eyx, eyy, eyz} = rotate_vec({0.0, 1.0, 0.0}, axis_vec, theta)
    {ezx, ezy, ezz} = rotate_vec({0.0, 0.0, 1.0}, axis_vec, theta)

    {
      abs(exx) * hx + abs(eyx) * hy + abs(ezx) * hz,
      abs(exy) * hx + abs(eyy) * hy + abs(ezy) * hz,
      abs(exz) * hx + abs(eyz) * hy + abs(ezz) * hz
    }
  end

  @doc "投射物时钟驱动的结构（含单包解码，不含已冻结人物命中交付），按 id 升序。"
  def flights(state),
    do:
      all(state)
      |> Enum.filter(fn {_, e} ->
        (e.body.flight != nil or Map.has_key?(e.body, :infowave)) and
          not Map.has_key?(e, :delivery) and
          not is_map_key(e, :handoff)
      end)
      |> Enum.sort()

  @doc "已冻结、等待目标 Player 接纳的人物命中交付，按 id 升序。"
  def deliveries(state),
    do: all(state) |> Enum.filter(fn {_, e} -> Map.has_key?(e, :delivery) end) |> Enum.sort()

  @doc "飞行驱动推进到墙钟飞行时长 `age_s` 且这段无接触：只改内存里的飞行进度，随下一笔带 `thermal` 的事务落盘。"
  def advance(state, id, age_s),
    do: update_in(state.thermal.structures[id].body.flight, &%{&1 | age_s: age_s})

  defp shape_params(group), do: Enum.find(group.shape, &(&1.id == "form.semblance")).params

  defp shape_index(catalog, name) do
    {_, form} = Enum.find(catalog.symbols, fn {_, s} -> s.id == "form.semblance" end)
    %{enum: names} = Enum.find(form.params, &(&1.name == "shape"))
    {index, _} = Enum.find(names, fn {_, n} -> n == name end)
    index
  end

  # 世界轴 {x, y, z} 上的三轴半尺寸（m）。设计 §11.4.2：块 size1/2/3 = 局部 X/Y/Z 半边长；板 size1 = 局部 X 半边长、
  # size2 = 局部 Z 半边长、size3 = 局部 Y 半厚（板面法线 +Y）。P1 的局部系取世界轴（+Y 朝上；已定：实现决策，见决策稿
  # §11.3 #7），与客户端 `FVoxelStructure::HalfExtentsM` 一致：球 {r, r, r}，块 {size1, size2, size3}，板 {size1, size3, size2}。
  # 体积、表面积、接触上限与朝向无关（`Magic.Cost` 按 size1–3 原值算，不受影响）。
  defp half(%{"shape" => "sphere", "size1_mm" => r}), do: {r / 1000, r / 1000, r / 1000}

  defp half(%{"shape" => "plate", "size1_mm" => a, "size2_mm" => b, "size3_mm" => c}),
    do: {a / 1000, c / 1000, b / 1000}

  defp half(%{"size1_mm" => a, "size2_mm" => b, "size3_mm" => c}),
    do: {a / 1000, b / 1000, c / 1000}

  @doc "新结构的条目：结构值、物理体与出生时的动态字段（`Structure.wire/1` 的出生子句，加飞行位）。"
  def entry(%Structure{} = s, body, quote) do
    wire = with_flight(Structure.wire({s, quote}), body.flight != nil)
    entry = %{structure: s, body: body, wire: wire}

    if wave = body[:infowave] do
      body = %{body | infowave: Map.put(wave, :launch_load_mj, Structure.load_mj(s))}
      %{entry | body: body, wire: wave_wire(wire, :transmitting, 0.0)}
    else
      entry
    end
  end

  defp with_flight(wire, true), do: %{wire | status: Enum.uniq(wire.status ++ [:flying])}
  defp with_flight(wire, false), do: %{wire | status: wire.status -- [:flying]}

  # ---------------------------------------------------------------------------
  # 线上记录（决策稿 §3.1、§3.3；编码 `MmoContracts.Voxel.Codec.encode_structures/1`）
  # ---------------------------------------------------------------------------

  @doc """
  一条完整结构记录（`Codec.encode_structures/1` 的输入形状）：物理体的静态与运动字段 + 动态字段 `wire` + `live`。
  状态位按线上位序排列；P1 的 `proto_id` 为 0、`anchor_ref` 全 0（格面沿用位置字段，设计 §11.1）。
  """
  def record(body, wire, live) do
    %{
      live: live,
      caster: body.caster,
      shape: body.shape,
      ends_on_contact: body.ends_on_contact,
      massless: body.massless,
      size1_m: body.size1_m,
      size2_mm: body.size2_mm,
      size3_mm: body.size3_mm,
      proto_id: Map.get(body, :proto_id, 0),
      coupling: body.coupling,
      anchor_type: body.anchor_type,
      anchor_ref: <<0::96>>,
      origin: body.origin,
      velocity: body.velocity,
      t0_us: body.t0_us,
      flight_s: body.flight_s,
      rest: body.rest,
      load: wire.load,
      coherence: wire.coherence,
      status: Enum.filter(Codec.structure_status_bits(), &(&1 in wire.status)),
      failed_segments: wire.failed_segments,
      temperature_k: wire.temperature_k,
      glow_w: wire.glow_w,
      glow_color: wire.glow_color,
      mount_face: Map.get(body, :mount_face, 0)
    }
    |> then(fn r ->
      if Map.has_key?(body, :infowave), do: Map.put(r, :position, position(body)), else: r
    end)
  end

  @doc "全部运行中结构的存在记录（live 1），观察快照用。"
  def records(state), do: Map.new(all(state), fn {id, e} -> {id, record(e.body, e.wire, 1)} end)

  @doc """
  动量切片 3c / 4b（C4 / C5）：返回全部可作为角色运动学碰撞体的非飞行 `cpl.contact` 结构列表
  （含静止 `:static` 与〈铰〉`:linear` / `:revolute`），按 `{seq, n}` 严格升序排列
  （过滤飞行中、冻结交付、`contact.enabled == false` 及非正半尺寸）。
  """
  def contact_solids(%{thermal: nil}), do: []

  def contact_solids(%{thermal: thermal}),
    do: contact_solids(Map.get(thermal, :structures, %{}))

  def contact_solids(structures) when is_map(structures) do
    for {{seq, n}, %{structure: s, body: body} = entry} <- Enum.sort(structures),
        is_integer(seq) and seq >= 1 and is_integer(n) and n >= 0,
        not Map.has_key?(entry, :delivery),
        Structure.contact_enabled?(s),
        body.flight == nil,
        not Map.has_key?(body, :infowave),
        {hx, hy, hz} = body.half,
        hx > 0 and hy > 0 and hz > 0 do
      build_solid_collider(seq, n, s, body)
    end
  end

  @doc "同 `contact_solids/1`，返回 `%{{seq, n} => %SolidCollider{}}` 供 World 差异追踪。"
  def contact_solids_map(state_or_structures),
    do: Map.new(contact_solids(state_or_structures), fn s -> {{s.seq, s.n}, s} end)

  @doc "兼容别名，指向 `contact_solids/1`。"
  def stationary_contact_solids(state_or_structures), do: contact_solids(state_or_structures)

  @doc "兼容别名，指向 `contact_solids_map/1`。"
  def stationary_contact_solids_map(state_or_structures),
    do: contact_solids_map(state_or_structures)

  @doc "按给定的结构碰撞体或 `:set` 操作列表提取服务端内部施法者映射 `%{{seq, n} => caster_cid}`（仅含 `caster > 0`）。"
  def contact_solid_casters(%{thermal: nil}, _items), do: %{}

  def contact_solid_casters(%{thermal: thermal}, items),
    do: contact_solid_casters(Map.get(thermal, :structures, %{}), items)

  def contact_solid_casters(structures, items) when is_map(structures) and is_list(items) do
    Enum.reduce(items, %{}, fn
      %{op: :remove}, acc ->
        acc

      %{seq: seq, n: n}, acc ->
        case Map.get(structures, {seq, n}) do
          %{body: %{caster: cid}} when is_integer(cid) and cid > 0 -> Map.put(acc, {seq, n}, cid)
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  defp build_solid_collider(seq, n, %Structure{hinge: nil}, %{
         rest: {cx, cy, cz},
         half: {hx, hy, hz}
       }) do
    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {cx / 1, cy / 1, cz / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :static
    }
  end

  defp build_solid_collider(
         seq,
         n,
         %Structure{hinge: %{motion_kind: :slider} = h},
         %{half: {hx, hy, hz}}
       ) do
    {px, py, pz} = h.pivot_m
    {ax, ay, az} = h.axis_vec
    offset0_m = h.angle0_cdeg / 1000.0
    dt_us = max(0, h.t1_us - h.t0_us)

    vel_scalar =
      if dt_us > 0 do
        raw = (h.target_cdeg - h.angle0_cdeg) / 1000.0 / (dt_us / 1_000_000.0)
        raw |> max(-60.0) |> min(60.0)
      else
        0.0
      end

    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {(px + ax * offset0_m) / 1, (py + ay * offset0_m) / 1, (pz + az * offset0_m) / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :linear,
      vel_mps: {ax * vel_scalar, ay * vel_scalar, az * vel_scalar},
      t0_us: h.t0_us,
      t1_us: h.t1_us
    }
  end

  defp build_solid_collider(
         seq,
         n,
         %Structure{hinge: %{motion_kind: :revolute} = h},
         %{half: {hx, hy, hz}}
       ) do
    {px, py, pz} = h.pivot_m
    {rx, ry, rz} = h.arm_m
    {ax, ay, az} = h.axis_vec
    cdeg_to_rad = :math.pi() / 18_000.0
    angle0_rad = h.angle0_cdeg * cdeg_to_rad
    dt_us = max(0, h.t1_us - h.t0_us)

    omega_rad_s =
      if dt_us > 0 do
        raw = (h.target_cdeg - h.angle0_cdeg) * cdeg_to_rad / (dt_us / 1_000_000.0)
        raw |> max(-20.0) |> min(20.0)
      else
        0.0
      end

    %SolidCollider{
      seq: seq,
      n: n,
      center_m: {px / 1, py / 1, pz / 1},
      half_m: {hx / 1, hy / 1, hz / 1},
      motion_kind: :revolute,
      arm_m: {rx / 1, ry / 1, rz / 1},
      axis: {ax / 1, ay / 1, az / 1},
      angle0_rad: angle0_rad,
      omega_rad_s: omega_rad_s,
      t0_us: h.t0_us,
      t1_us: h.t1_us
    }
  end

  @doc """
  动量切片 3c（C4）：累计角色 `cid` 上报的单向结构接触载荷到本拍待结算表 `thermal.pending_contact_loads`；
  仅对当前运行中结构累计（不持久化），返回 `{state, any_matched?}`。
  """
  def record_contact_load(%{thermal: nil} = state, _cid, _loads), do: {state, false}

  def record_contact_load(state, cid, loads) when is_map(loads) do
    structures = all(state)

    {pending, matched?} =
      Enum.reduce(loads, {Map.get(state.thermal, :pending_contact_loads, %{}), false}, fn
        {sid, load}, {acc, hit?} when is_map(load) ->
          if Map.has_key?(structures, sid) do
            by_cid =
              acc
              |> Map.get(sid, %{})
              |> Map.update(cid, normalize_contact_load(load), fn prev ->
                %{
                  impulse_ns: prev.impulse_ns + non_neg_float(Map.get(load, :impulse_ns, 0.0)),
                  support_ticks:
                    prev.support_ticks + non_neg_int(Map.get(load, :support_ticks, 0)),
                  max_approach_mps:
                    max(
                      prev.max_approach_mps,
                      non_neg_float(Map.get(load, :max_approach_mps, 0.0))
                    ),
                  hit_count: prev.hit_count + non_neg_int(Map.get(load, :hit_count, 0)),
                  weight_n: max(prev.weight_n, non_neg_float(Map.get(load, :weight_n, 0.0))),
                  work_mj: prev.work_mj + non_neg_int(Map.get(load, :work_mj, 0))
                }
              end)

            {Map.put(acc, sid, by_cid), true}
          else
            {acc, hit?}
          end

        _, acc ->
          acc
      end)

    if matched?,
      do: {%{state | thermal: Map.put(state.thermal, :pending_contact_loads, pending)}, true},
      else: {state, false}
  end

  defp normalize_contact_load(load) do
    %{
      impulse_ns: non_neg_float(Map.get(load, :impulse_ns, 0.0)),
      support_ticks: non_neg_int(Map.get(load, :support_ticks, 0)),
      max_approach_mps: non_neg_float(Map.get(load, :max_approach_mps, 0.0)),
      hit_count: non_neg_int(Map.get(load, :hit_count, 0)),
      weight_n: non_neg_float(Map.get(load, :weight_n, 0.0)),
      work_mj: non_neg_int(Map.get(load, :work_mj, 0))
    }
  end

  defp non_neg_float(v) when is_number(v) and v > 0, do: v * 1.0
  defp non_neg_float(_), do: 0.0

  defp non_neg_int(v) when is_integer(v) and v > 0, do: v
  defp non_neg_int(_), do: 0

  # Q4-4 固定分箱（决策稿 §3.3）：装载、相干各 ⌊v·32⌋（v 取线上 u8 / 255）；温度 ⌊T / 25 K⌋；发光 0 单列，
  # 其余 ⌊ln(glow) / ln 1.1⌋；状态位与失效段直接比较。
  defp bins(wire) do
    {div(wire.load * 32, 255), div(wire.coherence * 32, 255), floor(wire.temperature_k / 25),
     if(wire.glow_w == 0, do: :dark, else: floor(:math.log(wire.glow_w) / :math.log(1.1))),
     wire.glow_color, Enum.sort(wire.status), wire.failed_segments}
  end

  # ---------------------------------------------------------------------------
  # 持久化（Q4-7）
  # ---------------------------------------------------------------------------

  @doc "检查点和分页全局行的 `thermal`：结构条目换成显式字段 map，并剔除临时载荷表。"
  def persisted_thermal(%{structures: structures} = thermal) do
    thermal
    |> Map.drop([:pending_contact_loads, :mech_dissipation_w])
    |> Map.put(:structures, Map.new(structures, fn {id, e} -> {id, to_record(e)} end))
  end

  def persisted_thermal(%{} = thermal),
    do: Map.drop(thermal, [:pending_contact_loads, :mech_dissipation_w])

  def persisted_thermal(thermal), do: thermal

  @doc """
  日志只写上次成功提交后有变化的结构。整条替换用于出生及一般变化，nil 用于删除。
  常规步进用短后像，只有它能精确重建整个新条目时才采用，避免漏掉新字段或可选键删除。
  """
  def journal_thermal(%{structures: now} = thermal, previous) do
    removed = for {id, _} <- previous, not is_map_key(now, id), into: %{}, do: {id, nil}

    delta =
      Enum.reduce(now, removed, fn {id, entry}, acc ->
        case Map.get(previous, id) do
          ^entry -> acc
          old -> Map.put(acc, id, change(old, entry))
        end
      end)

    thermal |> Map.delete(:structures) |> persisted_thermal() |> Map.put(:structures_delta, delta)
  end

  def journal_thermal(thermal, _previous), do: persisted_thermal(thermal)

  defp change(%{structure: %{last_tick: last}} = old, %{structure: s} = entry)
       when s.last_tick == last + 1 do
    step =
      {:step, s.last_tick, s.e_op_mj, s.e_th_mj, s.pending_leak_mj, s.debt_micro,
       s.debt_int_micro, entry.wire}

    if apply_step(old, step) === entry, do: step, else: to_record(entry)
  end

  defp change(_, entry), do: to_record(entry)

  # 写入时用运行值比较，回放时更新显式字段 map，共用同一份后像定义。
  defp apply_step(entry, {:step, tick, op, th, leak, debt, internal, wire}) do
    s = %{
      entry.structure
      | last_tick: tick,
        e_op_mj: op,
        e_th_mj: th,
        pending_leak_mj: leak,
        debt_micro: debt,
        debt_int_micro: internal
    }

    %{entry | structure: s, wire: wire}
  end

  @doc "从完整前缀按序叠加结构后像。其余热字段仍整值替换，旧日志和检查点沿用全量语义。"
  def replay_thermal(_, %{structures: _, structures_delta: _}),
    do: raise("voxel_structure_delta_invalid reason=ambiguous")

  def replay_thermal(previous, %{structures_delta: delta} = thermal) when is_map(delta) do
    base = Map.get(previous || %{}, :structures, %{})

    records =
      Enum.reduce(delta, base, fn
        {id, nil}, records when is_map_key(records, id) ->
          Map.delete(records, id)

        {id, %{structure: _, body: _, wire: _} = entry}, records ->
          Map.put(records, id, entry)

        {id, {:step, tick, _, _, _, _, _, _} = step}, records ->
          case records do
            %{^id => %{structure: %{last_tick: last}} = entry} when tick == last + 1 ->
              Map.put(records, id, apply_step(entry, step))

            _ ->
              raise "voxel_structure_delta_invalid id=#{inspect(id)} tick=#{inspect(tick)} reason=base"
          end

        {id, _}, _ ->
          raise "voxel_structure_delta_invalid id=#{inspect(id)} reason=change"
      end)

    thermal |> Map.delete(:structures_delta) |> Map.put(:structures, records)
  end

  def replay_thermal(_, %{structures_delta: _}),
    do: raise("voxel_structure_delta_invalid reason=shape")

  def replay_thermal(_, thermal), do: thermal

  @doc "日志和未决移交检查点共用同一结构记录。"
  def to_record(%{structure: s} = entry),
    do: Map.delete(%{entry | structure: Structure.to_record(s)}, :handoff)

  @doc """
  World 恢复后一次校验持久化的结构记录并换成运行值（持久化加载是信任边界，AGENTS.md §2.2「极简哲学·信任边界校验一次」）。记录损坏、物理体或动态字段
  不合法、或 `last_tick ≠ commit_tick` 时抛出带原因的错误：恢复出一个与提交拍号不一致的结构就不能“从下一拍继续”。
  已冻结人物命中交付的结构（条目带 `delivery`）不再步进，拍号停在冻结时，不按这条核对。

  待生效的终止释放队列 `structure_releases`（决策稿 §11.3 #6）同在这里校验一次：可选键，出现时必须是非空列表且有运行中
  结构（没有收件人的队列在释放时就已删除），每条事件形状合法、`seq` 早于恢复时的事务序号（事件随它自己的终止事务或其后的
  事务落盘）。不合法时抛出 `voxel_structure_restore_failed releases reason=…`。
  """
  def restore(%{thermal: %{structures: records} = thermal} = state) do
    signatures = Map.get(thermal, :sampled_signatures, %{})

    unless is_map(signatures) and
             Enum.all?(signatures, fn
               {{a, b}, expires} -> is_integer(a) and is_integer(b) and is_integer(expires)
               _ -> false
             end),
           do: raise("voxel_structure_restore_failed reason=signatures")

    commit_tick = Map.get(thermal, :commit_tick, 0)
    magic = catalog_for(state)

    structures =
      Map.new(records, fn {id, record} ->
        case from_record(id, record, magic, commit_tick) do
          {:ok, entry} ->
            {id, entry}

          {:error, reason} ->
            raise "voxel_structure_restore_failed id=#{inspect(id)} reason=#{inspect(reason)}"
        end
      end)

    MagicAdmission.validate_cores!(structures, magic)

    case releases?(Map.get(thermal, :structure_releases), structures, state.seq) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "voxel_structure_restore_failed releases reason=#{inspect(reason)}"
    end

    Logger.info(
      "voxel_structure_restored structures=#{map_size(structures)} commit_tick=#{commit_tick} " <>
        "releases=#{length(Map.get(thermal, :structure_releases, []))}"
    )

    Map.put(
      %{state | thermal: %{thermal | structures: structures}},
      :logged_structures,
      structures
    )
  end

  def restore(%{thermal: %{structure_releases: _}}),
    do: raise("voxel_structure_restore_failed releases reason=:no_structures")

  def restore(state), do: state

  defp releases?(nil, _structures, _seq), do: :ok
  defp releases?([_ | _], structures, _seq) when structures == %{}, do: {:error, :no_structures}

  defp releases?([_ | _] = releases, _structures, seq),
    do: if(Enum.all?(releases, &release?(&1, seq)), do: :ok, else: {:error, :event})

  defp releases?(_, _structures, _seq), do: {:error, :shape}

  defp release?(
         %{id: {s, n}, position: p, energy_mj: e, caster: c, scope: scope, seq: at} = r,
         seq
       )
       when map_size(r) == 6,
       do:
         is_integer(s) and is_integer(n) and vector?(p) and is_integer(e) and e >= 0 and
           is_integer(c) and scope?(scope) and
           is_integer(at) and at < seq

  defp release?(_, _seq), do: false

  # 条目的可选键：冻结交付（切片 5）、触发推迟队列与连续平静拍数（切片 7）、〈遇〉结构已出现过首次导热边（决策稿 §11.3
  # #16；只在为 true 时出现，冷重启后不再把仍在的边当作首次）。
  @optional_keys [:feeds, :delivery, :deferred, :calm, :conducted]

  @doc "未决弹在源片拍号上冻结，接纳时才切换到本地拍号。"
  def restore_prepared(%{structure: s} = record, state) do
    {:ok, entry} = from_record(s.id, record, catalog_for(state), s.last_tick)
    entry
  end

  defp from_record(id, %{structure: s, body: body, wire: wire} = record, magic, commit_tick) do
    # 旧存档只冻结了采样时刻，兼容仅限载入边界。
    record =
      case record do
        %{delivery: %{sampled_us: sampled} = d} ->
          %{record | delivery: Map.put_new(d, :impact_time_us, sampled)}

        _ ->
          record
      end

    delivery = Map.get(record, :delivery)

    with true <-
           Map.keys(record) -- [:structure, :body, :wire | @optional_keys] == [] or
             {:error, :record},
         {:ok, %Structure{id: ^id} = s} <- Structure.from_record(s, magic),
         true <- s.last_tick == commit_tick or delivery != nil or {:error, :tick_or_id},
         true <- body?(body) or {:error, :body},
         true <- valid_indicator_body?(body, s) or {:error, :indicator},
         true <- Supply.valid?(%{record | structure: s}, magic) or {:error, :feeds},
         true <- body_rate?(body, s.rate_mods) or {:error, :body_rate},
         true <-
           (wire?(wire) and Map.get(wire, :glow_color, 0) === s.glow_color) or {:error, :wire},
         true <- :folded in wire.status == Structure.folded?(s) or {:error, :fold_status},
         true <- delivery == nil or delivery?(delivery) or {:error, :delivery},
         true <- deferred?(Map.get(record, :deferred, []), s, commit_tick) or {:error, :deferred},
         true <- Map.get(record, :calm, 0) in 0..MagicAdmission.sleep_after() or {:error, :calm},
         true <- Map.get(record, :conducted, true) == true or {:error, :conducted} do
      {:ok, %{record | structure: s, wire: Map.put(wire, :glow_color, s.glow_color)}}
    else
      {:ok, %Structure{}} -> {:error, :tick_or_id}
      {:error, _} = error -> error
    end
  end

  defp from_record(_id, _record, _magic, _tick), do: {:error, :record}

  # 面号由物理体持有，纯结构记录单独恢复时无法判定是否受贴面灯约束。
  defp valid_indicator_body?(%{mount_face: face} = body, s) when face in 1..6 do
    body.coupling == [:glow] and body.massless == true and body.mass_g == nil and
      body.shape in [0, 2] and body.flight == nil and body.velocity == {0, 0, 0} and
      CouplingProgram.valid_indicator?(s)
  end

  defp valid_indicator_body?(_, _), do: true

  @body_keys ~w(caster controller combat_scope shape half size1_m size2_mm size3_mm mass_g massless ends_on_contact coupling anchor_type
               origin velocity t0_us flight_s rest contact flight)a

  defp body?(
         %{shape: shape, half: {a, b, c}, flight_s: flight, caster: caster, anchor_type: anchor} =
           body
       ) do
    keys =
      case body do
        %{mount_face: 0} -> [:mount_face | @body_keys]
        %{mount_face: _} -> [:mount_face, :mount_size_m | @body_keys]
        _ -> @body_keys
      end

    keys = if Map.has_key?(body, :infowave), do: [:infowave | keys], else: keys
    keys = if anchor == @body_anchor, do: [:target_life_generation | keys], else: keys
    keys = if Map.has_key?(body, :proto_id), do: [:proto_id | keys], else: keys
    keys = if Map.has_key?(body, :meteor), do: [:meteor | keys], else: keys
    keys = if Map.has_key?(body, :launch_origin), do: [:launch_origin | keys], else: keys

    restorable_wave?(body) and Enum.sort(Map.keys(body)) == Enum.sort(keys) and shape in 0..2 and
      valid_mount?(body) and
      Enum.all?([a, b, c], &(is_number(&1) and &1 > 0)) and
      is_number(flight) and flight >= 0 and is_integer(caster) and
      body.controller in [:world | MagicAdmission.controllers()] and
      (not Map.has_key?(body, :proto_id) or
         (is_integer(body.proto_id) and body.proto_id in 0..65_535)) and
      (not Map.has_key?(body, :launch_origin) or vector?(body.launch_origin)) and
      Enum.all?([body.origin, body.rest, body.velocity], &vector?/1) and
      (body.contact == nil or
         match?(%{target: %{granularity: _}, key: _, cell: {_, _, _}}, body.contact)) and
      flight?(body.flight) and scope?(body.combat_scope)
  end

  defp body?(_), do: false

  # 仅冷启接纳 v6 残留临时态，随后由 Projectiles.settle_restored 全额辐射，不补造发射装载。
  defp restorable_wave?(%{infowave: wave} = body) when not is_map_key(wave, :launch_load_mj),
    do: wave_stage?(body)

  defp restorable_wave?(%{infowave: wave} = body),
    do: is_integer(wave[:launch_load_mj]) and wave.launch_load_mj > 0 and wave_stage?(body)

  defp restorable_wave?(_), do: true

  defp wave_stage?(%{infowave: %{target: %{micro: {_, _, _}}, mode: mode} = wave, flight: flight}) do
    mode in ["standard", "compact"] and is_boolean(wave[:anchor_lost]) and
      is_number(wave[:speed]) and wave.speed > 0 and
      if flight == nil do
        is_integer(wave[:decode_start_us]) and is_integer(wave[:decode_sampled_us]) and
          is_integer(wave[:decode_end_us]) and wave.decode_start_us <= wave.decode_sampled_us and
          wave.decode_sampled_us < wave.decode_end_us and is_integer(wave[:decode_cost_mj]) and
          wave.decode_cost_mj >= 0
      else
        match?(%{source: nil}, flight)
      end
  end

  defp wave_stage?(_), do: false

  # v8 固定热板有宿主接触但没有面灯字段。v9 的非零面号和宿主接触必须同时存在。
  defp valid_mount?(%{
         contact: %{mounted: true},
         mount_face: face,
         mount_size_m: side,
         anchor_type: 1
       }),
       do: face in 1..6 and side in [0.125, 1.0]

  defp valid_mount?(%{contact: %{mounted: true}, coupling: [:thermal]} = body),
    do: not Map.has_key?(body, :mount_face)

  defp valid_mount?(%{contact: %{mounted: true}}), do: false
  defp valid_mount?(body), do: Map.get(body, :mount_face, 0) === 0

  defp body_rate?(
         %{anchor_type: @body_anchor, target_life_generation: life, flight: nil, contact: nil},
         %{bio_metabolism: bp} = mods
       ),
       do:
         is_integer(life) and life >= 0 and is_integer(bp) and bp > 10_000 and map_size(mods) == 1

  defp body_rate?(%{anchor_type: anchor}, mods),
    do: anchor in [0, 1] and not Map.has_key?(mods, :bio_metabolism)

  defp scope?(:sovereignty), do: true
  defp scope?(nil), do: true
  defp scope?({low, high}), do: vector?(low) and vector?(high)
  defp scope?(_), do: false

  defp flight?(nil), do: true

  defp flight?(%{age_s: age, source: source} = f) when map_size(f) == 2,
    do: is_number(age) and age >= 0 and (source == nil or is_map(source))

  defp flight?(%{age_s: age, source: source, track_target: track} = f) when map_size(f) == 3,
    do:
      is_number(age) and age >= 0 and (source == nil or is_map(source)) and
        track_target?(track)

  defp flight?(_), do: false

  defp track_target?(%{id: id, life_generation: life, turn_rad_per_s: rate} = t)
       when map_size(t) == 3,
       do:
         is_integer(id) and id > 0 and is_integer(life) and life > 0 and
           is_number(rate) and rate > 0

  defp track_target?(_), do: false

  @delivery_required_keys [
    :key,
    :actor,
    :target,
    :q_mj,
    :tick,
    :live,
    :position,
    :sampled_us,
    :impact_time_us
  ]
  @delivery_optional_keys [
    :impulse_ns,
    :mech_loss_j,
    :target_dk_mj,
    :release_rule,
    :release_outcome
  ]

  defp delivery?(
         %{
           key: {_, _, _},
           actor: %{},
           target: %{id: _, life_generation: _},
           q_mj: q,
           impact_time_us: impact,
           tick: tick,
           live: live
         } = d
       ) do
    extra = Map.keys(d) -- (@delivery_required_keys ++ @delivery_optional_keys)

    extra == [] and is_integer(q) and q >= 0 and is_integer(tick) and live in [2, 6] and
      vector?(d.position) and is_integer(d.sampled_us) and is_integer(impact) and
      (not Map.has_key?(d, :release_rule) or is_integer(d.release_rule)) and
      (not Map.has_key?(d, :release_outcome) or d.release_outcome in [:met, :unmet, :undecidable])
  end

  defp delivery?(_), do: false

  defp deferred?(queue, s, commit_tick) when is_list(queue) do
    Enum.all?(queue, fn
      %{since: since, rule: rule, outcome: outcome, contact: contact} = item
      when map_size(item) == 4 ->
        is_integer(since) and since <= commit_tick and is_integer(rule) and
          rule in 0..(length(s.rules) - 1)//1 and
          outcome in [:met, :unmet, :undecidable] and is_boolean(contact)

      _ ->
        false
    end) and length(Enum.uniq_by(queue, & &1.rule)) == length(queue)
  end

  defp deferred?(_, _, _), do: false

  defp vector?({x, y, z}), do: is_number(x) and is_number(y) and is_number(z)
  defp vector?(_), do: false

  defp wire?(
         %{load: l, coherence: c, status: status, failed_segments: f, temperature_k: t, glow_w: g} =
           w
       )
       when map_size(w) == 6 or (map_size(w) == 7 and is_map_key(w, :glow_color)),
       do:
         l in 0..255 and c in 0..255 and is_list(status) and f in 0..255 and is_number(t) and
           is_number(g)

  defp wire?(_), do: false

  # ---------------------------------------------------------------------------
  # 热内核外部节点（`World.Thermal` 每次内核调用前取）
  # ---------------------------------------------------------------------------

  @doc """
  本次热提交作为内核外部节点的结构（按 id 升序）：带〈热〉（C_th 非空）且已落地。飞行中的结构不进热内核
  （设计 §5.3 C1-15 跳过第 0、2、11 步），已冻结人物命中交付的结构也不进（冻结期间不换热，沿 v1 合同）。
  休眠中的结构不进（设计 §5.3.2、切片 7），除非此刻被唤醒（`woken?/3`），每次组装都复核，被唤醒的结构在本次调用就
  重新参与换热：

  - 任一接触节点与端口温差已 ≥ 5 K（`MagicAdmission.wakes?/3`）；
  - 接触开始（决策稿 §11.3 #16，用户 2026-11-26 裁定 ①）：只对还在等首次导热边的〈遇〉结构（`awaiting_contact?/1`），
    此刻有世界接触候选（休眠判定用的接触节点格，`contact_temperatures/2`），或有人物报告碰到它（`Thermal.body_contacts/2`
    经 `touchable/1` 记下的接触）。依据：Box2D v2.4.1 `src/dynamics/b2_contact.cpp` 的 `b2Contact::Update`，非传感器接触
    `touching != wasTouching` 时 `SetAwake(true)` 两端（接触由无到有即唤醒休眠的刚体）。其余结构的休眠规则不变。
  """
  def heat_nodes(state) do
    all(state)
    |> Enum.filter(fn {id, e} ->
      thermal_node?(e) and (not MagicAdmission.asleep?(e) or woken?(state, id, e))
    end)
    |> Enum.sort()
  end

  @doc """
  人物可触碰的结构（`World.Thermal.body_contacts/2` 每次身体报告时取用，按 id 升序）：热内核节点，加上仍在等首次导热边的
  休眠〈遇〉结构——人物碰到它就是接触开始，下一次组装内核节点时 `heat_nodes/1` 据这条接触唤醒它（决策稿 §11.3 #16）。
  """
  def touchable(state) do
    all(state)
    |> Enum.filter(fn {id, e} ->
      thermal_node?(e) and
        (not MagicAdmission.asleep?(e) or awaiting_contact?(e) or woken?(state, id, e))
    end)
    |> Enum.sort()
  end

  # 能作为热内核外部节点的结构：带〈热〉（C_th 非空）、热端口开启、已落地、不在冻结交付中。
  defp thermal_node?(%{structure: s, body: body} = e),
    do:
      not Structure.folded?(s) and s.c_th_j_per_k != nil and s.thermal_enabled and
        body.flight == nil and not Map.has_key?(body, :infowave) and
        not Map.has_key?(e, :delivery)

  defp woken?(state, id, %{structure: s, body: body} = e) do
    temperatures = contact_temperatures(state, body)

    MagicAdmission.wakes?(elem(port(s, 0.0, state.magic), 0), temperatures, state.magic) or
      (awaiting_contact?(e) and (temperatures != [] or touched_by_body?(state, id)))
  end

  # 还在等首次导热边的结构：有读〈遇〉或 thermal.contact 的规则，且一生中还没出现过导热边（条目 `conducted`，随持久化）。
  defp awaiting_contact?(%{structure: s} = e),
    do:
      not Map.get(e, :conducted, false) and
        Enum.any?(s.rules, fn rule ->
          Enum.any?(rule.readings, fn
            %{kind: :contact} -> true
            %{kind: :signal, signal: "thermal.contact"} -> true
            _ -> false
          end)
        end)

  @doc """
  通用速率耦合倍率表（目录 v6）：汇总所有运行中、带 `rate_mods` 的结构在共处体素格上的等效倍率
  `%{cell => %{combustion_chem: k_eff, thermal_transport: k_eff}}`。
  每个结构取 `Semblance.span(body)` 经 `Access.writable?` / `Protection` 权限过滤并按目录 `rate_modulation.max_cells` 截断，
  等效倍率随相干度平滑回落：`k_eff = 1.0 + (k_cmd - 1.0) * clamp(coherence, 0.0, 1.0)` 并钳制到 `[k_min, k_max]`。
  """
  def rate_modifiers(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0

    all(state)
    |> Enum.sort()
    |> Enum.reduce(%{}, fn {_id, entry}, acc ->
      %{structure: s, body: body} = entry

      if not Structure.folded?(s) and s.status == :running and body.anchor_type != @body_anchor and
           s.rate_mods != %{} and not Map.has_key?(body, :infowave) and
           not Map.has_key?(entry, :delivery) do
        coh = Structure.coherence_value(s, catalog) |> max(0.0) |> min(1.0)
        cells = rate_cells(state, body, rm.max_cells)

        Enum.reduce(s.rate_mods, acc, fn {block, k_bp}, acc ->
          k_eff = rate_multiplier(k_bp, coh, k_min, k_max)

          if abs(k_eff - 1.0) < 1.0e-9 do
            acc
          else
            Enum.reduce(cells, acc, fn cell, acc ->
              Map.update(acc, cell, %{block => k_eff}, fn blocks ->
                Map.update(blocks, block, k_eff, fn prev ->
                  (prev * k_eff) |> max(k_min) |> min(k_max)
                end)
              end)
            end)
          end
        end)
      else
        acc
      end
    end)
  end

  def rate_modifiers(_state), do: %{}

  # 同一身体、同一热拍只接收一个倍率。倍率读取刚提交的造物，不另存效果副本。
  @doc "提交后，向在场角色送出本热拍内有效的最大促愈倍率及其绑定生命。"
  def publish_body_repair(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0
    dt_s = Structure.tick_ms() / 1000.0

    rates =
      all(state)
      |> Enum.reduce(%{}, fn
        {_id,
         %{
           body: %{anchor_type: @body_anchor, caster: cid, target_life_generation: life},
           structure:
             %Structure{fold_state: :unfolded, status: :running, rate_mods: %{bio_metabolism: bp}} =
                 structure
         } = entry},
        acc
        when not is_map_key(entry, :delivery) ->
          case state.magic_presence do
            %{^cid => %{pid: pid}} ->
              coh = Structure.coherence_value(structure, catalog) |> max(0.0) |> min(1.0)
              k = rate_multiplier(bp, coh, k_min, k_max)
              Map.update(acc, {cid, life, pid}, k, &max(&1, k))

            _ ->
              acc
          end

        _, acc ->
          acc
      end)

    Enum.each(rates, fn {{cid, life, pid}, effective_k} ->
      if effective_k > 1.0 do
        send(pid, {:body_repair, self(), life, effective_k, dt_s})

        Logger.info(
          "voxel_body_repair seq=#{state.seq} tick=#{commit_tick(state)} cid=#{cid} " <>
            "life_generation=#{life} effective_k=#{effective_k} dt_s=#{dt_s}"
        )
      end
    end)

    state
  end

  def publish_body_repair(state), do: state

  defp rate_multiplier(k_bp, coherence, k_min, k_max),
    do: (1.0 + (k_bp / 10_000.0 - 1.0) * coherence) |> max(k_min) |> min(k_max)

  defp rate_cells(state, body, max_cells) do
    Semblance.span(body)
    |> Enum.sort()
    |> Enum.filter(&Access.writable?({:character, body.caster}, state.protection, [&1]))
    |> Enum.take(max_cells)
  end

  # 最近一次身体报告记下了与该结构的触碰（`Thermal.body_contacts/2` 的 `{:structure, id, G}`，留到下一次热提交使用）。
  defp touched_by_body?(state, id),
    do:
      Enum.any?(state.bodies, fn {_, b} ->
        Enum.any?(b.contacts, &match?({:structure, ^id, _}, &1))
      end)

  # 休眠判定用的接触节点温度：物理体候选宏格里与其包围盒接触、且是未细分热节点的实占用格（与热内核接触边同一候选集；
  # 细分格不计，近似）。温度取属性记录（提交末已写回原生热域）。
  defp contact_temperatures(state, %{contact: %{mounted: true, target: target}}) do
    node = heat_target(target)
    [temperature(state, node)]
  end

  defp contact_temperatures(state, body) do
    for {x, y, z} <- Semblance.span(body),
        Semblance.contact(body, {{x * 1.0, y * 1.0, z * 1.0}, {x + 1.0, y + 1.0, z + 1.0}}) != nil,
        {target, _} = target_at({x * 8 + 4, y * 8 + 4, z * 8 + 4}, state),
        match?(%{granularity: 0}, target) and heat_node?(state, target),
        do: temperature(state, target)
  end

  @doc """
  结构节点在本次内核调用时的端口温度 T_port = T_ref + (E_th + 本拍已累计净热) / C_th（决策稿 §4.1）与限流参数
  `{Φ_cap, t_lo, t_hi}`（设计 §5.3.1：热端口 t_lo = T_ref，Q8 冷端口 t_lo = max(100 K, T_ref − (E_cap − E_op)/C_th)；
  t_hi = min(T_ref + (E_cap − E_op)/C_th, T_chk)）。
  """
  def port(%Structure{} = s, heat_j, %Catalog{runtime: rt}) do
    temperature = s.t_ref_k + (s.e_th_mj / 1000 + heat_j) / s.c_th_j_per_k
    room_k = (s.e_cap_mj - s.e_op_mj) / 1000 / s.c_th_j_per_k

    t_lo =
      if s.cold_port do
        max(100.0, s.t_ref_k - room_k)
      else
        s.t_ref_k * 1.0
      end

    t_hi =
      min(
        s.t_ref_k + room_k,
        rt.thermal_check_temperature_k * 1.0
      )

    {temperature,
     {max(0.0, s.phi_cap_w - s.absorbed_mj / Structure.tick_ms()), t_lo * 1.0, t_hi * 1.0}}
  end

  # ---------------------------------------------------------------------------
  # 每拍步进（热提交末，`World.Thermal.settle_run/2` 调用）
  # ---------------------------------------------------------------------------

  @doc """
  热提交拍 `tick`（= `commit_tick + 1`）的结构步进：拍首取齐干预场与上一热拍以来的终止释放剂量（取走待生效队列，决策稿
  §11.3 #6），按 id 升序对每个运行中结构取读数、调用 `Structure.step/4`，对触发的〈散〉调用 `respond/3`，执行沉积请求并
  记账；终止的结构移除、产出终止记录（live 2–6）并把释放事件追加进新的队列（下一热拍生效），其余按 Q4-4 分箱比较决定是否
  发状态增量。`heat` 是本拍内核给各结构节点的净热（J，`World.Thermal` 按调用累计）；`edges` 是本拍连上过导热边的结构
  及对端种类（`%{id => [:cell | :body]}`，同样按调用累计），用于〈遇〉的首次导热边（`step_one/10`）。

  返回 `{state, extra}`，`extra` 是随本次热事务下发的
  `%{structures: 删除或终止记录, structure_states: 完整记录, bursts: 本拍终止的能量爆发}`（没有变化的键省略）。调用方负责把 `thermal.commit_tick` 置为 `tick`。
  """
  def tick(state, tick, heat, edges) do
    now_us = MmoContracts.ServerTime.server_us(state.server_clock)
    {passages, state} = Map.pop(state, :wave_passages, %{})
    state = Supply.expire(state, now_us)
    structures = all(state)

    if structures == %{} do
      {close_field_interval(state, [], [], tick, now_us), %{}}
    else
      started = System.monotonic_time(:microsecond)
      catalog = catalog_for(state)

      # 已冻结人物命中交付的结构不步进（不出账、不计时、不触发），等目标接纳结果在投射物提交点终止（沿 v1 合同）；
      # 它们也不是干预场的目标（设计 §7.3 末条“冻结期不可驱散”）。
      # 移交冻结时不结算热耗，源片持久化拍号仍须可恢复。
      state =
        Enum.reduce(state.halo.pending_projectiles, state, fn {{_, sid, _}, _}, acc ->
          put_in(acc.thermal.structures[sid].structure.last_tick, tick)
        end)

      indexed = indexed_structures(structures)

      {waves, ordered} =
        Enum.split_with(indexed, fn {_, e} -> Map.has_key?(e.body, :infowave) end)

      state =
        Enum.reduce(waves, state, fn {id, _}, acc ->
          put_in(acc.thermal.structures[id].structure.last_tick, tick)
        end)

      reserve_step_heap(length(ordered))
      # 飞行波包只贡献实际经过的时窗，不能再按热拍末的位置算满一拍。
      neighbors = neighbor_index(ordered, catalog, now_us)

      passages =
        Enum.reduce(waves, passages, fn
          {_, %{body: %{flight: nil}} = e}, acc ->
            add_dwell(acc, state, e, neighbors, now_us)

          _, acc ->
            acc
        end)

      neighbors = Map.put(neighbors, :passages, passages)

      {illuminance, state} =
        VoxelRegion.World.LightSample.read(state, ordered, neighbors.sites, now_us)

      {state, feeds, balances} =
        Supply.prepare(state, ordered, neighbors.sites, heat, tick, now_us)

      # 第 0′ 步（设计 §5.3、§7.3）：任何结构步进之前，用拍首状态为全部目标取齐干预场，并给前摇中的施法者累计扰乱量。
      emitters = emitters(ordered, neighbors, tick, catalog)
      state = close_field_interval(state, waves, emitters, tick, now_us)
      fields = fields(state, emitters, ordered, neighbors, tick, catalog)
      state = windup_doses(state, emitters, tick, catalog)

      # 第 6 步的邻近终止释放剂量（设计 §5.5；决策稿 §11.3 #6）：上一热拍以来的全部释放按拍首位置取齐、用完清空；
      # 本拍的终止追加进新的队列，下一热拍生效。
      {releases, state} = take_releases(state)
      doses = release_doses(state, releases, ordered, neighbors, tick, catalog)

      # 动量切片 3c（C4）：拍首取走本拍累计的角色单向接触载荷并清空待结算表。
      {contact_loads, state} = take_contact_loads(state)

      # 触发预算（设计 §5.4，规则在 `MagicAdmission`）：拍首先按（首次推迟拍号, id）为推迟队列预占，余下的给本拍新触发。
      queued =
        for {id, e} <- ordered, item <- Map.get(e, :deferred, []), do: {id, e.body.caster, item}

      {claimed, budget} =
        MagicAdmission.claim_deferred(queued, MagicAdmission.trigger_budget(catalog))

      acc = %{
        state: state,
        ended: 0,
        records: %{},
        states: %{},
        bursts: %{},
        readings: %{},
        logs: [],
        step_spans: [],
        rounding: 0.0,
        budget: budget,
        claimed: claimed,
        fired: 0,
        sleep: %{asleep: 0, woke: 0, slept: 0}
      }

      acc =
        Enum.reduce(ordered, acc, fn {id, _}, acc ->
          step_started = System.monotonic_time(:microsecond)

          # 截流可在拍首改变吸收量和链记录，输入取准备后的条目，预算与账目仍由 acc 依次提交。
          entry = Map.fetch!(state.thermal.structures, id)

          imposed = %{
            illuminance_bp: Map.get(illuminance, id),
            feeds: Map.get(feeds, id, []),
            fields: Map.get(fields, id, []),
            release_doses: Map.get(doses, id, []),
            contact_loads: Map.get(contact_loads, id, %{})
          }

          acc =
            step_one(
              acc,
              id,
              entry,
              tick,
              Map.get(heat, id, 0.0),
              Map.get(edges, id),
              neighbors,
              imposed,
              catalog,
              now_us
            )

          ended_at = System.monotonic_time(:microsecond)
          %{acc | step_spans: [{id, step_started, ended_at} | acc.step_spans]}
        end)

      state =
        %{acc.state | thermal: Map.delete(acc.state.thermal, :mech_dissipation_w)}

      ended = acc.ended

      # 按结构处理顺序同步发出本拍事件，格式化与日志处理仍计入整拍 elapsed_us。
      Enum.each(Enum.reverse(acc.logs), &emit_step_log/1)
      log_triggers(state, tick, acc)
      log_sleep(tick, acc.sleep)
      {total_us, max_us} = step_times(tick, acc.step_spans)

      Logger.info(
        "voxel_structure_tick tick=#{tick} structures=#{map_size(structures)} awake_nodes=#{map_size(heat)} " <>
          "step_us_total=#{total_us} step_us_max=#{max_us} ended=#{ended} " <>
          "deltas=#{map_size(acc.states)} rounding_mj=#{acc.rounding} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
      )

      extra =
        [
          structures: acc.records,
          structure_states: acc.states,
          bursts: acc.bursts,
          caster_energy: balances
        ]
        |> Enum.reject(fn {_, m} -> m == %{} end)
        |> Map.new()

      {state, extra}
    end
  end

  # 拍号和起止时间供 OTP 调用追踪对齐 GC 与调度事件，日志仍统计完整单步墙钟。
  defp step_times(_tick, spans) do
    Enum.reduce(spans, {0, 0}, fn {_, started, ended}, {total, worst} ->
      elapsed = ended - started
      {total + elapsed, max(worst, elapsed)}
    end)
  end

  # 在拍首建索引前按实测分配量预留本拍空间，仅在年轻代余量不足时回收，
  # 避免步进中途复制 World 活值。回收仍计入整拍墙钟，退出时恢复原进程设置。
  defp reserve_step_heap(count) do
    {:garbage_collection_info, info} = Process.info(self(), :garbage_collection_info)
    reserve = count * 4096

    if info[:heap_block_size] - info[:heap_size] - info[:stack_size] < reserve do
      {:min_heap_size, min_heap} = Process.info(self(), :min_heap_size)
      Process.flag(:min_heap_size, max(min_heap, reserve * 2))

      try do
        :erlang.garbage_collect(self(), type: :minor)
      after
        Process.flag(:min_heap_size, min_heap)
      end
    end
  end

  defp emit_step_log({:contact, id, caster, tick, peers, asleep}) do
    Logger.info(
      "voxel_structure_contact sid=#{inspect(id)} cid=#{caster} tick=#{tick} peers=#{peers |> Enum.sort() |> Enum.join(",")} " <>
        "woke=#{asleep}"
    )
  end

  defp emit_step_log({:feed, id, tick, metrics, waste}) do
    Logger.info(
      "voxel_feed_input sid=#{inspect(id)} tick=#{tick} input_w=#{metrics.input_power_w} absorbed_w=#{metrics.absorbed_power_w} waste_mj=#{waste}"
    )
  end

  defp emit_step_log({:adjust_rejected, id, caster, reason}) do
    Logger.warning(
      "voxel_magic_adjust sid=#{inspect(id)} cid=#{caster} decision=reject reason=#{reason}"
    )
  end

  defp emit_step_log({:optics, s}), do: log_optics(s)

  defp emit_step_log({:state, id, tick, metrics, wire, temperature}) do
    Logger.info(
      "voxel_structure_state sid=#{inspect(id)} tick=#{tick} load=#{metrics.load} x_star=#{metrics.steady_load} " <>
        "env=#{metrics.env} coherence=#{metrics.coherence} status=#{inspect(wire.status)} temperature_k=#{temperature} glow_color=#{wire.glow_color} glow_w=#{wire.glow_w}"
    )
  end

  defp emit_step_log({:burst, id, body, released_mj, bursts}),
    do: log_burst(id, body, released_mj, bursts)

  defp emit_step_log(
         {:load_end, seq, id, body, ending, tick, released_mj, deposit, site, reason}
       ),
       do: log_end(%{seq: seq}, id, body, ending, tick, released_mj, deposit, site, reason)

  defp emit_step_log(
         {:end, seq, id, body, live, ending, tick, released_mj, deposit, site, spawned, flight}
       ) do
    cell_count = deposit |> Map.get(:cells, MapSet.new()) |> MapSet.size()

    Logger.info(
      "voxel_structure_end seq=#{seq + 1} sid=#{inspect(id)} cid=#{body.caster} live=#{live} type=#{ending} tick=#{tick} " <>
        "released_mj=#{released_mj} heat_mj=#{deposit.heat_mj} radiation_mj=#{deposit.radiation_mj} " <>
        "thermal_mj=#{deposit.thermal_mj} cell=#{inspect(site.deposit && Damage.macro(site.deposit))} protected=#{site.protected}" <>
        if(spawned > 0, do: " split_spawned=#{spawned}", else: "") <>
        if(cell_count > 1, do: " cells=#{cell_count}", else: "") <>
        if(flight,
          do: " in_flight=true flight_s=#{body.flight_s} path_m=#{path_m(body)}",
          else: ""
        )
    )
  end

  defp log_optics(s) do
    Logger.info(
      "voxel_magic_ports sid=#{inspect(s.id)} tick=#{s.last_tick} folded=#{Structure.folded?(s)} fold_state=#{s.fold_state} unfold_remaining_ticks=#{s.unfold_remaining_ticks} appearance_enabled=#{inspect(s.appearance_enabled)} illuminance_bp=#{inspect(s.illuminance_bp)}"
    )
  end

  defp log_triggers(state, tick, acc) do
    since = for {_, e} <- all(state), item <- Map.get(e, :deferred, []), do: item.since

    if acc.fired > 0 or since != [],
      do:
        Logger.info(
          "voxel_structure_triggers tick=#{tick} fired=#{acc.fired} deferred=#{length(since)} " <>
            "oldest_deferred_tick=#{Enum.min(since, fn -> 0 end)} region_left=#{acc.budget.region}"
        )
  end

  defp log_sleep(_tick, %{asleep: 0, woke: 0, slept: 0}), do: :ok

  defp log_sleep(tick, sleep),
    do:
      Logger.info(
        "voxel_structure_sleep tick=#{tick} asleep=#{sleep.asleep} woke=#{sleep.woke} slept=#{sleep.slept}"
      )

  # 只求本结构的候选结果。重力修正会重算终止拍，候选阶段不扣款、不沉积、不输出事件。
  defp calculate_step(s, inputs, tick, catalog, entry, state, acc) do
    {stepped, out} = Structure.step(s, inputs, tick, catalog)

    logs =
      if inputs.feed_mj > 0 or out.metrics.absorbed_power_w > 0 do
        event = {:feed, s.id, tick, out.metrics, out.ledger.out.feed_rejected_mj}
        [event | acc.logs]
      else
        acc.logs
      end

    # 第 12 步之后（设计 §5.4、魔法 v3）：先执行本结构已预占预算的推迟项（按首次推迟拍号），再按优先级为本拍新触发取预算；
    # 取不到的推迟（同一规则至多一项）。非终止响应（resp.adjust）执行后继续推进其余触发；遇到终止响应（resp.release）即终止。
    claimed = Map.get(acc.claimed, s.id, [])
    queue = Map.get(entry, :deferred, []) -- claimed

    {final, {responses_out, logs}, contact?, budget, queue, fired} =
      cond do
        stepped.status == :running and claimed == [] and out.triggered == [] ->
          {stepped, {[], logs}, false, acc.budget, queue, 0}

        stepped.status == :running ->
          candidates = Enum.map(claimed, &{:paid, &1}) ++ Enum.map(out.triggered, &{:new, &1})

          run_triggers(
            stepped,
            candidates,
            acc.budget,
            queue,
            entry.body.caster,
            tick,
            state,
            inputs.now_us,
            0,
            {[], logs}
          )

        true ->
          # 本拍先行终止（衰竭等）：预占的预算退回给其后的结构，推迟队列随结构消失。
          {stepped, {[], logs}, false,
           Enum.reduce(claimed, acc.budget, fn _, b ->
             MagicAdmission.return_trigger(b, entry.body.caster)
           end), [], 0}
      end

    {stepped, out, final, responses_out, logs, contact?, budget, queue, fired}
  end

  # `peers`：本拍该结构连上过的导热边对端种类（没有为 nil）。`imposed`：拍首为它取齐的外来扰乱——干预场 `fields` 与
  # 邻近终止释放剂量 `release_doses`（都只依赖拍首状态与上一拍以来的释放，与处理顺序无关）。
  defp step_one(acc, id, entry, tick, heat_j, peers, neighbors, imposed, catalog, now_us) do
    %{structure: s, body: body} = entry
    state = acc.state
    position = Map.fetch!(neighbors.sites, id).position
    {site, readings} = step_site(state, body, position, acc.readings)
    acc = %{acc | readings: readings}

    # 〈遇〉（设计 §5.4“热拍中本节点首次出现导热边”，决策稿 §11.3 #16）：一生只有一次，出生时就贴着的边在第 1 拍算首次
    # （用户 2026-11-26 裁定 ②）；投射物命中 / 落地是另一个求值点，之后的首次导热边照样再算一次（裁定 ③）。读数丢失时
    # 接触由 `Structure` 的读数待决保持到下一拍（R5），这里不重复给。
    first_edge = peers != nil and awaiting_contact?(entry)

    acc =
      if first_edge do
        event = {:contact, id, body.caster, tick, peers, MagicAdmission.asleep?(entry)}
        %{acc | logs: [event | acc.logs]}
      else
        acc
      end

    # 动量切片 3c / 4b（C4 / C5）：汇总本热拍（0.5 s）内角色对本结构的单向接触载荷，求出 contact.pressure（N，lin16）、
    # 机械冲击载荷与平台抬升/推挡正机械功 work_mj（整数 mJ）；静立支撑不触发冲量破坏，高速撞击按 cpl.contact 承载扣段，
    # work_mj 从 e_op_mj 单向扣减并严格记入 structure_mech_work_mj。
    {pressure_n, mech_hit?, impact_load_mj, total_work_mj} =
      summarize_contact_loads(Map.get(imposed, :contact_loads, %{}), s)

    {s, state, early_end} =
      if impact_load_mj > 0 do
        {s_loaded, load_out} = Structure.apply_contact_load(s, impact_load_mj, catalog)

        {reqs, ledgers, mech_budget_mj} =
          reserve_burst_mech(
            state,
            load_out.requests,
            [load_out.ledger],
            load_out.events,
            body,
            catalog
          )

        {state, load_deposit} = execute(state, site, reqs)
        state = account(state, ledgers, load_deposit)

        {s_loaded, state,
         if(s_loaded.status != :running,
           do: {load_out, load_deposit, mech_budget_mj, "hit=character_load"}
         )}
      else
        {s, state, nil}
      end

    {s, state, early_end} =
      if s.status == :running and total_work_mj > 0 do
        {s_worked, work_out} = Structure.apply_mech_work(s, total_work_mj, catalog)

        {reqs, ledgers, mech_budget_mj} =
          reserve_burst_mech(
            state,
            work_out.requests,
            [work_out.ledger],
            work_out.events,
            body,
            catalog
          )

        {state, work_deposit} = execute(state, site, reqs)
        state = account(state, ledgers, work_deposit)

        {s_worked, state,
         if(s_worked.status != :running,
           do: {work_out, work_deposit, mech_budget_mj, "cause=mech_work"}
         )}
      else
        {s, state, early_end}
      end

    if s.status != :running do
      state = Supply.settle(state, imposed.feeds, 0)
      {:terminated, ending} = s.status
      {end_out, end_deposit, mech_budget_mj, reason_tag} = early_end
      claimed = Map.get(acc.claimed, id, [])

      budget =
        Enum.reduce(claimed, acc.budget, fn _, b ->
          MagicAdmission.return_trigger(b, body.caster)
        end)

      released_mj =
        Enum.sum(for {:terminated, _, %{released_mj: mj}} <- end_out.events, do: mj)

      wire = Structure.refresh_wire(s, entry.wire, catalog)
      state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}

      {state, bursts, logs} =
        step_release(state, id, site.position, released_mj, body, wire.temperature_k, acc.logs,
          mech_budget_mj: mech_budget_mj,
          now_us: now_us
        )

      {body, _flight} = settle_flight(body)

      event =
        {:load_end, state.seq, id, body, ending, tick, released_mj, end_deposit, site, reason_tag}

      %{
        acc
        | state: state,
          logs: [event | logs],
          budget: budget,
          records:
            Map.put(
              acc.records,
              id,
              record(body, with_flight(wire, false), Codec.structure_end_live(ending))
            ),
          bursts: Map.merge(acc.bursts, bursts),
          ended: acc.ended + 1
      }
    else
      rate_env = rate_disturbance_env(state, s, body, catalog)

      offered = Supply.total(imposed.feeds)

      inputs = %{
        illuminance_bp: imposed.illuminance_bp,
        net_heat_j: heat_j,
        feed_w: offered / Structure.tick_ms(),
        feed_mj: offered,
        temperature_k: site.measured_k,
        local_temperature_k: site.temperature_k,
        cell_heat_capacity_j_per_k: site.cell_c,
        embedded: site.embedded,
        neighbors: neighbors_of(neighbors, id, position, catalog),
        fields: imposed.fields,
        release_doses: imposed.release_doses,
        contact: first_edge,
        contact_hit: first_edge or mech_hit?,
        contact_pressure: pressure_n,
        rate_env: rate_env,
        now_us: now_us
      }

      trial = calculate_step(s, inputs, tick, catalog, entry, state, acc)

      # 只在有质量的飞行体终止或分裂时，按当前轨迹中心结清本段重力功。
      # 存活者仍沿原锚点推进，供能与响应一律只提交最终结果一次。
      {state, result} =
        case trial do
          {_, _, %{status: {:terminated, _}}, _, _, _, _, _, _}
          when body.flight != nil and not body.massless and is_number(body.mass_g) and
                 body.mass_g > 0 ->
            {state, settled} = settle_gravity(state, s, body, position)
            {state, calculate_step(settled, inputs, tick, catalog, entry, state, acc)}

          _ ->
            {state, trial}
        end

      {stepped, out, final, responses_out, logs, contact?, budget, queue, fired} = result
      state = Supply.settle(state, imposed.feeds, offered - out.ledger.out.feed_rejected_mj)
      acc = %{acc | budget: budget, fired: acc.fired + fired, logs: logs}

      # 链的退热由 Supply.settle/3 在付款者脚下结算，结构沉积只消费其余请求。
      direct =
        if out.ledger.out.feed_rejected_mj == 0,
          do: out.requests,
          else: Enum.reject(out.requests, &match?({:caster_heat, _}, &1))

      {requests, ledgers} =
        case responses_out do
          [] ->
            {direct, [out.ledger]}

          responses ->
            {direct ++ Enum.flat_map(responses, & &1.requests),
             [out.ledger | Enum.map(responses, & &1.ledger)]}
        end

      {requests, ledgers, mech_budget_mj} =
        if final.status == :running do
          {requests, ledgers, 0}
        else
          events = out.events ++ Enum.flat_map(responses_out, & &1.events)
          reserve_burst_mech(state, requests, ledgers, events, body, catalog)
        end

      {state, deposit} = execute(state, site, requests)
      state = account(state, ledgers, deposit)
      rounding = out.ledger.heat_rounding_mj
      wire_source = if final.status == :running, do: final, else: stepped
      wire = with_flight(Structure.wire({wire_source, out}), body.flight != nil)

      case final.status do
        :running ->
          # 第 11 步热节点休眠（设计 §5.3.2、Q7-W2，规则在 `MagicAdmission`）：已落地的热结构拍末判平静，连续计数达到
          # `sleep_after/0` 即休眠（下一拍起不进热内核、线上 status 位 5）。飞行中与无〈热〉的结构不判，计数为 0。
          was_asleep = MagicAdmission.asleep?(entry)

          calm =
            if not Structure.folded?(final) and s.c_th_j_per_k != nil and body.flight == nil do
              port_k = elem(port(final, 0.0, catalog), 0)
              net_w = heat_j / (Structure.tick_ms() / 1000)

              # 平静判据先看净热流；只有需要检查温差时才展开接触格，判据仍由准入模块持有。
              temperatures = Stream.flat_map([body], &contact_temperatures(state, &1))
              calm? = MagicAdmission.calm?(port_k, temperatures, net_w, catalog)

              MagicAdmission.next_calm(Map.get(entry, :calm, 0), calm?)
            else
              0
            end

          asleep = calm >= MagicAdmission.sleep_after()
          wire = with_sleep(wire, asleep)
          acc = %{acc | sleep: sleep_counts(acc.sleep, was_asleep, asleep)}
          changed = bins(wire) != bins(entry.wire)

          states =
            if changed, do: Map.put(acc.states, id, record(body, wire, 1)), else: acc.states

          # 可观测面（AGENTS §3）：随状态增量（分箱改变时，每结构每拍至多一行）记下装载、稳态线与 env，越线可直接对照 x*。
          logs =
            if changed do
              [{:state, id, tick, out.metrics, wire, site.measured_k} | acc.logs]
            else
              acc.logs
            end

          logs =
            if final.fold_state != s.fold_state or final.illuminance_bp != s.illuminance_bp or
                 final.appearance_enabled != s.appearance_enabled do
              [{:optics, final} | logs]
            else
              logs
            end

          entry =
            %{entry | structure: final, wire: wire}
            |> optional(:deferred, queue, [])
            |> optional(:calm, calm, 0)
            |> optional(:conducted, Map.get(entry, :conducted, false) or first_edge, false)

          state = put_entry(state, id, entry)
          %{acc | state: state, states: states, logs: logs, rounding: acc.rounding + rounding}

        {:terminated, type} ->
          # 终止类型即线上事件（Codec 唯一定义编号）。在飞行中终止（衰竭、〈满〉〈时〉触发的〈散〉等）的结构就地释放：
          # 终态快照的落点与飞行终点取飞行驱动已推进到的位置（释放落不进格，全部计入辐射账，见 `site/3`）。
          ending = if contact? and body.ends_on_contact, do: :contact, else: type

          state =
            if ending == :collapsed and (is_boolean(s.receive_enabled) or s.absorber != nil),
              do:
                update_in(state.thermal, &Map.update(&1, :feed_collapses, 1, fn n -> n + 1 end)),
              else: state

          live = Codec.structure_end_live(ending)

          released_mj =
            Enum.sum(
              for {:terminated, _, %{released_mj: mj}} <-
                    out.events ++ Enum.flat_map(responses_out, & &1.events),
                  do: mj
            )

          state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}
          {state, spawned_records} = spawn_split_fragments(state, entry, requests, site)

          {state, bursts, logs} =
            step_release(
              state,
              id,
              site.position,
              released_mj,
              body,
              wire.temperature_k,
              acc.logs,
              mech_budget_mj: mech_budget_mj
            )

          {body, flight} = settle_flight(body)

          event =
            {:end, state.seq, id, body, live, ending, tick, released_mj, deposit, site,
             map_size(spawned_records), flight}

          %{
            acc
            | state: state,
              logs: [event | logs],
              records:
                acc.records
                |> Map.put(id, record(body, with_flight(wire, false), live))
                |> Map.merge(spawned_records),
              bursts: Map.merge(acc.bursts, bursts),
              ended: acc.ended + 1,
              rounding: acc.rounding + rounding
          }
      end
    end
  end

  # ---------------------------------------------------------------------------
  # 飞行终点（切片 5，决策稿 §5.1；`World.Projectiles` 在投射物提交点调用）
  # ---------------------------------------------------------------------------

  @doc """
  飞行在墙钟飞行时长 `age_s`、中心 `point` 处碰到地形 `target`（canonical 求交的实占用目标）。投射物提交点上依次：

  1. 落地：飞行结束，接触格取命中的未细分宏格（释放、泄漏沉积与热接触都按它，执行时复核持有者）；
  2. 动能出口 `Structure.settle_kinetic/1`：动能在命中格沉积为热（设计 §5.3.3 R7③）；
  3. 〈遇〉：按 `last_tick + 1` 调 `Structure.evaluate_rules/4`（含读数丢失）。触发〈散〉即 `respond/3` 就地终止，读〈遇〉的
     规则记 live 2（终态快照的落点即命中点）；丢失时接触保持待决，结构作为静止结构留下，下一热拍重判（设计 §5.4 R5）。

  Q5-3（已定：实现决策，见决策稿 §11.3 #13）：从上一拍到命中这段不足一拍的维持费不补记，差额随释放入账（账目仍闭合）。
  返回 `{state, extra}`，`extra` 是这笔投射物提交事务随附下发的结构记录。
  """
  def land(state, id, age_s, point, target, pose_now_us \\ nil) do
    entry = Map.fetch!(all(state), id)
    catalog = catalog_for(state)
    now_us = pose_now_us || MmoContracts.ServerTime.server_us(state.server_clock)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: contact(target)}
    v_p = Semblance.velocity(body.velocity, age_s, body.massless)
    traj_pos = Semblance.position(body.origin, body.velocity, age_s, body.massless)
    has_contact_layer = Structure.contact_enabled?(entry.structure) or :conduct in body.coupling

    {state, damage_rows, dead_targets, impact_burst} =
      if has_contact_layer and is_number(body.mass_g) and body.mass_g > 0 do
        impact_mj = Momentum.structure_contact_load_mj(body.mass_g, v_p)
        {state, rows, dead} = apply_voxel_mechanical_hit(state, body, target, impact_mj)
        rad = max(elem(body.half, 0) * 2.0, 0.5)

        burst =
          tag_burst_parent(
            Bursts.mechanical_impact(id, point, rad, impact_mj, now_us, entry.wire.temperature_k),
            id
          )

        {state, rows, dead, burst}
      else
        {state, [], [], %{}}
      end

    # C8 (#08)：重力功严格按命中时刻的弹道中心 traj_pos 计算（不吃贴面外移半尺寸），零时不产生假重力功；
    # 投掷带〈铰〉结构落地后按实际落点重绑枢轴，避免沿用施放时预测落点导致运动几何错位。
    {state, s} = settle_gravity(state, entry.structure, body, traj_pos)
    s = rebind_hinge(s, point, now_us)
    {s, kinetic} = Structure.settle_kinetic(s)

    {site, state} = site_at(state, body)
    {s, triggered} = evaluate_hit(s, site, body, now_us, catalog)

    {state, extra} =
      finish_contact(
        state,
        id,
        %{entry | body: body},
        s,
        [kinetic],
        triggered,
        site,
        if(target in [:vehicle, :mechanism], do: target, else: :terrain),
        now_us
      )

    extra = merge_bursts(extra, impact_burst)

    extra =
      if damage_rows != [] or dead_targets != [] do
        Map.put(extra, :_voxel_damage, %{rows: damage_rows, dead: dead_targets})
      else
        extra
      end

    {state, extra}
  end

  # 单拍连续穿甲上限，防止异常零防御几何死循环。
  @max_pierce_voxels 8
  # 与 Momentum.voxel_mechanical_damage 同口径的体素击碎机械能换算（200 J/HP）。
  @pierce_j_per_hp 200.0

  @doc """
  电磁高速多格连续穿甲（路线 B 工坊轨道炮与路线 C 魔法 `cpl.conduct` 共用）：
  当携带 `:conduct` 耦合且 `mass_g > 0` 的飞行结构命中可破坏非液体体素格时：
  - 以与 `Momentum.voxel_mechanical_damage/2` 同口径计算击碎该格所需动能 `break_j = (hp + defense) * 200.0`；
  - 若结构当前动能 `kinetic_mj > break_mj`，立即击碎该格并记入 `dead`，按 `Structure.consume_kinetic_work/2`
    整数扣除 `kinetic_mj` 计入 `structure_mech_work_mj`，追加独立 `Bursts.mechanical_impact`，按剩余动能重算速度
    `v' = sqrt(2 * E'_k / m)` 并沿当前射线继续穿行后续格（单拍上限 8 格）；
  - 剩余动能不足以击穿下一格时，在阻停格走正常 `land/5` 结算机械伤与终态 `fire.blast`；
  - 穿出墙体进入空域时，刷新飞行弹道锚点并保留降低后的速度继续飞行。
  """
  def pierce_terrain(state, id, t_hit, point, target, age, sampled_or_ctx) do
    entry = Map.fetch!(all(state), id)
    body = entry.body
    ctx = normalize_pierce_ctx(sampled_or_ctx, state)
    v_hit = Semblance.velocity(body.velocity, t_hit, body.massless)
    rem_dt = max(0.0, age - t_hit)
    acc = new_pierce_acc(body, ctx)

    pierce_step(
      state,
      id,
      entry,
      entry.structure,
      body,
      t_hit,
      point,
      target,
      v_hit,
      rem_dt,
      ctx.through_us,
      ctx.pose_now_us,
      acc
    )
  end

  @doc """
  高速电磁弹（`:conduct` + `mass_g > 0`）命中 `cpl.contact` 护盾的统一贯通入口（D3-A）：
  若当前动能大于护盾剩余承载破盾功 `break_mj`，扣除破盾功并按余速在真实 `rem_dt` 内继续沿同一
  地形 / 护盾 / 人物优先级贯通；否则按普通 `hit_structure/7` 阻停。
  """
  def pierce_structure(state, id, target_id, t_hit, point, normal, age, sampled_or_ctx) do
    entry = Map.fetch!(all(state), id)
    body = entry.body
    ctx = normalize_pierce_ctx(sampled_or_ctx, state)
    v_hit = Semblance.velocity(body.velocity, t_hit, body.massless)
    rem_dt = max(0.0, age - t_hit)
    acc = new_pierce_acc(body, ctx)

    pierce_structure_step(
      state,
      id,
      entry,
      entry.structure,
      body,
      target_id,
      t_hit,
      point,
      normal,
      v_hit,
      rem_dt,
      ctx.through_us,
      ctx.pose_now_us,
      acc
    )
  end

  defp normalize_pierce_ctx(%{sampled_us: sampled_us} = ctx, state) do
    candidates =
      case Map.get(ctx, :candidates) do
        list when is_list(list) ->
          list

        nil ->
          case Map.get(ctx, :hit) do
            {_frac, target} -> [target]
            _ -> []
          end
      end

    now = MmoContracts.ServerTime.server_us(state.server_clock)

    %{
      through_us: Map.get(ctx, :through_us, sampled_us || now),
      sampled_us: sampled_us || now,
      pose_now_us: Map.get(ctx, :pose_now_us) || now,
      actor: Map.get(ctx, :actor),
      candidates: candidates
    }
  end

  defp normalize_pierce_ctx(sampled_us, state) do
    now = MmoContracts.ServerTime.server_us(state.server_clock)

    %{
      through_us: sampled_us || now,
      sampled_us: sampled_us || now,
      pose_now_us: sampled_us || now,
      actor: nil,
      candidates: []
    }
  end

  defp new_pierce_acc(body, ctx) do
    %{
      rows: [],
      dead: [],
      bursts: %{},
      extra: %{},
      broken_keys: MapSet.new(),
      broken_shields: MapSet.new(),
      count: 0,
      launch_origin: Map.get(body, :launch_origin, body.origin),
      actor: ctx.actor,
      sampled_us: ctx.sampled_us,
      candidates: ctx.candidates
    }
  end

  defp pierce_step(
         state,
         id,
         entry,
         s,
         body,
         t_hit,
         point,
         target,
         v_now,
         rem_dt,
         sampled_us,
         pose_now_us,
         acc
       ) do
    traj_pos = Semblance.position(body.origin, body.velocity, t_hit, body.massless)
    {state, s} = settle_gravity(state, s, body, traj_pos)

    case pierce_break_mj(state, body, target, acc.count) do
      {:pierce, existing, break_mj} when s.kinetic_mj > break_mj ->
        row = %{existing | hp: 0.0, flags: 1, seq: state.seq + 1, request_id: 0}
        {next_s, work_out} = Structure.consume_kinetic_work(s, break_mj)
        state = account(state, [work_out.ledger], zero_deposit())

        # 每击穿一格按本事务有序序号编号，并携带内部父引用供视窗投影对齐。
        burst_id = {state.seq + 1, acc.count + 1}
        rad = max(elem(body.half, 0) * 2.0, 0.5)

        impact_burst =
          tag_burst_parent(
            Bursts.mechanical_impact(
              burst_id,
              target_center(target),
              rad,
              break_mj,
              pose_now_us,
              entry.wire.temperature_k
            ),
            id
          )

        m_kg = body.mass_g / 1000.0
        v_rem = :math.sqrt(2.0 * (next_s.kinetic_mj / 1000.0) / m_kg)
        {ux, uy, uz} = unit_velocity(v_now, body.velocity)
        next_v = {ux * v_rem, uy * v_rem, uz * v_rem}

        next_acc = %{
          acc
          | rows: [row | acc.rows],
            dead: [row | acc.dead],
            bursts: Map.merge(acc.bursts, impact_burst),
            broken_keys: MapSet.put(acc.broken_keys, Damage.key(target)),
            count: acc.count + 1
        }

        Logger.info(
          "voxel_railgun_pierce sid=#{inspect(id)} cid=#{body.caster} step=#{next_acc.count} " <>
            "cell=#{inspect(Damage.macro(target))} material=#{target.material} break_mj=#{break_mj} " <>
            "rem_kinetic_mj=#{next_s.kinetic_mj} v_rem_mps=#{Float.round(v_rem, 2)}"
        )

        continue_after_pierce(
          state,
          id,
          entry,
          next_s,
          body,
          point,
          next_v,
          rem_dt,
          sampled_us,
          pose_now_us,
          next_acc
        )

      _ ->
        # 阻停格：重力功已按弹道中心 traj_pos 结清，锚定到 traj_pos 后走正常 `land/6` 触发终态撞击与爆发（不再二次计重力功）。
        {state, land_age} =
          anchor_for_stop(
            state,
            id,
            entry,
            s,
            body,
            t_hit,
            traj_pos,
            v_now,
            sampled_us,
            acc.count > 0 or t_hit > 0.0
          )

        {state, land_extra} = land(state, id, land_age, point, target, pose_now_us)
        land_extra = preserve_launch_origin(land_extra, id, acc.launch_origin)
        {state, merge_pierce_extra(land_extra, acc)}
    end
  end

  defp pierce_structure_step(
         state,
         id,
         entry,
         s,
         body,
         target_id,
         t_hit,
         point,
         normal,
         v_now,
         rem_dt,
         sampled_us,
         pose_now_us,
         acc
       ) do
    traj_pos = Semblance.position(body.origin, body.velocity, t_hit, body.massless)
    {state, s} = settle_gravity(state, s, body, traj_pos)
    catalog = catalog_for(state)
    shield_entry = Map.get(all(state), target_id)

    # C8 (#11)：先消费已到达 World 的护盾待结算角色载荷与做功；若已因此崩解则直接续飞，避免丢功或重复扣破盾功。
    {state, shield_entry, acc} =
      case shield_entry do
        nil ->
          {state, nil, acc}

        se ->
          {shield_site, state} = site_at(state, se, pose_now_us)

          case consume_pending_load_for(state, target_id, se, shield_site, catalog, pose_now_us) do
            {:running, state, updated_s} ->
              updated_se = %{se | structure: updated_s}
              {put_entry(state, target_id, updated_se), updated_se, acc}

            {:terminated, state, end_extra, e3_job} ->
              e3_job.()

              next_acc = %{
                acc
                | extra: merge_extra(acc.extra, end_extra),
                  broken_shields: MapSet.put(acc.broken_shields, target_id)
              }

              {state, nil, next_acc}
          end
      end

    case shield_entry do
      nil ->
        continue_after_pierce(
          state,
          id,
          entry,
          s,
          body,
          point,
          v_now,
          rem_dt,
          sampled_us,
          pose_now_us,
          acc
        )

      se ->
        # D3-A (#03)：直接由 Structure.break_load_mj/2 用与 apply_contact_load 同一微单位整数口径给出最小破盾载荷。
        break_opt =
          if acc.count < @max_pierce_voxels,
            do: Structure.break_load_mj(se.structure, catalog),
            else: :none

        case break_opt do
          {:ok, break_mj} when s.kinetic_mj > break_mj ->
            {shield_s, load_out} = Structure.apply_contact_load(se.structure, break_mj, catalog)
            {shield_site, state} = site_at(state, se, pose_now_us)

            {state, shield_extra, true = _collapsed, shield_failed} =
              settle_shield_hit(
                state,
                target_id,
                se,
                shield_s,
                load_out,
                shield_site,
                pose_now_us
              )

            {next_s, work_out} = Structure.consume_kinetic_work(s, break_mj)
            state = account(state, [work_out.ledger], zero_deposit())

            burst_id = {state.seq + 1, acc.count + 1}
            impact_radius = max(elem(se.body.half, 0), elem(body.half, 0))
            impact_temp = max(entry.wire.temperature_k, se.wire.temperature_k)

            impact_burst =
              tag_burst_parent(
                Bursts.mechanical_impact(
                  burst_id,
                  point,
                  impact_radius,
                  break_mj,
                  pose_now_us,
                  impact_temp
                ),
                id
              )

            m_kg = body.mass_g / 1000.0
            v_rem = :math.sqrt(2.0 * (next_s.kinetic_mj / 1000.0) / m_kg)
            {ux, uy, uz} = unit_velocity(v_now, body.velocity)
            next_v = {ux * v_rem, uy * v_rem, uz * v_rem}

            next_acc = %{
              acc
              | bursts: Map.merge(acc.bursts, impact_burst),
                extra: merge_extra(acc.extra, shield_extra),
                broken_shields: MapSet.put(acc.broken_shields, target_id),
                count: acc.count + 1
            }

            Logger.info(
              "voxel_railgun_pierce_shield sid=#{inspect(id)} target_sid=#{inspect(target_id)} cid=#{body.caster} " <>
                "step=#{next_acc.count} break_mj=#{break_mj} shield_failed=#{shield_failed} " <>
                "rem_kinetic_mj=#{next_s.kinetic_mj} v_rem_mps=#{Float.round(v_rem, 2)}"
            )

            continue_after_pierce(
              state,
              id,
              entry,
              next_s,
              body,
              point,
              next_v,
              rem_dt,
              sampled_us,
              pose_now_us,
              next_acc
            )

          _ ->
            {state, stop_age} =
              anchor_for_stop(state, id, entry, s, body, t_hit, traj_pos, v_now, sampled_us, true)

            {state, hit_extra} =
              hit_structure(state, id, target_id, stop_age, point, normal, pose_now_us)

            hit_extra = preserve_launch_origin(hit_extra, id, acc.launch_origin)
            {state, merge_pierce_extra(hit_extra, acc)}
        end
    end
  end

  defp anchor_for_stop(state, id, entry, s, body, _t_hit, point, v_now, now_us, true) do
    anchored = %{
      body
      | origin: point,
        velocity: v_now,
        t0_us: now_us,
        flight_s: 0.0,
        rest: point,
        contact: nil,
        flight: %{body.flight | age_s: 0.0}
    }

    {put_entry(state, id, %{entry | structure: s, body: anchored}), 0.0}
  end

  defp anchor_for_stop(state, _id, _entry, _s, _body, t_hit, _point, _v_now, _now_us, false),
    do: {state, t_hit}

  defp continue_after_pierce(
         state,
         id,
         entry,
         s,
         body,
         from_point,
         next_v,
         rem_dt,
         sampled_us,
         pose_now_us,
         acc
       ) do
    # 严格按本拍真实余时 `rem_dt` 继续仲裁（不前探 5ms 越过采样时刻）；余时归零则直接以余速锚定等下一拍。
    if rem_dt <= 1.0e-9 do
      anchor_pierced_flight(state, id, entry, s, body, from_point, next_v, sampled_us, acc)
    else
      segments =
        Semblance.flight_segments(
          %{origin: from_point, velocity: next_v, age_s: 0.0, massless: body.massless},
          rem_dt
        )

      origin_us = sampled_us - round(rem_dt * 1.0e6)

      {terrain, state} =
        VoxelRegion.World.Projectiles.walk(
          segments,
          %{body | t0_us: origin_us},
          state,
          acc.broken_keys
        )

      shield_hit =
        walk_structures(
          segments,
          body.half,
          contact_targets(state, id, acc.broken_shields, pose_now_us),
          origin_us
        )

      person_hit = walk_person(segments, body.half, acc.candidates, origin_us)

      earliest =
        VoxelRegion.World.Projectiles.select_earliest_contact(shield_hit, terrain, person_hit)

      earliest =
        case earliest do
          {:person, {t, %{kind: :vehicle, impact_point: point}}} -> {:terrain, t, point, :vehicle}
          other -> other
        end

      case earliest do
        {:terrain, dt_used, point, kind} when kind in [:mechanism, :vehicle] ->
          {state, s, step_body, t_eff, _} =
            damp_pierce_subsegment(
              state,
              id,
              entry,
              s,
              body,
              from_point,
              next_v,
              dt_used,
              sampled_us,
              pose_now_us
            )

          state = put_entry(state, id, %{entry | structure: s, body: step_body})
          {state, extra} = land(state, id, t_eff, point, kind, pose_now_us)
          {state, merge_pierce_extra(preserve_launch_origin(extra, id, acc.launch_origin), acc)}

        {:person, {dt_used, target}} ->
          {state, s, body_after, t_eff, _v_eff} =
            damp_pierce_subsegment(
              state,
              id,
              entry,
              s,
              body,
              from_point,
              next_v,
              dt_used,
              sampled_us,
              pose_now_us
            )

          state = put_entry(state, id, %{entry | structure: s, body: body_after})

          {state, hit_extra} =
            hit_body(state, id, t_eff, target.impact_point, %{
              actor: acc.actor,
              target: target,
              impact_time_us: target.impact_time_us,
              sampled_us: acc.sampled_us,
              pose_now_us: pose_now_us
            })

          hit_extra = preserve_launch_origin(hit_extra, id, acc.launch_origin)
          {state, merge_pierce_extra(hit_extra, acc)}

        {:structure, dt_used, tid, s_point, normal} ->
          {state, s, step_body, t_eff, v_at_next} =
            damp_pierce_subsegment(
              state,
              id,
              entry,
              s,
              body,
              from_point,
              next_v,
              dt_used,
              sampled_us,
              pose_now_us
            )

          next_rem = max(0.0, rem_dt - dt_used)

          pierce_structure_step(
            state,
            id,
            entry,
            s,
            step_body,
            tid,
            t_eff,
            s_point,
            normal,
            v_at_next,
            next_rem,
            sampled_us,
            pose_now_us,
            acc
          )

        {:terrain, dt_used, next_point, next_target} ->
          {state, s, step_body, t_eff, v_at_next} =
            damp_pierce_subsegment(
              state,
              id,
              entry,
              s,
              body,
              from_point,
              next_v,
              dt_used,
              sampled_us,
              pose_now_us
            )

          next_rem = max(0.0, rem_dt - dt_used)

          pierce_step(
            state,
            id,
            entry,
            s,
            step_body,
            t_eff,
            next_point,
            next_target,
            v_at_next,
            next_rem,
            sampled_us,
            pose_now_us,
            acc
          )

        {:domain, _dt_used, reason} ->
          Logger.warning(
            "voxel_structure_out_of_domain sid=#{inspect(id)} reason=#{inspect(reason)} after_pierce=#{acc.count}"
          )

          anchored = %{
            body
            | origin: from_point,
              velocity: next_v,
              t0_us: sampled_us,
              flight_s: 0.0,
              rest: from_point,
              contact: nil,
              flight: %{body.flight | age_s: 0.0}
          }

          state = put_entry(state, id, %{entry | structure: s, body: anchored})
          {state, disp_extra} = dissipate(state, id, :out_of_domain)
          disp_extra = preserve_launch_origin(disp_extra, id, acc.launch_origin)
          {state, merge_pierce_extra(disp_extra, acc)}

        nil ->
          end_pos = Semblance.position(from_point, next_v, rem_dt, body.massless)

          {state, s, end_body, _t_eff, end_v} =
            damp_pierce_subsegment(
              state,
              id,
              entry,
              s,
              body,
              from_point,
              next_v,
              rem_dt,
              sampled_us,
              pose_now_us
            )

          {state, s} =
            if end_body.origin == end_pos,
              do: {state, s},
              else: settle_gravity(state, s, end_body, end_pos)

          anchor_pierced_flight(state, id, entry, s, body, end_pos, end_v, sampled_us, acc)
      end
    end
  end

  # C8 (#09)：穿甲余程子段内若穿过黏滞场，同步结算阻尼并刷新锚点速度与动能，避免余程跳过黏滞耗散。
  defp damp_pierce_subsegment(
         state,
         id,
         entry,
         s,
         body,
         from_point,
         next_v,
         dt_used,
         sampled_us,
         pose_now_us
       ) do
    step_body = %{
      body
      | origin: from_point,
        velocity: next_v,
        t0_us: sampled_us,
        flight_s: 0.0,
        rest: from_point,
        contact: nil,
        flight: %{body.flight | age_s: 0.0}
    }

    if dt_used > 1.0e-9 and not body.massless and is_number(body.mass_g) and body.mass_g > 0 do
      tmp_state = put_entry(state, id, %{entry | structure: s, body: step_body})

      case apply_viscous_damping(tmp_state, id, dt_used, dt_used, sampled_us, pose_now_us) do
        {damped_state, _damp_extra, true} ->
          damped_entry = Map.fetch!(all(damped_state), id)

          {damped_state, damped_entry.structure, damped_entry.body, 0.0,
           damped_entry.body.velocity}

        {_unchanged, _extra, false} ->
          {state, s, step_body, dt_used, Semblance.velocity(next_v, dt_used, body.massless)}
      end
    else
      {state, s, step_body, dt_used, Semblance.velocity(next_v, dt_used, body.massless)}
    end
  end

  defp anchor_pierced_flight(state, id, entry, s, body, pos, vel, now_us, acc) do
    # C3 (#05)：恢复续飞时清除首碰 contact 并同步开启线上 :flying，避免零时击穿后客户端误判静止。
    next_body =
      %{
        body
        | origin: pos,
          velocity: vel,
          t0_us: now_us,
          flight_s: 0.0,
          rest: pos,
          contact: nil,
          flight: %{body.flight | age_s: 0.0}
      }
      |> Map.put(:launch_origin, acc.launch_origin)

    wire = with_flight(entry.wire, true)
    state = put_entry(state, id, %{entry | structure: s, body: next_body, wire: wire})
    base_extra = %{structures: %{id => record(next_body, wire, 1)}}
    {state, merge_pierce_extra(base_extra, acc)}
  end

  defp walk_person(segments, half, candidates, origin_us) do
    r = half |> Tuple.to_list() |> Enum.max()

    windows =
      for target <- candidates,
          do: {target, Semblance.target_windows(segments, origin_us, r, target)}

    Semblance.first_target(windows, r, origin_us)
  end

  # 穿甲终态线记录保留最初出膛点作为 `origin`，确保客户端电离光柱完整覆盖炮口到末次落点全段。
  defp preserve_launch_origin(extra, id, launch_origin) do
    case extra do
      %{structures: %{^id => %{live: live} = rec} = structs} when live != 1 ->
        %{extra | structures: Map.put(structs, id, %{rec | origin: launch_origin})}

      _ ->
        extra
    end
  end

  @doc "读取尚未击穿的实占用，球体取真实半径，其他形状保留中心线及贴面偏移。"
  def sweep(a, b, shape, state, broken) do
    at = fn micro, s ->
      {target, s} = owned_target(micro, s)

      if target && MapSet.member?(broken, Damage.key(target)), do: {nil, s}, else: {target, s}
    end

    cast = fn origin, dir, len, s -> cast(origin, dir, len, s, at) end

    Semblance.segment_sphere(a, b, shape, state, at, cast)
  end

  defp owned_target(micro, state) do
    if ShardBounds.owns_cell?(
         state[:shard_bounds],
         elem(VoxelRegion.Prefab.macro_slot(micro), 0)
       ), do: target_at(micro, state), else: {nil, state}
  end

  defp pierce_break_mj(%{properties: nil}, _body, _target, _count), do: :stop
  defp pierce_break_mj(_state, _body, _target, count) when count >= @max_pierce_voxels, do: :stop

  defp pierce_break_mj(state, body, target, _count) do
    macro = Damage.macro(target)

    cond do
      not Access.writable?({:character, body.caster}, state.protection, [macro]) ->
        :stop

      VoxelRegion.Phase.liquid?(target.material) ->
        :stop

      true ->
        existing = VoxelRegion.World.Canonical.property_state(state, target)
        material = Map.get(state.properties.materials, target.material)
        defense = if material, do: Map.get(material, "defense", 0.0), else: 0.0
        break_j = (existing.hp + defense) * @pierce_j_per_hp
        break_mj = max(1, round(break_j * 1000.0))
        {:pierce, existing, break_mj}
    end
  end

  defp merge_pierce_extra(extra, %{rows: [], dead: [], bursts: b, extra: pe})
       when map_size(b) == 0 and map_size(pe) == 0,
       do: extra

  defp merge_pierce_extra(extra, acc) do
    extra =
      acc.extra
      |> merge_extra(extra)
      |> merge_bursts(acc.bursts)

    pierce_rows = Enum.reverse(acc.rows)
    pierce_dead = Enum.reverse(acc.dead)

    if pierce_rows == [] and pierce_dead == [] do
      extra
    else
      case Map.get(extra, :_voxel_damage) do
        nil ->
          Map.put(extra, :_voxel_damage, %{rows: pierce_rows, dead: pierce_dead})

        %{rows: r, dead: d} ->
          Map.put(extra, :_voxel_damage, %{rows: pierce_rows ++ r, dead: pierce_dead ++ d})
      end
    end
  end

  defp target_center(%{granularity: 0} = target) do
    {mx, my, mz} = Damage.macro(target)
    {mx + 0.5, my + 0.5, mz + 0.5}
  end

  defp target_center(%{micro: {x, y, z}}), do: {(x + 0.5) / 8.0, (y + 0.5) / 8.0, (z + 0.5) / 8.0}

  defp unit_velocity({vx, vy, vz}, fallback) do
    len = :math.sqrt(vx * vx + vy * vy + vz * vz)

    if len > 1.0e-9 do
      {vx / len, vy / len, vz / len}
    else
      {fx, fy, fz} = fallback
      flen = :math.sqrt(fx * fx + fy * fy + fz * fz)
      if flen > 1.0e-9, do: {fx / flen, fy / flen, fz / flen}, else: {1.0, 0.0, 0.0}
    end
  end

  @zero_deposit %{leak_mj: 0, heat_mj: 0, thermal_mj: 0, radiation_mj: 0, cells: MapSet.new()}
  defp zero_deposit, do: @zero_deposit

  @doc """
  工坊轨道炮涌现发射（路线 B，`World.Thermal.settle_run/2` 调用）：
  将 `Electromagnetism.detect_launches/4` 产出的电枢发射记录转化为 `caster: 0`、`controller: :world` 的高速飞行结构，
  写入 `state.thermal.structures`、计入 `structure_created_mj` 并产出炮口 `Bursts.mechanical_impact` 与结构出生记录。
  """
  def spawn_railgun_launches(state, [], _tick), do: {state, %{}}

  def spawn_railgun_launches(state, launches, tick) do
    catalog = catalog_for(state)
    now_us = MmoContracts.ServerTime.server_us(state.server_clock)
    next_seq = state.seq + 1

    {state, records, bursts} =
      launches
      |> Enum.with_index()
      |> Enum.reduce({state, %{}, %{}}, fn {launch, idx}, {s_acc, recs, b_acc} ->
        id = {next_seq, idx}
        {dx, dy, dz} = launch.direction
        velocity = {dx * launch.speed_mps, dy * launch.speed_mps, dz * launch.speed_mps}
        {s_acc, entry} = physical_launch(s_acc, id, tick, now_us, velocity, launch, catalog)

        muzzle_burst =
          tag_burst_parent(
            Bursts.mechanical_impact(
              {next_seq, idx + 1000},
              launch.origin,
              0.5,
              launch.kinetic_mj,
              now_us,
              1600.0
            ),
            id
          )

        Logger.info(
          "voxel_railgun_launch sid=#{inspect(id)} micro=#{inspect(launch.armature.material)} " <>
            "origin=#{inspect(launch.origin)} direction=#{inspect(launch.direction)} speed_mps=#{Float.round(launch.speed_mps, 2)} " <>
            "current_a=#{Float.round(launch.current_a, 1)} rail_length_m=#{Float.round(launch.rail_length_m, 3)} " <>
            "kinetic_mj=#{launch.kinetic_mj} total_cost_mj=#{launch.total_cost_mj} arc_loss_mj=#{launch.arc_loss_mj}"
        )

        {s_acc, Map.put(recs, id, record(entry.body, entry.wire, 1)),
         Map.merge(b_acc, muzzle_burst)}
      end)

    extra =
      [structures: records, bursts: bursts]
      |> Enum.reject(fn {_, m} -> m == %{} end)
      |> Map.new()

    {state, extra}
  end

  @doc "生成世界源球形弹，和电枢共用接触释放、人物采样与初始能量入账。"
  def launch_meteor(state, id, launch) do
    now = MmoContracts.ServerTime.server_us(state.server_clock)

    physical_launch(
      state,
      id,
      commit_tick(state),
      now,
      launch.velocity,
      launch,
      catalog_for(state)
    )
  end

  defp physical_launch(state, id, tick, now_us, velocity, launch, catalog) do
    {release_index, _} = Enum.find(catalog.symbols, fn {_, sym} -> sym.id == "resp.release" end)

    release_rule = %{
      priority: 0,
      readings: [%{kind: :contact, pending: false}],
      responses: [
        %VoxelRegion.Magic.Program.Glyph{index: release_index, id: "resp.release", params: %{}}
      ],
      backup: :none,
      backup_response: nil,
      fired_tick: nil
    }

    # 世界弹只带实际初动能和显式热额，保留接触释放规则所需的最小运行能量。
    e_cap_mj = max(1_000_000, launch.kinetic_mj * 2)

    struct_val = %Structure{
      id: id,
      born_tick: tick,
      last_tick: tick,
      units: 2.0,
      precision: 1.0,
      volume_m3: 0.125 * 0.125 * 0.125,
      e_cap_mj: e_cap_mj,
      e_min_mj: 1,
      phi_cap_w: 500_000.0,
      r_base_per_s: 0.0,
      t_ref_k: 293.15,
      c_th_j_per_k: nil,
      e_op_mj: 1,
      e_th_mj: 0,
      kinetic_mj: launch.kinetic_mj,
      pending_leak_mj: 0,
      glow_w: 0,
      glow_capable: false,
      contact_layer: %{
        load_cap_mj: max(200_000_000, launch.kinetic_mj * 4),
        thickness_mm: 50,
        enabled: true,
        absorbed_mj: 0
      },
      rules: [release_rule],
      status: :running
    }

    body = %{
      caster: 0,
      controller: :world,
      combat_scope: nil,
      shape: 1,
      half: {0.0625, 0.0625, 0.0625},
      size1_m: 0.0625,
      size2_mm: 63,
      size3_mm: 63,
      mass_g: launch.mass_g,
      massless: false,
      ends_on_contact: true,
      coupling: [:conduct, :contact],
      anchor_type: 0,
      origin: launch.origin,
      velocity: velocity,
      t0_us: now_us,
      flight_s: 1.0,
      rest: launch.origin,
      contact: nil,
      # 世界源人物采样遵循目标 Harm，不虚构玩家反冲。
      flight: %{
        age_s: 0.0,
        source: %{
          kind: :world,
          cid: 0,
          identity: nil,
          life_generation: 0,
          position: launch.origin
        }
      }
    }

    wire = %{
      load: 0,
      coherence: 255,
      status: [:flying],
      failed_segments: 0,
      temperature_k: 950.0,
      glow_color: 0,
      glow_w: 0.0
    }

    entry =
      case launch do
        %{meteor: m, radius_m: r} ->
          body =
            Map.merge(body, %{
              shape: 0,
              half: {r, r, r},
              size1_m: r,
              size2_mm: 0,
              size3_mm: 0,
              coupling: [],
              massless: launch.massless,
              meteor: m
            })

          s = %{
            struct_val
            | volume_m3: 4 * :math.pi() * r * r * r / 3,
              contact_layer: nil,
              e_op_mj: 1 + launch.heat_mj,
              e_cap_mj: e_cap_mj + launch.heat_mj
          }

          %{structure: s, body: body, wire: wire}

        %{armature: armature} ->
          %{structure: struct_val, body: Map.put(body, :proto_id, armature.material), wire: wire}
      end

    created_mj = stored_mj(%{id => entry})

    thermal =
      state.thermal
      |> Map.put(:active, true)
      |> Map.put(:commit_tick, tick)
      |> Map.update(:structures, %{id => entry}, &Map.put(&1, id, entry))
      |> Map.update(:structure_created_mj, created_mj, &(&1 + created_mj))

    {%{state | thermal: thermal}, entry}
  end

  @doc "世界物理弹的规则与配额使用同一份目录。"
  def catalog_for(%{magic: %Catalog{} = catalog}), do: catalog

  def catalog_for(_state) do
    case :persistent_term.get({__MODULE__, :default_catalog}, nil) do
      %Catalog{} = catalog ->
        catalog

      nil ->
        catalog = Catalog.load(Catalog.published_path())
        :persistent_term.put({__MODULE__, :default_catalog}, catalog)
        catalog
    end
  end

  @doc """
  动量切片 3b（C3-B 结构 ↔ 结构）：飞行体 `id` 在 `age_s` / `point` 以法线 `normal` 撞击开启 `cpl.contact` 的结构 `target_id`。
  1. 按 3b-E1 计算来袭接触载荷 `load_mj`，交 `Structure.apply_contact_load/3` 结算护盾欠账与最弱处失效分段（0..4）；
     护盾超限即崩解（`live: 4`）并走 `release/6`，存活则立刻求值 `contact.hit` 规则并下发 `structure_states`；
  2. 结算来袭飞行体的动能与接触规则（终止或停在碰撞点）；
  3. 同事务广播机械撞击事件 `burst(source=2)` 供客户端驱动护盾挡弹/破盾粒子与冲击反馈。
  """
  def hit_structure(state, id, target_id, age_s, point, normal, pose_now_us \\ nil) do
    entry = Map.fetch!(all(state), id)
    shield_entry = Map.fetch!(all(state), target_id)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: nil}
    v_p = Semblance.velocity(body.velocity, age_s, body.massless)
    traj_pos = Semblance.position(body.origin, body.velocity, age_s, body.massless)

    load_mj =
      Momentum.structure_contact_load_mj(body.mass_g, v_p,
        normal: normal,
        e_op_mj: entry.structure.e_op_mj
      )

    catalog = catalog_for(state)
    now_us = pose_now_us || MmoContracts.ServerTime.server_us(state.server_clock)
    {shield_site, state} = site_at(state, shield_entry, now_us)

    # C8 (#11)：先消费已到达 World 的护盾待结算角色载荷与做功；若因此已崩解则直接收尾，否则叠加本次弹体载荷。
    {state, shield_extra, shield_collapsed, shield_failed} =
      case consume_pending_load_for(state, target_id, shield_entry, shield_site, catalog, now_us) do
        {:terminated, state, end_extra, e3_job} ->
          e3_job.()
          {state, end_extra, true, 4}

        {:running, state, shield_base_s} ->
          shield_entry = %{shield_entry | structure: shield_base_s}
          {shield_s, load_out} = Structure.apply_contact_load(shield_base_s, load_mj, catalog)

          settle_shield_hit(
            state,
            target_id,
            shield_entry,
            shield_s,
            load_out,
            shield_site,
            now_us
          )
      end

    Logger.info(
      "voxel_structure_contact sid=#{inspect(id)} target_sid=#{inspect(target_id)} cid=#{body.caster} " <>
        "load_mj=#{load_mj} shield_failed=#{shield_failed} shield_collapsed=#{shield_collapsed} point=#{inspect(point)}"
    )

    {state, s} = settle_gravity(state, entry.structure, body, traj_pos)
    s = rebind_hinge(s, point, now_us)
    {s, kinetic} = Structure.settle_kinetic(s)

    {site, state} = site_at(state, body)
    {s, triggered} = evaluate_hit(s, site, body, now_us, catalog)

    {state, proj_extra} =
      finish_contact(
        state,
        id,
        %{entry | body: body},
        s,
        [kinetic],
        triggered,
        site,
        :structure,
        now_us
      )

    impact_radius = max(elem(shield_entry.body.half, 0), elem(body.half, 0))
    impact_temp = max(entry.wire.temperature_k, shield_entry.wire.temperature_k)

    impact_burst =
      tag_burst_parent(
        Bursts.mechanical_impact(id, point, impact_radius, load_mj, now_us, impact_temp),
        id
      )

    merged =
      proj_extra
      |> merge_extra(shield_extra)
      |> merge_bursts(impact_burst)

    {state, merged}
  end

  defp settle_shield_hit(state, target_id, shield_entry, shield_s, load_out, shield_site, now_us) do
    catalog = catalog_for(state)

    {load_reqs, load_ledgers, load_mech_mj} =
      if shield_s.status != :running do
        reserve_burst_mech(
          state,
          load_out.requests,
          [load_out.ledger],
          load_out.events,
          shield_entry.body,
          catalog
        )
      else
        {load_out.requests, [load_out.ledger], 0}
      end

    {state, deposit} = execute(state, shield_site, load_reqs)
    state = account(state, load_ledgers, deposit)

    if shield_s.status != :running do
      {:terminated, ending} = shield_s.status
      released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- load_out.events, do: mj)
      wire = Structure.refresh_wire(shield_s, shield_entry.wire, catalog)

      state = %{
        state
        | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, target_id))
      }

      {state, bursts} =
        release(
          state,
          target_id,
          shield_site.position,
          released_mj,
          shield_entry.body,
          wire.temperature_k,
          mech_budget_mj: load_mech_mj,
          now_us: now_us
        )

      log_end(
        state,
        target_id,
        shield_entry.body,
        ending,
        shield_s.last_tick + 1,
        released_mj,
        deposit,
        shield_site,
        "hit=shield_collapsed"
      )

      extra =
        with_bursts(
          %{
            structures: %{
              target_id => record(shield_entry.body, wire, Codec.structure_end_live(ending))
            }
          },
          bursts
        )

      {state, extra, true, shield_s.failed_segments}
    else
      {shield_s, triggered} = evaluate_hit(shield_s, shield_site, :shield, now_us, catalog)

      {final_s, resp_outs, ending} =
        apply_contact_triggers(state, shield_entry.body.caster, shield_s, triggered, now_us)

      raw_reqs = Enum.flat_map(resp_outs, & &1.requests)
      raw_ledgers = Enum.map(resp_outs, & &1.ledger)
      resp_events = Enum.flat_map(resp_outs, & &1.events)

      {resp_requests, resp_ledgers, resp_mech_mj} =
        if ending != nil do
          reserve_burst_mech(
            state,
            raw_reqs,
            raw_ledgers,
            resp_events,
            shield_entry.body,
            catalog
          )
        else
          {raw_reqs, raw_ledgers, 0}
        end

      {state, resp_deposit} = execute(state, shield_site, resp_requests)
      state = account(state, resp_ledgers, resp_deposit)
      wire = Structure.refresh_wire(final_s, shield_entry.wire, catalog)

      if ending != nil do
        # 与 finish_contact 统一口径：非 ends_on_contact 结构不得编码为 live=2，并消费 resp.split 碎片。
        ending =
          if ending == :contact and not shield_entry.body.ends_on_contact,
            do: :released,
            else: ending

        released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- resp_events, do: mj)

        state = %{
          state
          | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, target_id))
        }

        {state, spawned_records} =
          spawn_split_fragments(state, shield_entry, resp_requests, shield_site)

        {state, bursts} =
          release(
            state,
            target_id,
            shield_site.position,
            released_mj,
            shield_entry.body,
            wire.temperature_k,
            mech_budget_mj: resp_mech_mj,
            now_us: now_us
          )

        log_end(
          state,
          target_id,
          shield_entry.body,
          ending,
          final_s.last_tick + 1,
          released_mj,
          resp_deposit,
          shield_site,
          "hit=shield_rule"
        )

        records =
          %{target_id => record(shield_entry.body, wire, Codec.structure_end_live(ending))}
          |> Map.merge(spawned_records)

        extra = with_bursts(%{structures: records}, bursts)
        {state, extra, true, final_s.failed_segments}
      else
        state = put_entry(state, target_id, %{shield_entry | structure: final_s, wire: wire})

        {state, %{structure_states: %{target_id => record(shield_entry.body, wire, 1)}}, false,
         final_s.failed_segments}
      end
    end
  end

  @doc """
  动量切片 3b（C3-C）：返回点 `point` 处所有运行中 `cpl.rate(mech_dissipation)` 结构的合成等效倍率 `{k_eff, [field_id]}`。
  """
  def viscous_rate_at(%{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state, point) do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0

    all(state)
    |> Enum.sort()
    |> Enum.reduce({1.0, []}, fn {fid, entry}, {k_acc, ids} ->
      %{structure: s, body: body} = entry

      case Map.get(s.rate_mods, :mech_dissipation) do
        k_bp
        when is_integer(k_bp) and s.fold_state == :unfolded and s.status == :running and
               not is_map_key(body, :infowave) and not is_map_key(entry, :delivery) ->
          if Semblance.contains_point?(point, body.rest, body.half) do
            coh = Structure.coherence_value(s, catalog) |> max(0.0) |> min(1.0)
            k_eff = rate_multiplier(k_bp, coh, k_min, k_max)
            {(k_acc * k_eff) |> max(k_min) |> min(k_max), [fid | ids]}
          else
            {k_acc, ids}
          end

        _ ->
          {k_acc, ids}
      end
    end)
  end

  def viscous_rate_at(_state, _point), do: {1.0, []}

  @doc """
  动量切片 3b（C3-C）：对经过黏滞减速场（`k_eff > 1.0`）的带质量飞行结构按弦段实际滞留时长施加一步指数阻尼，
  刷新弹道锚点并产出 `live: 1` 记录通知客户端实时减速；扣除的动能整数 mJ 沉积到权威可写热节点（空气/保护区进辐射账），
  并按热拍累积整数 mJ 用于调速结构的扰乱反噬。返回 `{state, extra, damped?}`。
  """
  def apply_viscous_damping(state, id, age_s, dt_s, now_us, pose_now_us \\ nil) do
    entry = Map.fetch!(all(state), id)
    body = entry.body
    field_now_us = pose_now_us || now_us

    if body.massless or not is_number(body.mass_g) or body.mass_g <= 0 or dt_s <= 0.0 do
      {state, %{}, false}
    else
      from_s = max(0.0, age_s - dt_s)
      pos = Semblance.position(body.origin, body.velocity, age_s, false)

      segments =
        Semblance.flight_segments(
          %{origin: body.origin, velocity: body.velocity, age_s: from_s, massless: false},
          age_s
        )

      {k_eff, field_weights, sample_point} =
        if segments != [] do
          viscous_chord_overlap(state, segments, dt_s, field_now_us)
        else
          # 兼容单点旧测例（age_s == 0.0, dt_s > 0.0）：沿用与区间法完全同一的乘积合成规则。
          {k_pt, fids} = viscous_rate_at(state, pos)
          {k_pt, Enum.map(fids, &{&1, max(0.0, k_pt - 1.0) * dt_s}), pos}
        end

      if k_eff <= 1.0 + 1.0e-6 do
        {state, %{}, false}
      else
        v_now = Semblance.velocity(body.velocity, age_s, false)
        {state, s} = settle_gravity(state, entry.structure, body, pos)

        damp =
          Momentum.viscous_damping(body.mass_g, v_now, s.kinetic_mj, k_eff: k_eff, dt_s: dt_s)

        {s, out} = Structure.dissipate_kinetic(s, damp.dissipated_mj)
        {site, state} = viscous_deposit_site(state, body.caster, sample_point || pos)
        {state, deposit} = execute(state, site, out.requests)
        state = account(state, [out.ledger], deposit)

        # 按各黏滞场权重分摊本步耗散，统一按热拍时长 0.5 s 换算平均功率记入 :mech_dissipation_w（避免小 dt_s 放大反噬）。
        state = accumulate_viscous_w(state, field_weights, damp.dissipated_mj)

        next_body =
          %{
            body
            | origin: pos,
              velocity: damp.velocity,
              t0_us: now_us,
              flight_s: 0.0,
              rest: pos,
              flight: %{body.flight | age_s: 0.0}
          }
          |> Map.put(:launch_origin, Map.get(body, :launch_origin, body.origin))

        state = put_entry(state, id, %{entry | structure: s, body: next_body})

        Logger.info(
          "voxel_structure_viscous sid=#{inspect(id)} k_eff=#{Float.round(k_eff, 3)} " <>
            "v_before=#{Float.round(damp.speed_before, 2)} v_after=#{Float.round(damp.speed_after, 2)} " <>
            "dissipated_mj=#{damp.dissipated_mj}"
        )

        {state, %{structures: %{id => record(next_body, entry.wire, 1)}}, true}
      end
    end
  end

  @doc """
  物理跟踪飞行（`move.track`）：在 50 ms 投射物拍无碰撞推进后，若绑定目标存活、处于 `Harm` 允许列表（`eligible`）、
  视线路径 canonical 可读且无地形/附件面遮挡、且结构 `e_op_mj > 0`，则按 `turn_rad_per_s * dt_s` 上限将速度方向转向目标，
  按转向角扣除整数 mJ 运转耗散并记入灵炁辐射账（严格 0 mJ 闭合），先结算重力做功再重锚弹道并产出 `live: 1` 记录。
  返回 `{state, extra, steered?}`。
  """
  def apply_homing_steering(state, id, age_s, dt_s, sampled_us, eligible)
      when is_number(dt_s) and dt_s > 0.0 and is_list(eligible) do
    entry = Map.fetch!(all(state), id)
    body = entry.body

    with true <- entry.structure.e_op_mj > 0,
         {pos_now, u_want, los_dist} <- homing_ray(body, age_s, eligible),
         pages = Damage.ray_regions(pos_now, u_want, los_dist),
         {:ok, state} <- VoxelRegion.World.Projectiles.readable_regions(state, pages),
         {false, state} <- Tools.body_occluded?(state, pos_now, u_want, los_dist) do
      track = body.flight.track_target
      v_now = Semblance.velocity(body.velocity, age_s, body.massless)
      u_cur = unit_or_fallback(v_now, body.velocity)
      cos_theta = vec_dot(u_cur, u_want) |> max(-1.0) |> min(1.0)
      angle = :math.acos(cos_theta)
      turn_rad = min(angle, track.turn_rad_per_s * dt_s)

      if turn_rad > 0.005 do
        spd = max(0.1, vec_norm(body.velocity))
        u_new = rotate_toward(u_cur, u_want, cos_theta, angle, turn_rad)
        {nx, ny, nz} = u_new
        new_vel = {nx * spd, ny * spd, nz * spd}

        steer_mj = min(entry.structure.e_op_mj, max(1, round(40.0 * turn_rad)))
        {state, s} = settle_gravity(state, entry.structure, body, pos_now)
        {s, steer_out} = Structure.spend_steering(s, steer_mj)
        state = account(state, [steer_out.ledger], zero_deposit())

        next_body =
          %{
            body
            | origin: pos_now,
              velocity: new_vel,
              t0_us: sampled_us,
              flight_s: 0.0,
              rest: pos_now,
              flight: %{body.flight | age_s: 0.0}
          }
          |> Map.put(:launch_origin, Map.get(body, :launch_origin, body.origin))

        wire = Structure.refresh_wire(s, entry.wire, catalog_for(state))
        state = put_entry(state, id, %{entry | structure: s, body: next_body, wire: wire})

        Logger.info(
          "voxel_structure_steer sid=#{inspect(id)} target_id=#{track.id} target_life=#{track.life_generation} " <>
            "turn_rad=#{Float.round(turn_rad, 4)} steer_mj=#{steer_mj} spd=#{Float.round(spd, 2)}"
        )

        {state, %{structures: %{id => record(next_body, wire, 1)}}, true}
      else
        {state, %{}, false}
      end
    else
      {:error, _reason, state} -> {state, %{}, false}
      {true, state} -> {state, %{}, false}
      _ -> {state, %{}, false}
    end
  end

  def apply_homing_steering(state, _id, _age_s, _dt_s, _sampled_us, _eligible),
    do: {state, %{}, false}

  @doc "装页和追踪裁决共用的视线，从本拍弹体位置到同代目标表面。"
  def homing_ray(body, age_s, eligible) do
    with %{track_target: %{} = track} <- body.flight,
         [%{position: target, profile: %{radius: radius}}] <-
           Enum.filter(eligible, &Semblance.tracked?(track, &1)) do
      pos = Semblance.position(body.origin, body.velocity, age_s, body.massless)
      {x, y, z} = delta = vec_sub(target, pos)
      dist = vec_norm(delta)
      if dist > 1.0e-6, do: {pos, {x / dist, y / dist, z / dist}, max(0.0, dist - radius)}
    else
      _ -> nil
    end
  end

  defp vec_sub({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
  defp vec_dot({ax, ay, az}, {bx, by, bz}), do: ax * bx + ay * by + az * bz
  defp vec_norm({x, y, z}), do: :math.sqrt(x * x + y * y + z * z)

  defp unit_or_fallback(v, fallback) do
    len = vec_norm(v)

    cond do
      len > 1.0e-9 ->
        {elem(v, 0) / len, elem(v, 1) / len, elem(v, 2) / len}

      vec_norm(fallback) > 1.0e-9 ->
        fl = vec_norm(fallback)
        {elem(fallback, 0) / fl, elem(fallback, 1) / fl, elem(fallback, 2) / fl}

      true ->
        {1.0, 0.0, 0.0}
    end
  end

  defp rotate_toward(_u_cur, u_want, _cos_theta, angle, turn_rad)
       when turn_rad >= angle - 1.0e-9,
       do: u_want

  defp rotate_toward({cx, cy, cz}, {wx, wy, wz}, cos_theta, _angle, turn_rad) do
    # 正交切向量；反向近乎 180° 时取任意垂直单位向量完成平面内旋转。
    {tx, ty, tz} = {wx - cos_theta * cx, wy - cos_theta * cy, wz - cos_theta * cz}
    t_len = :math.sqrt(tx * tx + ty * ty + tz * tz)

    {ux, uy, uz} =
      if t_len > 1.0e-6 do
        {tx / t_len, ty / t_len, tz / t_len}
      else
        ref = if abs(cx) < 0.9, do: {1.0, 0.0, 0.0}, else: {0.0, 1.0, 0.0}
        {rx, ry, rz} = ref
        {px, py, pz} = {cy * rz - cz * ry, cz * rx - cx * rz, cx * ry - cy * rx}
        p_len = :math.sqrt(px * px + py * py + pz * pz)
        {px / p_len, py / p_len, pz / p_len}
      end

    c = :math.cos(turn_rad)
    s = :math.sin(turn_rad)
    {nx, ny, nz} = {cx * c + ux * s, cy * c + uy * s, cz * c + uz * s}
    n_len = :math.sqrt(nx * nx + ny * ny + nz * nz)
    {nx / n_len, ny / n_len, nz / n_len}
  end

  # C8 (#10)：按所有黏滞场（含 k < 1 与 k > 1）的进出断点切分活动集合恒定子区间，
  # 在每个子区间上复用与 `viscous_rate_at/2` 完全同一的乘积与 [k_min, k_max] 钳制规则，消除多场叠加口径分叉。
  defp viscous_chord_overlap(
         %{magic: %Catalog{rate_modulation: %{} = rm} = catalog} = state,
         segments,
         dt_s,
         now_us
       )
       when segments != [] and dt_s > 0.0 do
    k_min = rm.rate_k_bp_min / 10_000.0
    k_max = rm.rate_k_bp_max / 10_000.0

    fields =
      for {fid, %{structure: s, body: fbody} = entry} <- all(state) |> Enum.sort(),
          k_bp when is_integer(k_bp) <- [Map.get(s.rate_mods, :mech_dissipation)],
          s.status == :running and fbody.flight == nil and not is_map_key(fbody, :infowave) and
            not is_map_key(entry, :delivery) do
        coh = Structure.coherence_value(s, catalog) |> max(0.0) |> min(1.0)
        k_field = rate_multiplier(k_bp, coh, k_min, k_max)
        {fid, k_field, position(entry, now_us), fbody.half}
      end

    {total_exp, weight_map, sample_point} =
      Enum.reduce(segments, {0.0, %{}, nil}, fn {t0, t1, a, b}, {exp_acc, w_acc, pt_acc} ->
        seg_dt = t1 - t0

        intervals =
          for {fid, k_field, center, half} <- fields,
              {te, tx} <- [Semblance.segment_aabb_interval(a, b, center, half)],
              tx > te do
            {fid, k_field, te, tx}
          end

        if intervals == [] do
          {exp_acc, w_acc, pt_acc}
        else
          pts =
            ([0.0, 1.0] ++ Enum.flat_map(intervals, fn {_, _, te, tx} -> [te, tx] end))
            |> Enum.uniq()
            |> Enum.sort()

          pts
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.reduce({exp_acc, w_acc, pt_acc}, fn [u0, u1], {e_a, wm_a, p_a} ->
            if u1 - u0 <= 1.0e-12 do
              {e_a, wm_a, p_a}
            else
              mid = (u0 + u1) * 0.5
              sub_dt = (u1 - u0) * seg_dt
              active = Enum.filter(intervals, fn {_, _, te, tx} -> mid >= te and mid <= tx end)

              k_prod =
                Enum.reduce(active, 1.0, fn {_, k_f, _, _}, k_acc ->
                  (k_acc * k_f) |> max(k_min) |> min(k_max)
                end)

              if k_prod > 1.0 + 1.0e-6 do
                exp_delta = (k_prod - 1.0) * sub_dt
                slowers = Enum.filter(active, fn {_, k_f, _, _} -> k_f > 1.0 + 1.0e-6 end)

                slower_sum =
                  Enum.reduce(slowers, 0.0, fn {_, k_f, _, _}, s -> s + (k_f - 1.0) end)

                next_wm =
                  if slower_sum > 0.0 do
                    Enum.reduce(slowers, wm_a, fn {fid, k_f, _, _}, m ->
                      share = exp_delta * ((k_f - 1.0) / slower_sum)
                      Map.update(m, fid, share, &(&1 + share))
                    end)
                  else
                    wm_a
                  end

                next_pt =
                  p_a ||
                    (
                      {ax, ay, az} = a
                      {bx, by, bz} = b
                      {ax + (bx - ax) * mid, ay + (by - ay) * mid, az + (bz - az) * mid}
                    )

                {e_a + exp_delta, next_wm, next_pt}
              else
                {e_a, wm_a, p_a}
              end
            end
          end)
        end
      end)

    k_eff = (1.0 + total_exp / dt_s) |> max(1.0) |> min(k_max)
    {k_eff, Map.to_list(weight_map), sample_point}
  end

  defp viscous_chord_overlap(_state, _segments, _dt_s, _now_us), do: {1.0, [], nil}

  defp viscous_deposit_site(state, caster, pos) do
    {target, state} = target_at(micro(pos), state)

    cond do
      match?(%{granularity: 0}, target) and heat_node?(state, target) and
          Access.writable?({:character, caster}, state.protection, [Damage.macro(target)]) ->
        {%{deposit: target, protected: false}, state}

      match?(%{granularity: 0}, target) and heat_node?(state, target) ->
        {%{deposit: nil, protected: true}, state}

      true ->
        {%{deposit: nil, protected: false}, state}
    end
  end

  defp accumulate_viscous_w(state, [], _mj), do: state
  defp accumulate_viscous_w(state, _weights, mj) when mj <= 0, do: state

  defp accumulate_viscous_w(state, weights, mj) do
    total_w = Enum.reduce(weights, 0.0, fn {_, w}, s -> s + w end)
    tick_s = Structure.tick_ms() / 1000.0
    total_power_w = mj / 1000.0 / tick_s

    shares = Enum.map(weights, fn {fid, w} -> {fid, total_power_w * (w / total_w)} end)

    %{
      state
      | thermal:
          Map.update(state.thermal, :mech_dissipation_w, Map.new(shares), fn map ->
            Enum.reduce(shares, map, fn {fid, share}, acc ->
              Map.update(acc, fid, share, &(&1 + share))
            end)
          end)
    }
  end

  @doc "返回所有当前开启 `cpl.contact` 且未冻结交付的运行中非飞行结构（排除 `exclude_id` 及 `skip_ids`），供 C3/C5 投射物与穿甲求交。"
  def contact_targets(state, exclude_id, skip_ids \\ MapSet.new(), pose_now_us \\ nil) do
    now_us = pose_now_us || MmoContracts.ServerTime.server_us(state.server_clock)

    for {id, %{structure: s, body: body} = entry} <- all(state),
        id != exclude_id,
        not MapSet.member?(skip_ids, id),
        body.flight == nil,
        not Map.has_key?(body, :infowave),
        not Map.has_key?(entry, :delivery),
        Structure.contact_enabled?(s) do
      case s.hinge do
        nil ->
          {id, body}

        %{motion_kind: :slider} ->
          {id, Map.put(%{body | rest: hinge_center(s, now_us)}, :motion, {s, body.half})}

        %{motion_kind: :revolute} = h ->
          theta = Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0

          pose = %{
            body
            | rest: hinge_center(s, now_us),
              half: rotated_half(body.half, h.axis_vec, theta)
          }

          {id, Map.put(pose, :motion, {s, body.half})}
      end
    end
  end

  @doc "以服务器微秒 origin_us 为弹道零点，沿一组弦段求与 `contact_targets` 的最早接触，返回 `{:structure, t, target_id, point, normal}` 或 `nil`。"
  def walk_structures(segments, half, targets, origin_us) do
    Enum.find_value(segments, fn {t0, t1, a, b} ->
      for {id, body} <- targets,
          start = max(t0, (body.t0_us - origin_us) / 1.0e6),
          start <= t1,
          {lo, hi, c0, c1, size} <- motion_spans(body, origin_us, start, t1),
          p = if(t0 == t1, do: a, else: Semblance.interpolate(a, b, (lo - t0) / (t1 - t0))),
          q = if(t0 == t1, do: b, else: Semblance.interpolate(a, b, (hi - t0) / (t1 - t0))),
          {f, _, normal} <- [
            Semblance.segment_aabb(vec_sub(p, c0), vec_sub(q, c1), half, {0, 0, 0}, size)
          ] do
        {:structure, lo + (hi - lo) * f, id, Semblance.interpolate(p, q, f), normal}
      end
      |> Enum.min_by(fn {_, t, id, _, _} -> {t, id} end, fn -> nil end)
    end)
  end

  # 在铰链启动、停止时刻切开。滑轨逐段精确平移；旋转沿弧细分为中心弦与中点姿态外包盒。
  defp motion_spans(%{motion: {s, size}}, origin, t0, t1) do
    for {u, v, p, q} <- hinge_spans(s, size, origin, t0, t1) do
      half =
        case s.hinge do
          %{motion_kind: :slider} ->
            size

          h ->
            angle =
              Structure.hinge_angle_cdeg(s, origin + round((u + v) * 5.0e5)) * :math.pi() / 18_000

            rotated_half(size, h.axis_vec, angle)
        end

      {u, v, p, q, half}
    end
  end

  defp motion_spans(body, _, lo, hi), do: [{lo, hi, body.rest, body.rest, body.half}]

  @doc "滑轨和转铰按统一的启停切点与弧长划分，供接触和吸收共用。"
  def hinge_spans(s, size, origin, t0, t1) do
    h = s.hinge

    cuts =
      for us <- [h.t0_us, h.t1_us],
          t = (us - origin) / 1.0e6,
          t > t0 and t < t1,
          uniq: true,
          do: t

    for [lo, hi] <- Enum.chunk_every([t0 | cuts] ++ [t1], 2, 1, :discard),
        start = origin + round(lo * 1.0e6),
        stop = origin + round(hi * 1.0e6),
        n = motion_steps(s, size, start, stop),
        i <- 0..(n - 1) do
      u = lo + (hi - lo) * i / n
      v = lo + (hi - lo) * (i + 1) / n

      {u, v, hinge_center(s, origin + round(u * 1.0e6)),
       hinge_center(s, origin + round(v * 1.0e6))}
    end
  end

  defp motion_steps(%{hinge: %{motion_kind: :slider}}, _, _, _), do: 1

  defp motion_steps(s, size, start, stop) do
    radians =
      abs(Structure.hinge_angle_cdeg(s, stop) - Structure.hinge_angle_cdeg(s, start)) * :math.pi() /
        18_000

    travel = radians * (vec_norm(s.hinge.arm_m) + vec_norm(size))
    max(1, ceil(travel * VoxelRegion.Spatial.micro_resolution()))
  end

  # C3-A 石弹砸体素机械扣血：仅对可写、非保护、非液体的实占用格按防御扣血；HP 归零标记销毁。
  defp apply_voxel_mechanical_hit(state, _body, kind, _impact_mj)
       when kind in [:vehicle, :mechanism, :halo], do: {state, [], []}

  defp apply_voxel_mechanical_hit(%{properties: nil} = state, _body, _target, _impact_mj),
    do: {state, [], []}

  defp apply_voxel_mechanical_hit(state, body, target, impact_mj) do
    macro = Damage.macro(target)

    cond do
      not Access.writable?({:character, body.caster}, state.protection, [macro]) ->
        {state, [], []}

      VoxelRegion.Phase.liquid?(target.material) ->
        {state, [], []}

      true ->
        material = Map.get(state.properties.materials, target.material)
        defense = if material, do: Map.get(material, "defense", 0.0), else: 0.0
        dmg = Momentum.voxel_mechanical_damage(impact_mj, defense)

        if dmg <= 0.0 do
          {state, [], []}
        else
          existing = VoxelRegion.World.Canonical.property_state(state, target)
          next_hp = max(0.0, existing.hp - dmg)
          row = %{existing | hp: next_hp, seq: state.seq + 1, request_id: 0}
          dead = if next_hp == 0.0, do: [row], else: []

          Logger.info(
            "voxel_structure_voxel_impact cid=#{body.caster} cell=#{inspect(macro)} material=#{target.material} " <>
              "impact_mj=#{impact_mj} dmg_hp=#{Float.round(dmg, 3)} hp_before=#{Float.round(existing.hp, 3)} hp_after=#{Float.round(next_hp, 3)}"
          )

          {state, [row], dead}
        end
    end
  end

  defp merge_extra(a, b) do
    Map.merge(a, b, fn
      :structures, m1, m2 -> Map.merge(m1, m2)
      :structure_states, m1, m2 -> Map.merge(m1, m2)
      :bursts, m1, m2 -> Map.merge(m1, m2)
      :_e3_jobs, j1, j2 -> j1 ++ j2
      _k, _v1, v2 -> v2
    end)
  end

  defp merge_bursts(extra, bursts) when map_size(bursts) == 0, do: extra

  defp merge_bursts(extra, bursts),
    do: Map.update(extra, :bursts, bursts, &Map.merge(&1, bursts))

  @doc """
  人物命中（只对 `ends_on_contact` 结构采样，Q5-4）：飞行结束在命中时刻的弹道点，按 `last_tick + 1` 求值〈遇〉。

  - 触发〈散〉：冻结交付。条目记 `delivery`（不可变收据：目标身份与生命、进入组织的能量 `q_mj`、求值拍号、live），结构值
    停在求值后、不再步进，等目标 Player 接纳（Player 复核会话、生命与战斗范围，Harm 的第二个判定点）。本次提交只下发
    “停在命中点”的存在记录（live 1，不再飞行），终止记录在接纳结果的提交点下发（沿 v1 合同 `cast-phases-2026-10-05.md`）。
  - 读数丢失：接触保持待决，结构停在命中点（空气中，无接触格），动能与之后的释放落不进格，计入辐射账；下一热拍重判
    （手感项，8b 实跑请用户确认，见决策稿 §11.3 #28：丢失时也可以选择穿过人物继续飞，本实现取“命中即飞行终点”，与设计
    §5.1 飞行终点定义一致）。

  进入组织的部分按 Q5-2（用户以设计方身份答复）：E_op 的热半 + 热份额（至多把组织块加热到 T_port）+ 动能；E_op 的辐射半
  与热份额中超出部分只记灵炁辐射账。`target` 是采样后端给的命中上下文（含组织块温度 `tissue_k` 与热容 `tissue_c_j_per_k`）。
  """
  def hit_body(state, id, age_s, point, hit) do
    entry = Map.fetch!(all(state), id)
    body = %{entry.body | flight: nil, flight_s: age_s, rest: point, contact: nil}
    entry = %{entry | body: body, wire: with_flight(entry.wire, false)}
    tick = entry.structure.last_tick + 1
    pose_now_us = Map.get(hit, :pose_now_us) || hit.sampled_us
    catalog = catalog_for(state)
    traj_pos = Semblance.position(body.origin, body.velocity, age_s, body.massless)

    {state, s} = settle_gravity(state, entry.structure, body, traj_pos)

    {site, state} = site_at(state, body)
    {s, triggered} = evaluate_hit(s, site, body, pose_now_us, catalog)

    case release_plan(triggered) do
      {pre_resps, trigger, release} ->
        {s, pre_outs} = run_pre_release_responses(s, pre_resps, catalog, pose_now_us)
        {state, pre_dep} = execute(state, site, Enum.flat_map(pre_outs, & &1.requests))
        state = account(state, Enum.map(pre_outs, & &1.ledger), pre_dep)

        # C5 (#02)：冻结组织热前先用同一终止分账预留 E3 机械预算，防止组织吸收吞掉冲击波预算。
        {raw_requests, raw_ledgers, raw_events} = body_release(s, release, catalog)

        {requests, _ledgers, _mech_budget_mj} =
          reserve_burst_mech(state, raw_requests, raw_ledgers, raw_events, body, catalog)

        {raw_q_mj, _radiation_mj} = tissue_split(requests, hit.target)

        # 动量切片 3（设计 §8.2）：有质量弹体命中时算唯一非弹性接触分账；转给目标动能的部分不再重复计为热。
        v_p = Semblance.velocity(body.velocity, age_s, body.massless)

        target_mass =
          case Map.get(hit.target, :profile) do
            %{mass_kg: m} when is_number(m) and m > 0 -> m * 1.0
            _ -> 74.4
          end

        {px, py, pz} = point
        {tx, ty, tz} = hit.target.position

        contact =
          Momentum.projectile_contact(
            body.mass_g,
            v_p,
            target_mass,
            hit.target.velocity,
            {tx - px, ty - py, tz - pz}
          )

        target_dk_mj = max(0, min(s.kinetic_mj, round(contact.target_dk_j * 1000)))
        q_mj = max(0, raw_q_mj - target_dk_mj)
        {seq, n} = id

        ending =
          if trigger.contact and not body.ends_on_contact,
            do: :released,
            else: release_end(trigger.contact)

        delivery = %{
          key: {state.cv, seq, n},
          actor: Map.put(hit.actor, :controller, body.controller),
          target: Map.take(hit.target, [:id, :identity, :life_generation, :position, :velocity]),
          q_mj: q_mj,
          tick: tick,
          live: Codec.structure_end_live(ending),
          position: point,
          sampled_us: hit.sampled_us,
          impact_time_us: hit.impact_time_us,
          impulse_ns: contact.impulse_ns,
          mech_loss_j: contact.mech_loss_j,
          target_dk_mj: target_dk_mj,
          release_rule: trigger.rule,
          release_outcome: trigger.outcome
        }

        Logger.info(
          "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=contact target=body t_s=#{age_s} path_m=#{path_m(body)} " <>
            "reading_lost=false target_id=#{delivery.target.id} target_life=#{delivery.target.life_generation} q_mj=#{q_mj} " <>
            "tissue_k=#{hit.target.tissue_k} sampled_us=#{hit.sampled_us} impact_time_us=#{delivery.impact_time_us}"
        )

        wire = Structure.refresh_wire(s, entry.wire, catalog)

        entry =
          entry |> Map.put(:structure, s) |> Map.put(:wire, wire) |> Map.put(:delivery, delivery)

        {put_entry(state, id, entry), %{structures: %{id => record(body, wire, 1)}}}

      nil ->
        # 丢失、无〈散〉或先遇 resp.split：按实际停住点重绑铰链并走 finish_contact 统一收尾。
        s = rebind_hinge(s, point, pose_now_us)
        {s, kinetic} = Structure.settle_kinetic(s)
        finish_contact(state, id, entry, s, [kinetic], triggered, site, :body, pose_now_us)
    end
  end

  # 命中事件沿用同一现场读数和热拍的量化。护盾受击只产生 hit，不伪造首次导热接触。
  # 陨石的机械碰撞必然结束飞行，不能因魔法读数丢失而在坑内留下静止体。
  defp evaluate_hit(s, _site, %{meteor: _}, _now_us, _catalog) do
    responses = Structure.trigger_responses(s, 0, :met)
    {s, [%{rule: 0, outcome: :met, contact: true, responses: responses}]}
  end

  defp evaluate_hit(s, site, body, now_us, catalog) do
    obs = %{
      contact: body != :shield,
      contact_hit: true,
      now_us: now_us,
      env_temperature_dk: Structure.temperature_dk(site.measured_k)
    }

    Structure.evaluate_rules(s, obs, s.last_tick + 1, catalog)
  end

  # 地形落地、结构碰撞与人物命中（丢失）的共同收尾：按优先级依次执行非终止响应（如 resp.adjust），
  # 遇 resp.release 即终止并记账；产出终止记录或停住的存在记录。
  defp finish_contact(state, id, entry, s, outputs, triggered, site, hit, now_us) do
    catalog = catalog_for(state)

    # `ending` 是终止事件（未触发时为 nil，结构停住）；线上 live 与日志 type 都由它求出。
    {final, resp_outs, ending} =
      apply_contact_triggers(state, entry.body.caster, s, triggered, now_us)

    outputs = outputs ++ resp_outs
    body = entry.body
    raw_requests = Enum.flat_map(outputs, & &1.requests)
    raw_ledgers = Enum.map(outputs, & &1.ledger)
    all_events = Enum.flat_map(outputs, & &1.events)

    {requests, ledgers, mech_budget_mj} =
      if ending != nil do
        reserve_burst_mech(state, raw_requests, raw_ledgers, all_events, body, catalog)
      else
        {raw_requests, raw_ledgers, 0}
      end

    {state, deposit} = execute(state, site, requests)
    state = account(state, ledgers, deposit)
    wire = final |> Structure.refresh_wire(with_flight(entry.wire, false), catalog)

    Logger.info(
      "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=#{if body.ends_on_contact, do: "contact", else: "landed"} " <>
        "target=#{hit} t_s=#{body.flight_s} path_m=#{path_m(body)} reading_lost=#{body.ends_on_contact and ending == nil} " <>
        "cell=#{inspect(site.deposit && Damage.macro(site.deposit))} kinetic_mj=#{Enum.sum(for o <- outputs, do: o.ledger.out.kinetic_mj)}"
    )

    if ending == nil do
      {put_entry(state, id, %{entry | structure: final, wire: wire}),
       %{structures: %{id => record(body, wire, 1)}}}
    else
      ending = if ending == :contact and not body.ends_on_contact, do: :released, else: ending

      released_mj =
        Enum.sum(for {:terminated, _, %{released_mj: mj}} <- all_events, do: mj)

      state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}

      {state, spawned_records} =
        spawn_split_fragments(state, entry, requests, site)

      {state, bursts} =
        release(state, id, body.rest, released_mj, body, wire.temperature_k,
          mech_budget_mj: mech_budget_mj,
          now_us: now_us
        )

      log_end(state, id, body, ending, s.last_tick + 1, released_mj, deposit, site, "hit=#{hit}")

      records =
        %{id => record(body, wire, Codec.structure_end_live(ending))}
        |> Map.merge(spawned_records)

      {state, with_bursts(%{structures: records}, bursts)}
    end
  end

  @doc """
  已冻结人物命中交付的接纳结果（投射物提交点，`World.Projectiles`）：结构以冻结时的〈散〉终止，记录 live 2（或 6）。
  接纳（`{:ok, 收据}`）时进入组织的 `q_mj` 记 `structure_body_mj`（并沿 v1 记分项 `projectile_body_j` 与身体总流入
  `body_exchange_j`），其余计入辐射账；未接纳（旧生命、旧 owner、战斗范围外等）时全部散入空气（命中点无接触格，计入辐射账），
  分项记 `projectile_rejected_j`，不转给新生命。返回 `{state, extra, accepted?}`。
  """
  def deliver(state, id, result) do
    %{structure: s, body: body, delivery: delivery} = entry = Map.fetch!(all(state), id)
    catalog = catalog_for(state)

    # 取消冲量的重投回执 `{:ok, {:cancelled, reason}}` 不是接纳收据 map，必须判为未接纳。
    accepted = match?({:ok, receipt} when is_map(receipt), result)
    {release, contact?} = delivery_release(s, delivery)
    {raw_requests, raw_ledgers, events} = body_release(s, release, catalog)

    # C5 (#02)：复用与 hit_body 冻结前完全相同的终止 E3 预留；未进组织的有符号余额归辐射，不截断负热份额。
    {requests, ledgers, mech_budget_mj} =
      reserve_burst_mech(state, raw_requests, raw_ledgers, events, body, catalog)

    total = Enum.sum(for request <- requests, do: elem(request, 1))
    target_dk_mj = if accepted, do: Map.get(delivery, :target_dk_mj, 0), else: 0
    into_body = if accepted, do: delivery.q_mj + target_dk_mj, else: 0
    deposit = %{leak_mj: 0, heat_mj: 0, thermal_mj: 0, radiation_mj: total - into_body}
    state = account(state, ledgers, deposit)

    thermal =
      state.thermal
      |> Map.update(:structure_body_mj, into_body, &(&1 + into_body))
      |> then(fn thermal ->
        if accepted do
          thermal
          |> Thermal.ledger(:projectile_body_j, delivery.q_mj / 1000)
          |> Thermal.ledger(:body_exchange_j, delivery.q_mj / 1000)
          |> Thermal.ledger(:projectile_kinetic_target_j, target_dk_mj / 1000)
        else
          Thermal.ledger(
            thermal,
            :projectile_rejected_j,
            (delivery.q_mj + Map.get(delivery, :target_dk_mj, 0)) / 1000
          )
        end
      end)

    state = %{state | thermal: Map.update!(thermal, :structures, &Map.delete(&1, id))}
    released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- events, do: mj)

    {state, bursts} =
      release(state, id, delivery.position, released_mj, body, entry.wire.temperature_k,
        mech_budget_mj: mech_budget_mj
      )

    site = %{deposit: nil, protected: false}

    # 日志的终止事件由冻结规则重放求出，与收据的 live 出自同一规则（`hit_body/5`），线上记录仍按收据。
    log_end(
      state,
      id,
      body,
      release_end(contact?),
      delivery.tick,
      released_mj,
      deposit,
      site,
      "hit=body accepted=#{accepted} body_mj=#{into_body} target_id=#{delivery.target.id} result=#{inspect(result)}"
    )

    {state, with_bursts(%{structures: %{id => record(body, entry.wire, delivery.live)}}, bursts),
     accepted}
  end

  @doc """
  飞行中的结构就地散解（live 3，`Structure.dissipate/2`）：飞行终点取已推进到的位置，释放落不进格，全部计入辐射账。
  两处调用（决策稿 §5.1、本片 §14）：冷重启恢复时仍在飞行（W5-5），以及飞行离开 World 能读出 canonical 的范围
  （`World.Projectiles` 的显式终止规则）。`reason` 进日志。返回 `{state, extra}`。
  """
  def dissipate(state, id, reason) do
    %{body: body} = entry = Map.fetch!(all(state), id)
    catalog = catalog_for(state)
    now_us = MmoContracts.ServerTime.server_us(state.server_clock)
    site = %{deposit: nil, protected: false, position: position(entry, now_us)}

    case consume_pending_load_for(state, id, entry, site, catalog, now_us) do
      {:terminated, state, end_extra, e3_job} ->
        e3_job.()
        {state, end_extra}

      {:running, state, s} ->
        {body, was_flying?} = settle_flight(body)

        {state, s} =
          if was_flying?, do: settle_gravity(state, s, body, body.rest), else: {state, s}

        {ended, out} = Structure.dissipate(s, catalog)

        {reqs, ledgers, mech_budget_mj} =
          reserve_burst_mech(state, out.requests, [out.ledger], out.events, body, catalog)

        {state, deposit} = execute(state, site, reqs)
        state = account(state, ledgers, deposit)
        state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}
        {:terminated, type} = ended.status
        live = Codec.structure_end_live(type)
        released_mj = Enum.sum(for {:terminated, _, %{released_mj: mj}} <- out.events, do: mj)

        {state, bursts} =
          release(state, id, body.rest, released_mj, body, entry.wire.temperature_k,
            mech_budget_mj: mech_budget_mj,
            now_us: now_us
          )

        Logger.info(
          "voxel_structure_flight sid=#{inspect(id)} cid=#{body.caster} phase=#{reason} target=none t_s=#{body.flight_s} " <>
            "path_m=#{path_m(body)} rest=#{inspect(body.rest)}"
        )

        log_end(
          state,
          id,
          body,
          type,
          s.last_tick,
          released_mj,
          deposit,
          site,
          "reason=#{reason}"
        )

        {state,
         with_bursts(
           %{structures: %{id => record(body, with_flight(entry.wire, false), live)}},
           bursts
         )}
    end
  end

  # 冻结的〈散〉在交付结果时重放：settle_kinetic 后 respond（与冻结时求 q 的同一组纯函数，结果逐位相同）。
  defp body_release(s, release, catalog) do
    {s, kinetic} = Structure.settle_kinetic(s)
    {_ended, out} = Structure.respond(s, release, catalog)
    {kinetic.requests ++ out.requests, [kinetic.ledger, out.ledger], out.events}
  end

  # 冻结时记录的精确规则下标与结果（含 :unmet / :undecidable 兜底）；兼容旧持久化记录无 release_rule 时回退到 fired_release。
  defp delivery_release(s, %{release_rule: rule_idx, release_outcome: outcome}) do
    rule = Enum.at(s.rules, rule_idx)
    resps = Structure.trigger_responses(s, rule_idx, outcome)
    release = Enum.find(resps, &(&1.id == "resp.release"))

    contact? =
      Enum.any?(
        rule.readings,
        &(&1.kind == :contact or match?(%{kind: :signal, signal: "contact.hit"}, &1))
      )

    {release, contact?}
  end

  defp delivery_release(s, %{tick: tick}), do: fired_release(s, tick)

  # 冻结时触发的规则（fired_tick = 求值拍号）里的〈散〉：兼容旧持久化记录重放。
  defp fired_release(s, tick),
    do:
      release_trigger(
        for rule <- s.rules,
            rule.fired_tick == tick,
            do: %{
              responses: rule.responses,
              contact: Enum.any?(rule.readings, &(&1.kind == :contact))
            }
      )

  # C8 (#01)：按执行顺序认第一个终止响应；若先遇 resp.split 则返回 nil 走 finish_contact 分裂出口，
  # 仅当先遇 resp.release 时才执行其前置调整并冻结人物交付。
  defp release_plan(triggered) do
    Enum.reduce_while(triggered, [], fn trigger, pre_acc ->
      case Enum.split_while(trigger.responses, &(&1.id not in ["resp.release", "resp.split"])) do
        {before_term, [%{id: "resp.release"} = release | _]} ->
          {:halt, {:found, pre_acc ++ before_term, trigger, release}}

        {_before_term, [%{id: "resp.split"} | _]} ->
          {:halt, :split_first}

        {non_term, []} ->
          {:cont, pre_acc ++ non_term}
      end
    end)
    |> case do
      {:found, pre_resps, trigger, release} -> {pre_resps, trigger, release}
      _ -> nil
    end
  end

  defp run_pre_release_responses(s, [], _catalog, _now_us), do: {s, []}

  defp run_pre_release_responses(s, resps, catalog, now_us) do
    Enum.reduce_while(resps, {s, []}, fn resp, {curr_s, outs} ->
      {updated, out} = Structure.respond(curr_s, resp, catalog, now_us)

      if updated.status == :running do
        {:cont, {updated, outs ++ [out]}}
      else
        {:halt, {updated, outs ++ [out]}}
      end
    end)
  end

  # Q5-2：请求 → {进入组织的 mJ, 计入辐射的 mJ}。有限热源（泄漏热半、E_op 热半、动能）整笔进组织；热份额至多把组织块
  # 加热到端口温度 C_tissue·(T_port − T_tissue)，余下计入辐射。组织块温度与热容取命中采样时的目标上下文。
  defp tissue_split(requests, target) do
    Enum.reduce(requests, {0, 0}, fn
      {:deposit_heat, mj, _cause}, {body, radiation} ->
        {body + mj, radiation}

      {:extract_heat, mj, _limit, _cause}, {body, radiation} ->
        {body, radiation - mj}

      {:vent_heat, _dir, mj}, {body, radiation} ->
        {body, radiation + mj}

      {:vent_thermal, _dir, mj, _port}, {body, radiation} ->
        {body, radiation + mj}

      {:release_thermal, mj, port}, {body, radiation} when mj > 0 ->
        cap = max(0, trunc(target.tissue_c_j_per_k * (port - target.tissue_k) * 1000))
        into = min(mj, cap)
        {body + into, radiation + mj - into}

      {:release_thermal, mj, _port}, {body, radiation} ->
        {body, radiation + mj}
    end)
  end

  # 终止日志：`live` 与 `type` 出自同一个终止事件 `ending`（Codec `structure_end_live/1` 的名字，决策稿 §3.2、§4.2）。
  defp log_end(state, id, body, ending, tick, released_mj, deposit, site, extra) do
    cell_count = deposit |> Map.get(:cells, MapSet.new()) |> MapSet.size()

    Logger.info(
      "voxel_structure_end seq=#{state.seq + 1} sid=#{inspect(id)} cid=#{body.caster} live=#{Codec.structure_end_live(ending)} type=#{ending} tick=#{tick} " <>
        "released_mj=#{released_mj} heat_mj=#{deposit.heat_mj} radiation_mj=#{deposit.radiation_mj} " <>
        "thermal_mj=#{deposit.thermal_mj} cell=#{inspect(site.deposit && Damage.macro(site.deposit))} protected=#{site.protected}" <>
        if(cell_count > 1, do: " cells=#{cell_count}", else: "") <>
        " rest=#{inspect(body.rest)} flight_s=#{body.flight_s} " <> extra
    )
  end

  # 〈散〉触发的终止事件：读〈遇〉的规则为接触终止（live 2），其余为主动终止（live 6，决策稿 §3.2、Q4-W3）。
  defp release_end(true), do: :contact
  defp release_end(false), do: :released

  # 预算内热拍响应与即时接触响应共用准入，在实际执行时按前序结构已提交的状态计数。
  # 输出与日志都按执行顺序前插。热拍的拒绝事件与成功事件一起按序发出，避免越过前序结构。
  defp respond_all(state, caster, s, responses, now_us, result) do
    Enum.reduce_while(responses, {s, result}, fn glyph, {current, {outs, logs}} ->
      case MagicAdmission.admit_adjust(state, caster, current, glyph) do
        :ok ->
          {updated, out} = Structure.respond(current, glyph, catalog_for(state), now_us)
          op = if updated.status == :running, do: :cont, else: :halt
          {op, {updated, {[out | outs], logs}}}

        {:error, reason} ->
          event = {:adjust_rejected, s.id, caster, reason}
          {:cont, {current, {outs, [event | logs]}}}
      end
    end)
  end

  # 触发执行（设计 §5.4、魔法 v3）：`candidates` 为 `[{:paid | :new, 触发或推迟项}]`，已预占的在前。
  # 新触发向预算取一份，取不到就推迟（`%{since, rule, outcome, contact}`，同一规则在队列里至多一项）。
  # 非终止响应（resp.adjust）执行后继续推进其余触发；一旦某响应终止结构（resp.release），退回剩余已预占预算并结束。
  # 返回 {结构, {正序响应输出, 倒序事件}, 是否接触触发, 预算, 推迟队列, 本结构执行的触发数}。
  defp run_triggers(s, [], budget, queue, _caster, _tick, _state, _now_us, fired, {outs, logs}),
    do: {s, {Enum.reverse(outs), logs}, false, budget, queue, fired}

  defp run_triggers(
         s,
         [{kind, item} | rest],
         budget,
         queue,
         caster,
         tick,
         state,
         now_us,
         fired,
         result
       ) do
    paid = if kind == :paid, do: {:ok, budget}, else: MagicAdmission.take_trigger(budget, caster)

    case paid do
      {:ok, budget} ->
        responses = Structure.trigger_responses(s, item.rule, item.outcome)

        {next_s, {outs, logs} = next_result} =
          respond_all(state, caster, s, responses, now_us, result)

        if next_s.status != :running do
          budget =
            Enum.reduce(rest, budget, fn {k, _}, b ->
              if k == :paid, do: MagicAdmission.return_trigger(b, caster), else: b
            end)

          {next_s, {Enum.reverse(outs), logs}, item.contact, budget, [], fired + 1}
        else
          run_triggers(
            next_s,
            rest,
            budget,
            queue,
            caster,
            tick,
            state,
            now_us,
            fired + 1,
            next_result
          )
        end

      :exhausted ->
        queue =
          if Enum.any?(queue, &(&1.rule == item.rule)),
            do: queue,
            else:
              queue ++
                [%{since: tick, rule: item.rule, outcome: item.outcome, contact: item.contact}]

        run_triggers(s, rest, budget, queue, caster, tick, state, now_us, fired, result)
    end
  end

  # 速率耦合扰乱反噬（目录 v6 R5）：共处可写体素内活跃燃烧功率 + 本拍黏滞减速耗散功率按 disturbance_per_kw 计入结构 env。
  defp rate_disturbance_env(_, %{fold_state: phase}, _, _) when phase != :unfolded, do: 0.0
  defp rate_disturbance_env(_state, _s, %{anchor_type: @body_anchor}, _catalog), do: 0.0

  defp rate_disturbance_env(state, %Structure{id: id, rate_mods: mods}, body, %Catalog{
         rate_modulation: %{} = rm
       })
       when map_size(mods) > 0 do
    cells = MapSet.new(rate_cells(state, body, rm.max_cells))

    active_power_w =
      Enum.reduce(state.damage, 0.0, fn {_key, row}, sum ->
        if Map.get(row, :burning, false) and MapSet.member?(cells, Damage.macro(row)),
          do: sum + Map.get(row, :power_w, 0.0),
          else: sum
      end)

    mech_power_w =
      state.thermal
      |> Map.get(:mech_dissipation_w, %{})
      |> Map.get(id, 0.0)

    (active_power_w + mech_power_w) / 1000.0 * rm.disturbance_per_kw
  end

  defp rate_disturbance_env(_state, _s, _body, _catalog), do: 0.0

  # 接触事件即时触发执行（C3/C5）：按优先级依次执行各触发中的响应（如 contact.hit → resp.adjust），遇 resp.release 立即终止。
  defp apply_contact_triggers(state, caster, s, triggered, now_us) do
    Enum.reduce_while(triggered, {s, [], nil}, fn trigger, {curr_s, outs, _ending} ->
      {next_s, {resp_outs, logs}} =
        respond_all(state, caster, curr_s, trigger.responses, now_us, {outs, []})

      Enum.each(Enum.reverse(logs), &emit_step_log/1)

      if next_s.status != :running do
        {:halt, {next_s, resp_outs, release_end(trigger.contact)}}
      else
        {:cont, {next_s, resp_outs, nil}}
      end
    end)
    |> then(fn {final, outs, ending} -> {final, Enum.reverse(outs), ending} end)
  end

  # 投射物提交点（〈遇〉命中）：按优先级取第一个带〈散〉的触发。事件驱动、不计入每拍触发预算。
  defp release_trigger(triggered) do
    Enum.find_value(triggered, fn trigger ->
      case Enum.find(trigger.responses, &(&1.id == "resp.release")) do
        nil -> nil
        release -> {release, trigger.contact}
      end
    end)
  end

  # 本拍 wire 刚由 Structure.wire/1 构造，不含上拍休眠标志。
  defp with_sleep(wire, true), do: %{wire | status: wire.status ++ [:asleep]}
  defp with_sleep(wire, false), do: wire

  defp sleep_counts(c, false, false), do: c

  defp sleep_counts(c, was, now) do
    %{
      c
      | asleep: c.asleep + if(now, do: 1, else: 0),
        woke: c.woke + if(was and not now, do: 1, else: 0),
        slept: c.slept + if(now and not was, do: 1, else: 0)
    }
  end

  # 条目的可选键只在非缺省值时出现：无推迟、无平静计数的结构条目与切片 4–6 的形状相同。
  defp optional(entry, key, default, default), do: Map.delete(entry, key)
  defp optional(entry, key, value, _default), do: Map.put(entry, key, value)

  # 飞行在此刻结束（就地终止）：飞行终点取已推进到的飞行时长与位置；返回 {物理体, 是否原在飞行}。
  defp settle_flight(%{flight: %{age_s: age}} = body),
    do: {%{body | flight: nil, flight_s: age, rest: position(body), contact: nil}, true}

  defp settle_flight(body), do: {body, false}

  # 自出发点到落点的路程（m，可观测量）：有质量者按弦长累计，无质量者为直线距离。
  defp path_m(%{massless: true} = body), do: distance(body.origin, body.rest)

  defp path_m(body) do
    body
    |> Map.put(:age_s, 0.0)
    |> Semblance.flight_segments(body.flight_s)
    |> Enum.reduce(0.0, fn {_, _, a, b}, sum -> sum + distance(a, b) end)
  end

  # 波包一直由投射物时钟驱动。普通飞行体需要的碰撞、重力与人物采样在这里均不参与。
  @doc "冷启动时散解尚未显现的结构。"
  def advance_infowave(state, entry, :restored), do: stop_wave(state, entry, :restored)

  @doc "同批波包按微格出口和截流时刻交错推进，按实际存活区间结算互扰后统一提交。"
  def advance_waves(state, [], _), do: {state, %{}}

  def advance_waves(state, results, ctx) do
    entries = all(state)

    {state, delta, queue, ctx} =
      Enum.reduce(Enum.sort(results), {state, %{}, :gb_trees.empty(), ctx}, fn {id, from, result},
                                                                               acc ->
        {st, delta, queue, ctx} = acc

        case {entries[id], result} do
          {%{body: %{flight: %{age_s: ^from}}} = e, {:sample, age, _, _, _}}
          when not is_map_key(e, :delivery) ->
            {queue, ctx} = schedule_ray(st, e, age, {queue, ctx})
            {st, delta, queue, ctx}

          {%{body: %{flight: nil, infowave: wave}} = e, {:decode, now}}
          when from == :decoding and not is_map_key(e, :delivery) and now > wave.decode_sampled_us ->
            schedule_decode(st, delta, queue, ctx, e, min(now, wave.decode_end_us))

          _ ->
            acc
        end
      end)

    fly_waves(state, delta, queue, ctx)
  end

  @doc "冻结同批投射物共享的空间读数和干预场。"
  def wave_context(state, now, absorbers \\ nil) do
    {waves, active} =
      Enum.split_with(indexed_structures(all(state)), fn {_, e} ->
        is_map_key(e.body, :infowave)
      end)

    {index, _} = spatial_index(active, state.magic, now)
    tick = commit_tick(state) + 1
    current = emitters(active, index, tick, state.magic)

    ctx = %{
      index: index,
      paths: %{},
      ends: %{},
      fixed: Map.new(active),
      now: now,
      emitters: timed_fields(state, current, tick),
      absorbers: absorbers || Supply.absorbers(active, now)
    }

    for {_, %{body: %{flight: nil}} = e} <- waves, reduce: ctx do
      acc -> stationary_path(acc, e, state.magic)
    end
  end

  # 仅接续邻近功率。解码和运行在同一微秒交接，吸收盾与干预场资格仍取批首。
  defp stationary_path(ctx, %{body: body, structure: s}, catalog) do
    {start, stop} =
      case body do
        %{infowave: w} -> {w.decode_start_us, w.decode_end_us}
        _ -> {body.t0_us, ctx.now}
      end

    power = Structure.neighbor_leak_w(s, body, catalog)
    segment = {s.id, body, power, start - ctx.now, stop - ctx.now}
    paths = Map.update(ctx.paths, bucket(body.rest), [segment], &[segment | &1])
    %{ctx | paths: paths}
  end

  defp path_position(%{flight: nil, rest: pos}, _), do: pos
  defp path_position(body, t), do: Semblance.position(body.origin, body.velocity, t, true)

  defp wave_neighbors(state, ctx, id, pos, start, dt) do
    rt = state.magic.runtime
    radius = rt.env_neighbor_radius_m
    start = start - ctx.now
    span = dt * 1.0e6
    finish = start + span
    cells = nearby_buckets(pos)

    # 飞行与解码段右端开放；显现后的运行段包含批末瞬时读数。
    timed =
      for cell <- cells,
          {other, body, power, a, b} <- Map.get(ctx.paths, cell, []),
          other != id,
          b = min(b, Map.get(ctx.ends, other, b)),
          lo = max(a, start),
          hi = min(b, finish),
          hi > lo or
            (span == 0 and a <= start and
               (start < b or (start == b and not is_map_key(body, :infowave)))),
          t = (ctx.now - body.t0_us + (lo + hi) / 2) / 1.0e6,
          d = distance(pos, path_position(body, t)),
          d < radius,
          reduce: %{} do
        acc ->
          share = if span == 0, do: 1.0, else: (hi - lo) / span
          w = power * (1 - d / radius) * share
          Map.update(acc, other, w, &(&1 + w))
      end

    # 两个方向共享本微格距离，静止方按真实相交秒数折算为下个热拍的平均邻近功率。
    fixed = neighbor_candidates(ctx.index.buckets, pos, radius, cells)

    items =
      for {_, other, power, d} <- fixed do
        offset = ctx.fixed[other].body.t0_us - ctx.now - start

        share =
          cond do
            offset <= 0 -> 1.0
            offset >= span -> 0.0
            true -> 1 - offset / span
          end

        w = power * share
        {-w * (1 - d / radius), other, w, d}
      end

    ranked = rank_items(items ++ passage_items(timed), rt)
    {select_neighbors(ranked, id, rt.env_neighbor_max), fixed}
  end

  defp record_passage(st, _ctx, _, _, _, []), do: st

  defp record_passage(st, power, id, start, elapsed, fixed) do
    passages =
      for {_, other, _, d} <- fixed,
          %{body: body} <- [st.thermal.structures[other]],
          body.flight == nil and not is_map_key(body, :infowave),
          seconds = elapsed - max(0, body.t0_us - start) / 1.0e6,
          seconds > 0,
          reduce: Map.get(st, :wave_passages, %{}) do
        acc ->
          energy = power * (1 - d / st.magic.runtime.env_neighbor_radius_m) * seconds
          sample = {seconds, energy}

          Map.update(acc, other, %{id => sample}, fn by_id ->
            Map.update(by_id, id, sample, fn {t, joules} -> {t + seconds, joules + energy} end)
          end)
      end

    Map.put(st, :wave_passages, passages)
  end

  # 每次按真实时窗覆盖同一波包的停留积分。上次热提交之前的部分已经消费。
  defp add_dwell(passages, state, %{body: body, structure: s}, index, now) do
    wave = body.infowave
    start = max(wave.decode_start_us, Map.get(state, :structure_tick_us, wave.decode_start_us))
    stop = min(now, wave.decode_end_us)
    rt = state.magic.runtime
    power = Structure.neighbor_leak_w(s, body, state.magic)

    for {_, id, _, d} <-
          neighbor_candidates(
            index.buckets,
            body.rest,
            rt.env_neighbor_radius_m,
            nearby_buckets(body.rest)
          ),
        %{body: other} <- [state.thermal.structures[id]],
        other.flight == nil and not is_map_key(other, :infowave),
        reduce: passages do
      acc ->
        dt = max(0, stop - max(start, other.t0_us)) / 1.0e6
        energy = power * (1 - d / rt.env_neighbor_radius_m) * dt
        key = {:dwell, s.id}
        Map.update(acc, id, %{key => {stop, energy}}, &Map.put(&1, key, {stop, energy}))
    end
  end

  defp passage_items(by_id), do: for({id, w} <- by_id, do: {-w, id, w, 0.0})

  defp indexed_structures(entries),
    do:
      entries
      |> Enum.reject(fn {_, e} -> is_map_key(e, :delivery) or is_map_key(e, :handoff) end)
      |> Enum.sort()

  # 拍末出生也支付完整时长。同一发出者沿已付场尾续接，批首预览和热提交共用时间轴。
  defp timed_fields(state, emitters, tick) do
    saved = Map.get(state, :wave_fields, [])

    ends =
      Enum.reduce(saved, %{}, fn e, acc ->
        Map.update(acc, e.id, e.end_us, &max(&1, e.end_us))
      end)

    current =
      for e <- emitters,
          born = state.thermal.structures[e.id].body.t0_us,
          a = Map.get(ends, e.id, max(born, Map.get(state, :structure_tick_us, born))),
          b = a + round(e.t_eff_s * 1.0e6),
          b > a,
          do: Map.merge(e, %{start_us: a, end_us: b, tick: tick})

    saved ++ current
  end

  defp close_field_interval(state, waves, emitters, tick, now) do
    cutoff =
      Enum.reduce(waves, now, fn {_, %{body: body}}, earliest ->
        sampled =
          if body.flight,
            do: body.t0_us + round(body.flight.age_s * 1.0e6),
            else: body.infowave.decode_sampled_us

        min(earliest, sampled)
      end)

    fields = Enum.filter(timed_fields(state, emitters, tick), &(&1.end_us > cutoff))
    Map.merge(state, %{structure_tick_us: now, wave_fields: fields})
  end

  defp wave_fields(state, entry, pos, context, start_us, dt, cache) do
    candidates =
      for e <- context.emitters,
          e.end_us > start_us and (e.start_us <= start_us or e.start_us < start_us + dt * 1.0e6),
          near_bucket?(e, bucket(pos)),
          field =
            Structure.disruption_field(
              e.structure,
              distance(e.position, pos),
              e.tick,
              state.magic
            ),
          field != nil,
          do: {e, field}

    Enum.reduce(candidates, {[], cache}, fn {e, field}, {fields, cache} ->
      {allowed, cache} = field_allowed(state, e, entry.body.caster, pos, cache)

      if allowed do
        window = %{start_s: (e.start_us - start_us) / 1.0e6, end_s: (e.end_us - start_us) / 1.0e6}
        {[Map.merge(field, window) | fields], cache}
      else
        {fields, cache}
      end
    end)
  end

  defp wave_inputs(state, entry, pos, site, context, start_us, dt, cache) do
    {fields, cache} = wave_fields(state, entry, pos, context, start_us, dt, cache)
    {neighbors, fixed} = wave_neighbors(state, context, entry.structure.id, pos, start_us, dt)

    {%{
       temperature_k: site.temperature_k,
       medium: site.medium,
       compactness: entry.body.infowave.mode,
       neighbors: neighbors,
       fields: fields
     }, cache, fixed}
  end

  defp field_allowed(_, %{caster: cid}, cid, _, cache), do: {true, cache}
  # 只有主权裁决按宏格查询后端，显式战斗盒仍按精确位置裁决。
  defp field_allowed(state, %{scope: :sovereignty} = e, _, pos, cache) do
    key = {e.scope, Semblance.macro(e.position), Semblance.macro(pos)}

    case cache do
      %{^key => allowed} ->
        {allowed, cache}

      _ ->
        allowed = VoxelRegion.World.structure_permitted?(state, e.scope, e.position, pos)
        {allowed, Map.put(cache, key, allowed)}
    end
  end

  defp field_allowed(state, e, _, pos, cache),
    do: {VoxelRegion.World.structure_permitted?(state, e.scope, e.position, pos), cache}

  @doc "波包装页与积分共用的射线和段末时刻。未失锚时先走到锚点，失锚后继续至采样时刻。"
  def infowave_ray(body, age) do
    wave = body.infowave
    until_s = if wave.anchor_lost, do: age, else: min(age, body.flight_s)
    dir = VoxelRegion.MechanismVector.scale(body.velocity, 1 / wave.speed)
    {position(body), dir, (until_s - body.flight.age_s) * wave.speed, until_s}
  end

  # 投射物页闸已覆盖本段。每个波包在时间队列只占一项，同刻事件按 sid 固定次序。
  defp schedule_ray(state, %{structure: s, body: body} = entry, age, {queue, ctx}) do
    from = body.flight.age_s
    {origin, dir, range, until_s} = infowave_ray(body, age)
    endpoint = Semblance.position(body.origin, body.velocity, until_s, true)
    path = [{from, until_s, origin, endpoint}]

    hits =
      for {{_, t}, sid} <- Supply.projectile_receivers(state, entry, path, ctx.absorbers),
          do: {t * range, sid}

    power = Structure.neighbor_leak_w(s, body, state.magic)
    at = fn d -> body.t0_us - ctx.now + (from + d / body.infowave.speed) * 1.0e6 end

    {:error, :no_target, paths} =
      Damage.traverse(origin, dir, range, @grid_m, ctx.paths, fn cell, a, b, acc ->
        finish =
          if b == range and until_s == body.flight_s and not body.infowave.anchor_lost,
            do: body.t0_us - ctx.now + round(until_s * 1.0e6),
            else: at.(b)

        segment = {s.id, body, power, at.(a), finish}
        {nil, Map.update(acc, cell, [segment], &[segment | &1])}
      end)

    {:error, :no_target, cells} =
      Damage.trace_intervals(origin, dir, range, [], fn cell, a, b, acc ->
        {nil, if(b > a, do: [{cell, a, b} | acc], else: acc)}
      end)

    ray = %{
      entry: entry,
      age: age,
      until: until_s,
      range: range,
      from: from,
      at: at,
      power: power,
      cells: Enum.reverse(cells),
      hits: hits,
      cache: %{}
    }

    {enqueue(queue, ray), %{ctx | paths: paths}}
  end

  defp enqueue(queue, ray) do
    stop =
      case {ray.cells, ray.hits} do
        {[], []} -> ray.range
        {[], [{hit, _} | _]} -> hit
        {[{_, _, b} | _], [{hit, _} | _]} -> min(b, hit)
        {[{_, _, b} | _], []} -> b
      end

    :gb_trees.insert({ray.at.(stop), ray.entry.structure.id}, {stop, ray}, queue)
  end

  defp fly_waves(state, delta, queue, ctx) do
    if :gb_trees.is_empty(queue) do
      {state, delta}
    else
      {{_, id}, {stop, ray}, queue} = :gb_trees.take_smallest(queue)

      case advance_wave_event(state, id, ray, stop, ctx) do
        :waiting ->
          fly_waves(state, delta, queue, ctx)

        {:stationary, entry, {st, more}} ->
          fly_waves(st, merge_extra(delta, more), queue, stationary_path(ctx, entry, st.magic))

        {:next, st, ray} ->
          fly_waves(st, delta, enqueue(queue, ray), ctx)

        {:lost, st, entry} ->
          {queue, ctx} = schedule_ray(st, entry, ray.age, {queue, ctx})
          fly_waves(st, delta, queue, ctx)

        {:stop, time, {st, more}} ->
          fly_waves(st, merge_extra(delta, more), queue, put_in(ctx.ends[id], time))

        {st, more} ->
          fly_waves(st, merge_extra(delta, more), queue, ctx)
      end
    end
  end

  defp advance_wave_event(state, id, {:decode, entry, site, inputs, finish}, stop, ctx) do
    if Map.has_key?(ctx.ends, id) do
      :waiting
    else
      wave = entry.body.infowave
      dt = (stop - wave.decode_sampled_us) / 1.0e6
      {neighbors, _} = wave_neighbors(state, ctx, id, entry.body.rest, wave.decode_sampled_us, dt)

      inputs = Map.put(inputs, :neighbors, neighbors)
      {s, out} = Structure.step_decode_interval(entry.structure, inputs, wave, stop, state.magic)

      # 场边界只裁断首次死亡。存活前缀不单独入账，也不改变本次采样的起始装载与舍入。
      if s.status == :running and stop < finish do
        :waiting
      else
        {st, more} = commit_decode(state, entry, site, inputs, s, out, ctx)

        case all(st)[id] do
          nil ->
            through = wave.decode_sampled_us + round(out.metrics.elapsed_s * 1.0e6)
            {:stop, through - ctx.now, {st, more}}

          %{body: %{infowave: _}} ->
            {st, more}

          active ->
            {:stationary, active, {st, more}}
        end
      end
    end
  end

  defp advance_wave_event(state, _, ray, stop, ctx) do
    case advance_ray(state, ray, stop, ctx) do
      {:stop, entry, result} ->
        {:stop, entry.body.t0_us - ctx.now + entry.body.flight.age_s * 1.0e6, result}

      result ->
        result
    end
  end

  defp advance_ray(st, %{cells: [], hits: []} = ray, _, ctx) do
    e = put_in(ray.entry, [:body, :flight, :age_s], ray.until)
    wave = e.body.infowave

    if not wave.anchor_lost and ray.until == e.body.flight_s do
      arrive_wave(st, e, ctx)
    else
      e =
        if wave.anchor_lost,
          do: %{e | body: %{e.body | rest: position(e), flight_s: ray.age}},
          else: e

      publish_wave(st, e)
    end
  end

  # 截流仅在交点之前的路程存活时结算。恰在格界的交点也由该时间队列唯一消费。
  defp advance_ray(st, %{hits: [{hit, sid} | rest]} = ray, hit, ctx)
       when ray.cells == [] or elem(hd(ray.cells), 1) == hit do
    {st, e, _} = Supply.intercept(st, ray.entry, sid, ctx.now)

    if e.structure.e_op_mj < e.structure.e_min_mj do
      {:stop, e, stop_wave(st, e, :absorbed)}
    else
      {:next, st, %{ray | entry: e, hits: rest}}
    end
  end

  defp advance_ray(st, %{cells: [{cell, a, b} | rest]} = ray, stop, ctx) do
    case fetch_target_at(cell, st) do
      {:error, reason, st} ->
        {:stop, ray.entry, read_failed(st, ray.entry, cell, reason)}

      {:ok, target, st} ->
        cells = if stop < b, do: [{cell, stop, b} | rest], else: rest
        wave_segment(st, %{ray | cells: cells}, target, a, stop, ctx)
    end
  end

  defp wave_segment(st, %{entry: e} = ray, target, a, stop, ctx) do
    body = e.body
    w = body.infowave
    dt = (stop - a) / w.speed
    start = ray.from + a / w.speed
    pos = Semblance.position(body.origin, body.velocity, start + dt / 2, true)
    site = %{temperature_k: local_temperature(st, target, pos), medium: medium(target)}
    start_us = body.t0_us + start * 1.0e6
    {inputs, cache, fixed} = wave_inputs(st, e, pos, site, ctx, start_us, dt, ray.cache)
    {s, out} = Structure.step_transmit(e.structure, inputs, dt, stop - a, st.magic)
    st = record_passage(st, ray.power, e.structure.id, start_us, out.metrics.elapsed_s, fixed)

    {out, mech_budget_mj} =
      case s.status do
        {:terminated, reason} -> reserve_wave_mech(st, reason, body, out)
        _ -> {out, 0}
      end

    st = wave_account(st, out, %{deposit: nil})
    loss = out.ledger.out

    w = %{
      w
      | prop_mj: w.prop_mj + loss.prop_radiation_mj,
        maint_mj: w.maint_mj + loss.leak_heat_mj + loss.leak_radiation_mj
    }

    body = %{body | flight: %{body.flight | age_s: start + out.metrics.elapsed_s}, infowave: w}

    e = %{
      e
      | structure: s,
        body: body,
        wire: wave_wire(Structure.wire({s, out}), :transmitting, 0.0)
    }

    case s.status do
      :running -> {:next, st, %{ray | entry: e, cache: cache}}
      {:terminated, reason} -> {:stop, e, end_wave(st, e, reason, out, nil, mech_budget_mj)}
    end
  end

  defp medium(nil), do: :air

  defp medium(target),
    do: if(VoxelRegion.Phase.liquid?(target.material), do: :liquid, else: :solid)

  defp local_temperature(state, own, pos) do
    if own != nil and heat_node?(state, own),
      do: temperature(state, heat_target(own)),
      else: ambient_at(state, Semblance.macro(pos))
  end

  defp authorize_wave_landing(state, %{body: body}) do
    target = body.infowave.target

    case fetch_target_at(target.micro, state) do
      {:error, reason, st} ->
        {:out_of_domain, target.micro, reason, st}

      {:ok, current, st} ->
        if current != nil and current.granularity == target.granularity and
             same_target?(current, target) do
          cells = Enum.uniq([Damage.macro(current) | Semblance.span(body)])

          if Access.authorize_cells(
               {:character, body.caster},
               st.protection,
               cells,
               :character_intent
             ) ==
               :ok and
               (body.combat_scope != :sovereignty or
                  Enum.all?(
                    cells,
                    &VoxelRegion.World.structure_permitted?(
                      st,
                      body.combat_scope,
                      body.origin,
                      &1
                    )
                  )) do
            {:ok, current, st}
          else
            {:protected_region, st}
          end
        else
          {:anchor_lost, st}
        end
    end
  end

  defp arrive_wave(state, %{body: body, structure: s} = entry, context) do
    wave = body.infowave
    cell = Damage.macro(wave.target)

    case authorize_wave_landing(state, entry) do
      {:anchor_lost, st} ->
        Logger.info(
          "voxel_infowave_anchor_lost sid=#{inspect(s.id)} cid=#{body.caster} anchor_cell=#{inspect(cell)}"
        )

        {:lost, st, put_in(entry.body.infowave.anchor_lost, true)}

      {:protected_region, st} ->
        stop_wave(st, entry, :protected_region)

      {:out_of_domain, at, reason, st} ->
        read_failed(st, entry, at, reason)

      {:ok, current, state} ->
        start = body.t0_us + round(body.flight_s * 1.0e6)
        body = %{body | flight: nil, anchor_type: 1, contact: contact(current)}

        with {:ok, site, st} <- wave_site_at(state, body, current),
             {inputs, _, _} = wave_inputs(st, entry, body.rest, site, context, start, 0, %{}),
             {:ok, plan} <- Structure.decode_plan(s, inputs, wave.launch_load_mj, start, st.magic) do
          duration = (plan.decode_end_us - start) / 1.0e6
          flash = plan.decode_cost_mj * st.magic.runtime.leak_heat_fraction / (1000 * duration)
          body = %{body | infowave: Map.merge(wave, plan)}

          Logger.info(
            "voxel_infowave_decode_start sid=#{inspect(s.id)} cid=#{body.caster} anchor_cell=#{inspect(cell)} distance_m=#{body.flight_s * wave.speed} flight_s=#{body.flight_s} prop_loss_mj=#{wave.prop_mj} maint_loss_mj=#{wave.maint_mj} e_op_left_mj=#{s.e_op_mj} coherence=#{Structure.coherence_value(s, st.magic)} #{decode_log(body.infowave, inputs, start, 0)} flash_w=#{flash}"
          )

          entry = %{entry | body: body, wire: wave_wire(entry.wire, :decoding, flash)}

          passages =
            add_dwell(Map.get(st, :wave_passages, %{}), st, entry, context.index, context.now)

          {:stationary, entry, publish_wave(Map.put(st, :wave_passages, passages), entry)}
        else
          {:error, reason} -> stop_wave(state, entry, reason)
          {:out_of_domain, at, reason, st} -> read_failed(st, entry, at, reason)
        end
    end
  end

  defp schedule_decode(
         state,
         delta,
         queue,
         ctx,
         %{body: body, structure: %{id: id}} = entry,
         finish
       ) do
    start = body.infowave.decode_sampled_us

    with {:ok, current, st} <- authorize_wave_landing(state, entry),
         {:ok, site, st} <- wave_site_at(st, body, current) do
      entry = put_in(entry.body.contact, contact(current))
      dt = (finish - start) / 1.0e6
      {fields, _} = wave_fields(st, entry, body.rest, ctx, start, dt, %{})

      # 场强分段只计算一次。邻居可能在两个边界之间抵达、显现或终止，仍逐次读取。
      segments = Structure.field_segments(fields, dt)

      inputs = %{
        medium: site.medium,
        temperature_k: site.temperature_k,
        fields: fields,
        field_segments: segments
      }

      item = {:decode, entry, site, inputs, finish}

      queue =
        Enum.reduce(segments, queue, fn {_, _, elapsed}, q ->
          stop = start + round(elapsed * 1.0e6)
          :gb_trees.insert({stop - ctx.now, id}, {stop, item}, q)
        end)

      {st, delta, queue, ctx}
    else
      {:out_of_domain, at, reason, st} ->
        {st, more} = read_failed(st, entry, at, reason)
        {st, merge_extra(delta, more), queue, put_in(ctx.ends[id], start - ctx.now)}

      {reason, st} ->
        {st, more} = stop_wave(st, entry, reason)
        {st, merge_extra(delta, more), queue, put_in(ctx.ends[id], start - ctx.now)}
    end
  end

  defp wave_site_at(state, body, current) do
    at = sample_micro(body, body.rest)

    case fetch_target_at(at, state) do
      {:error, reason, st} ->
        {:out_of_domain, at, reason, st}

      {:ok, own, st} ->
        deposit =
          if current != nil and current.granularity == 0 and heat_node?(st, current), do: current

        {site, st} = site_values(st, body.rest, own, deposit, false)
        site = site_geometry(site, body, body.rest)
        {:ok, Map.put(site, :release_target, &wave_release_target/2), st}
    end
  end

  defp wave_release_target(at, state) do
    case fetch_target_at(at, state) do
      {:ok, target, st} -> {target, st}
      {:error, reason, _} -> throw({:release_read_failed, at, reason})
    end
  end

  defp commit_decode(state, %{body: body} = entry, site, inputs, s, out, ctx) do
    wave = body.infowave

    {out, mech_budget_mj} =
      case s.status do
        {:terminated, reason} -> reserve_wave_mech(state, reason, body, out)
        _ -> {out, 0}
      end

    state = wave_account(state, out, site)
    through = wave.decode_sampled_us + round(out.metrics.elapsed_s * 1.0e6)
    paid = out.ledger.out.decode_heat_mj + out.ledger.out.decode_radiation_mj

    state =
      if s.status != :running or through == wave.decode_end_us do
        passages =
          add_dwell(Map.get(state, :wave_passages, %{}), state, entry, ctx.index, through)

        Map.put(state, :wave_passages, passages)
      else
        state
      end

    wire = Structure.wire({s, out})
    entry = %{entry | structure: s, wire: wave_wire(wire, :decoding, entry.wire.glow_w)}

    case s.status do
      {:terminated, reason} ->
        end_wave(state, entry, reason, out, {inputs, through, paid}, mech_budget_mj)

      :running when through < wave.decode_end_us ->
        Logger.info(
          "voxel_infowave_decode_step sid=#{inspect(s.id)} #{decode_log(wave, inputs, through, paid)}"
        )

        publish_wave(state, put_in(entry.body.infowave.decode_sampled_us, through))

      :running ->
        Logger.info(
          "voxel_infowave_decoded sid=#{inspect(s.id)} cid=#{body.caster} anchor_cell=#{inspect(body.contact.cell)} #{decode_log(wave, inputs, through, paid)} e_op_left_mj=#{s.e_op_mj} coherence=#{out.metrics.coherence}"
        )

        body = %{
          Map.delete(body, :infowave)
          | velocity: {0.0, 0.0, 0.0},
            flight_s: 0.0,
            t0_us: through
        }

        publish_wave(state, %{entry | body: body, wire: wire})
    end
  catch
    # 多格释放的外围读失败时放弃整段未提交的扣款与沉积，从段首余额散解。
    {:release_read_failed, at, reason} -> read_failed(state, entry, at, reason)
  end

  defp read_failed(st, entry, at, reason) do
    Logger.warning(
      "voxel_infowave_read sid=#{inspect(entry.structure.id)} cell=#{inspect(at)} read_error=#{inspect(reason)}"
    )

    stop_wave(st, entry, :out_of_domain)
  end

  defp wave_wire(wire, phase, glow) do
    wire = with_flight(wire, phase == :transmitting)

    %{
      wire
      | status: (wire.status -- [:transmitting, :decoding]) ++ [phase],
        glow_w: glow,
        temperature_k: 0.0
    }
  end

  defp publish_wave(state, %{structure: %{id: id}} = entry) do
    delta = wave_delta(state, id, entry.body, entry.wire, 1)
    {put_entry(state, id, entry), delta}
  end

  defp wave_delta(state, id, body, wire, live) do
    prev = state.thermal.structures[id].body
    cells = [Semblance.macro(position(prev)) | Semblance.cells(prev)]
    %{structures: %{id => Map.put(record(body, wire, live), :prev_window_cells, cells)}}
  end

  # 无爆发远传终止原因的唯一清单：只记辐射，不产爆发、不预留机械功、不派发 E3。
  @silent_wave_ends [:protected_region, :anchor_lost, :out_of_domain, :restored]

  defp stop_wave(state, entry, reason) do
    {s, out} = Structure.dissipate(entry.structure, state.magic)
    {out, mech_budget_mj} = reserve_wave_mech(state, reason, entry.body, out)
    {state, deposit} = execute(state, %{deposit: nil}, out.requests)

    end_wave(
      account(state, [out.ledger], deposit),
      %{entry | structure: s},
      reason,
      out,
      nil,
      mech_budget_mj
    )
  end

  defp decode_log(w, inputs, through, delta) do
    from = w.decode_sampled_us

    paid =
      if is_map_key(w, :launch_load_mj), do: Structure.decode_due_mj(w, from) + delta, else: 0

    windows =
      for field <- inputs.fields,
          a = max(from, from + round(field.start_s * 1.0e6)),
          b = min(through, from + round(field.end_s * 1.0e6)),
          b > a or (from == through and field.start_s <= 0 and field.end_s > 0),
          do: {a, b, field.env}

    "decode_s=#{(w.decode_end_us - w.decode_start_us) / 1.0e6} decode_cost_mj=#{w.decode_cost_mj} " <>
      "from_us=#{from} through_us=#{through} interval_paid_mj=#{delta} paid_mj=#{paid} " <>
      "medium=#{inputs.medium} field_windows_us=#{inspect(windows)}"
  end

  defp end_decode_log(%{flight: flight}, _) when flight != nil, do: ""

  defp end_decode_log(%{infowave: wave}, nil),
    do: decode_log(wave, %{fields: [], medium: :not_sampled}, wave.decode_sampled_us, 0)

  defp end_decode_log(%{infowave: wave}, {inputs, through, paid}),
    do: decode_log(wave, inputs, through, paid)

  defp reserve_wave_mech(state, reason, body, out) when reason not in @silent_wave_ends do
    {reqs, [ledger], mech_budget_mj} =
      reserve_burst_mech(state, out.requests, [out.ledger], out.events, body, state.magic)

    {%{out | requests: reqs, ledger: ledger}, mech_budget_mj}
  end

  defp reserve_wave_mech(_state, _reason, _body, out), do: {out, 0}

  defp tag_burst_parent(burst, _parent_id) when map_size(burst) == 0, do: burst

  defp tag_burst_parent(burst, parent_id) do
    Map.new(burst, fn {k, v} -> {k, Map.put(v, :parent_structure_id, parent_id)} end)
  end

  defp end_wave(
         state,
         %{structure: s, body: body, wire: wire},
         reason,
         %{
           requests: requests,
           events: [{:terminated, type, %{released_mj: released}}]
         },
         sample,
         mech_budget_mj
       ) do
    phase = if body.flight, do: :transmit, else: :decode
    original = body
    {body, _} = settle_flight(body)

    Logger.info(
      "voxel_infowave_end sid=#{inspect(s.id)} cid=#{body.caster} phase=#{phase} reason=#{reason} anchor_lost=#{body.infowave.anchor_lost} pos=#{inspect(body.rest)} #{end_decode_log(original, sample)}"
    )

    temp = Structure.terminal_port_temperature(s, requests) || 0.0
    wire = %{wire | status: wire.status -- [:flying], glow_w: 0.0, temperature_k: temp}
    extra = wave_delta(state, s.id, body, wire, Codec.structure_end_live(type))
    state = update_in(state.thermal.structures, &Map.delete(&1, s.id))

    # 无权显现时只记辐射，禁止生成有能量的爆发或邻近扰乱；仅在存在实际 E3 任务时随提交延迟派发，不运输空闭包。
    energy = if reason in @silent_wave_ends, do: 0, else: released

    release_opts =
      if mech_budget_mj > 0,
        do: [mech_budget_mj: mech_budget_mj, defer_e3: true],
        else: [defer_e3: true]

    {state, bursts, e3_jobs} =
      if energy == 0 do
        {state, %{}, []}
      else
        {st, b, job} = release(state, s.id, body.rest, energy, body, temp, release_opts)
        {st, b, if(job, do: [job], else: [])}
      end

    extra = with_bursts(extra, bursts)
    extra = if e3_jobs == [], do: extra, else: Map.put(extra, :_e3_jobs, e3_jobs)
    {state, extra}
  end

  defp wave_account(state, %{ledger: ledger, requests: requests}, site) do
    {state, deposit} = execute(state, site, requests)
    state = account(state, [ledger], deposit)
    %{state | thermal: Thermal.account_infowave(state.thermal, ledger.out, site.deposit != nil)}
  end

  defp put_entry(state, id, entry) do
    thermal = state.thermal
    %{state | thermal: %{thermal | structures: Map.put(thermal.structures, id, entry)}}
  end

  # 本拍读数的位置：落地后取落点（〈铰〉按当前时刻求值）；飞行中取飞行驱动已推进到的位置（墙钟飞行，设计 §5.8）。沉积格（接触格）只在落地后
  # 存在，并按执行时复核。
  # 同拍沉积只改变有限热源，不改占用、保护区和格温。细分格和有限液面要求
  # 精确到微格；有接触时还要区分原目标及施法者，不能复用另一人的写权限。
  defp step_site(state, body, position, readings) do
    at = sample_micro(body, position)
    contact = if body.flight == nil && body.contact, do: {body.contact, body.caster}
    key = {at, contact}

    case readings do
      %{^key => reading} ->
        {site_geometry(reading, body, position), readings}

      _ ->
        {reading, _} = site_reading(state, body, position, at)
        {site_geometry(reading, body, position), Map.put(readings, key, reading)}
    end
  end

  defp site_at(state, %{body: body} = entry, now_us) do
    position = position(entry, now_us)
    {reading, state} = site_reading(state, body, position, sample_micro(body, position))
    {site_geometry(reading, body, position), state}
  end

  defp site_at(state, body) do
    position = position(body)
    {reading, state} = site_reading(state, body, position, sample_micro(body, position))
    {site_geometry(reading, body, position), state}
  end

  defp site_geometry(reading, %{half: {x, y, z}, caster: caster} = body, position) do
    Map.merge(reading, %{
      position: position,
      max_half: max(max(x, y), z),
      caster: caster,
      combat_scope: body.combat_scope,
      origin: body.origin
    })
  end

  # 在查询缓存前选定外侧微格。负向面心取整会落回宿主格，须沿法线走一格。
  defp sample_micro(%{mount_face: face}, position) when face in [1, 3, 5] do
    at = micro(position)
    axis = div(face - 1, 2)
    put_elem(at, axis, elem(at, axis) - 1)
  end

  defp sample_micro(_, position), do: micro(position)

  defp site_reading(state, %{mount_face: face, contact: %{target: host}}, _position, at)
       when face in 1..6 do
    # 传感器测宿主，结构环境扰动取外侧真实温度。
    measured = temperature(state, heat_target(host))
    {own, state} = target_at(at, state)

    local =
      if own != nil and heat_node?(state, own),
        do: temperature(state, heat_target(own)),
        else: ambient_at(state, elem(VoxelRegion.Prefab.macro_slot(at), 0))

    {%{
       deposit: nil,
       protected: false,
       measured_k: measured,
       temperature_k: local,
       cell_c: 0.0,
       embedded: own != nil
     }, state}
  end

  defp site_reading(state, body, position, at) do
    {own, state} = target_at(at, state)

    {deposit, protected, state} =
      if body.flight == nil, do: release_cell(state, body), else: {nil, false, state}

    site_values(state, position, own, deposit, protected)
  end

  defp site_values(state, position, own, deposit, protected) do
    temperature =
      if deposit, do: temperature(state, deposit), else: local_temperature(state, own, position)

    cell_c = if deposit, do: heat_capacity(state, deposit), else: 0.0

    {%{
       deposit: deposit,
       protected: protected,
       temperature_k: temperature * 1.0,
       measured_k: temperature * 1.0,
       cell_c: cell_c * 1.0,
       embedded: own != nil,
       medium: medium(own)
     }, state}
  end

  defp micro({x, y, z}), do: {floor(x * 8), floor(y * 8), floor(z * 8)}

  @doc """
  释放格（设计 §5.5、§12.1 更正 3）：物理体的接触格仍是同一未细分热节点、且施法者此刻对它可写时返回该格目标；
  否则 `nil`。返回 `{目标 | nil, 是否因他人保护区被拒, state}`。
  """
  # 砸坑整体拒绝时也不能留下单格热写。动能和热量沿既有无沉积出口入账。
  def release_cell(state, %{meteor: _}), do: {nil, false, state}

  def release_cell(state, %{contact: %{target: %{granularity: 0} = target}, caster: caster}) do
    {current, state} = target_at(target.micro, state)

    cond do
      not (current != nil and same_target?(current, target) and heat_node?(state, current)) ->
        {nil, false, state}

      Access.writable?({:character, caster}, state.protection, [Damage.macro(current)]) ->
        {current, false, state}

      true ->
        {nil, true, state}
    end
  end

  def release_cell(state, _body), do: {nil, false, state}

  # 这里只读 target_at 返回的实占用格。结算后的格温由稀疏属性行持有，
  # 无温度记录时取该格环境值，不为一次读温构造 HP、防御和灵炁字段。
  defp temperature(state, target) do
    case Map.get(state.damage, Damage.key(target)) do
      %{temperature_kelvin: kelvin} -> kelvin
      _ -> ambient_at(state, Damage.macro(target))
    end
  end

  defp heat_capacity(state, target),
    do: Map.get(state.properties.materials[target.material], "heat_capacity_per_macro", 0.0)

  # 执行沉积请求（设计 §5.5 释放形态 + 魔法 v3 物理多格热释放）：
  # 小尺度低能释放（max_half ≤ 0.5 m 且 mj ≤ 500 kJ）保持与 P1 逐位一致的单格沉积；
  # 更大尺度或更高能量释放在物理半径内按 1/(1+d²) 精确整数分配到可写热节点宏格（余数归主接触格），
  # 严格满足 Σ deposited_mj + radiation_mj == mj。
  defp execute(state, site, requests) do
    Enum.reduce(requests, {state, zero_deposit()}, fn
      {:deposit_heat, mj, cause}, {state, d} ->
        cond do
          site.deposit == nil ->
            {state, Map.update!(d, :radiation_mj, &(&1 + mj))}

          cause == :release and multi_cell_release?(site, mj) ->
            release_shares(state, d, site, mj, :heat)

          true ->
            key = if cause == :leak, do: :leak_mj, else: :heat_mj
            cells = if mj > 0, do: MapSet.put(d.cells, Damage.macro(site.deposit)), else: d.cells

            {deposit(state, site.deposit, mj),
             d |> Map.update!(key, &(&1 + mj)) |> Map.put(:cells, cells)}
        end

      {:extract_heat, mj, limit_k, _cause}, {state, d} ->
        if site.deposit == nil or mj <= 0 do
          {state, %{d | radiation_mj: d.radiation_mj - mj}}
        else
          floor_k = max(100.0, limit_k)
          cap = max(0, trunc(site.cell_c * (site.temperature_k - floor_k) * 1000))
          drawn = min(mj, cap)
          cells = if drawn > 0, do: MapSet.put(d.cells, Damage.macro(site.deposit)), else: d.cells

          {extract(state, site.deposit, drawn),
           %{
             d
             | thermal_mj: d.thermal_mj - drawn,
               radiation_mj: d.radiation_mj - (mj - drawn),
               cells: cells
           }}
        end

      {:vent_heat, dir, mj}, {state, d} ->
        case vent_target(state, site, dir) do
          {nil, state} ->
            {state, %{d | radiation_mj: d.radiation_mj + mj}}

          {target, state} ->
            cells = if mj > 0, do: MapSet.put(d.cells, Damage.macro(target)), else: d.cells
            {deposit(state, target, mj), %{d | heat_mj: d.heat_mj + mj, cells: cells}}
        end

      {:vent_thermal, dir, mj, port}, {state, d} ->
        case vent_target(state, site, dir) do
          {nil, state} ->
            {state, %{d | radiation_mj: d.radiation_mj + mj}}

          {target, state} ->
            cell_c = heat_capacity(state, target)
            cell_t = temperature(state, target)
            apply_thermal_release_single(state, d, target, cell_c, cell_t, mj, port)
        end

      {:split_spawn, _spec}, {state, d} ->
        {state, d}

      {:release_thermal, mj, port}, {state, d} ->
        cond do
          site.deposit == nil or mj == 0 ->
            {state, %{d | radiation_mj: d.radiation_mj + mj}}

          multi_cell_release?(site, abs(mj)) ->
            release_shares(state, d, site, mj, {:thermal, port})

          true ->
            apply_thermal_release_single(
              state,
              d,
              site.deposit,
              site.cell_c,
              site.temperature_k,
              mj,
              port
            )
        end
    end)
  end

  defp multi_cell_release?(site, mj),
    do: Map.get(site, :max_half, 0.0) > 0.5 or mj > 500_000_000

  @doc "波包落点的锚格、采样格及解码终止时可能分摊释放的热节点候选格。"
  def wave_landing_cells(%{body: body, structure: s}, catalog) do
    target = body.infowave.target
    cells = [Damage.macro(target), Damage.macro(%{micro: sample_micro(body, body.rest)})]
    site = site_geometry(%{deposit: target}, body, body.rest)

    # 解码只扣运转能，端口热量不变。两类释放独立分摊，取较大者的半径即可覆盖两者。
    {heat, _} = Structure.release_split(s.e_op_mj, catalog)
    mj = max(heat, abs(s.e_th_mj))

    if target.granularity == 0 and multi_cell_release?(site, mj) do
      cells ++ Enum.map(release_candidates(site, mj), &elem(&1, 0))
    else
      cells
    end
  end

  defp release_candidates(%{position: {px, py, pz} = pos, deposit: primary} = site, mj) do
    max_half = Map.get(site, :max_half, 0.0)
    r = min(4.0, max(max_half * 2.0, 0.5 * :math.pow(mj / 50_000_000.0, 1.0 / 3.0)))
    primary_cell = Damage.macro(primary)

    for x <- floor(px - r)..floor(px + r)//1,
        y <- floor(py - r)..floor(py + r)//1,
        z <- floor(pz - r)..floor(pz + r)//1,
        {x, y, z} != primary_cell,
        d = distance(pos, {x + 0.5, y + 0.5, z + 0.5}),
        d <= r,
        do: {{x, y, z}, d}
  end

  # 按热节点权重分摊，外围无权份额只辐射，避免把能量转嫁给其他格。
  defp release_shares(state, d, site, mj, kind) do
    {weighted, state} = multi_cell_targets(state, site, abs(mj))

    Enum.reduce(distribute_mj(mj, weighted), {state, d}, fn {target, share}, {st, acc} ->
      cell = Damage.macro(target)

      cond do
        share == 0 ->
          {st, acc}

        target != site.deposit and not release_allowed?(st, site, cell) ->
          {st, %{acc | radiation_mj: acc.radiation_mj + share}}

        kind == :heat ->
          {deposit(st, target, share),
           %{acc | heat_mj: acc.heat_mj + share, cells: MapSet.put(acc.cells, cell)}}

        true ->
          {:thermal, port} = kind

          apply_thermal_release_single(
            st,
            acc,
            target,
            heat_capacity(st, target),
            temperature(st, target),
            share,
            port
          )
      end
    end)
  end

  defp release_allowed?(state, site, cell) do
    Access.writable?({:character, site.caster}, state.protection, [cell]) and
      (site.combat_scope != :sovereignty or
         VoxelRegion.World.structure_permitted?(state, site.combat_scope, site.origin, cell))
  end

  defp multi_cell_targets(state, %{position: pos, deposit: primary} = site, mj) do
    read = Map.get(site, :release_target, &target_at/2)

    {others, state} =
      Enum.reduce(release_candidates(site, mj), {[], state}, fn {{cx, cy, cz}, d}, {acc, s} ->
        {target, s} = read.({cx * 8 + 4, cy * 8 + 4, cz * 8 + 4}, s)

        if match?(%{granularity: 0}, target) and heat_node?(s, target) do
          {[{target, 1.0 / (1.0 + d * d)} | acc], s}
        else
          {acc, s}
        end
      end)

    {pcx, pcy, pcz} = Damage.macro(primary)
    pd = distance(pos, {pcx + 0.5, pcy + 0.5, pcz + 0.5})
    {[{primary, 1.0 / (1.0 + pd * pd)} | Enum.reverse(others)], state}
  end

  # 精确整数分配：其余格按 trunc(mj * w / total_w) 取整，余数全归主接触格，保证 Σ share == mj。
  defp distribute_mj(mj, [{primary, _pw}]), do: [{primary, mj}]

  defp distribute_mj(mj, [{primary, _pw} | rest] = weighted) do
    total_w = Enum.reduce(weighted, 0.0, fn {_, w}, acc -> acc + w end)

    {tail_shares, used} =
      Enum.map_reduce(rest, 0, fn {target, w}, acc ->
        share = trunc(mj * w / total_w)
        {{target, share}, acc + share}
      end)

    [{primary, mj - used} | tail_shares]
  end

  defp deposit(state, _target, 0), do: state

  defp deposit(state, target, mj),
    do: %{
      state
      | thermal:
          VoxelRegion.World.Thermal.deposit_heat(
            %{state.thermal | active: true},
            target,
            mj / 1000
          )
    }

  defp extract(state, _target, 0), do: state

  defp extract(state, target, mj),
    do: %{
      state
      | thermal:
          VoxelRegion.World.Thermal.extract_heat(
            %{state.thermal | active: true},
            target,
            mj / 1000
          )
    }

  defp apply_thermal_release_single(state, d, target, cell_c, cell_t, mj, port) when mj > 0 do
    into = min(mj, max(0, trunc(cell_c * (port - cell_t) * 1000)))
    cells = if into > 0, do: MapSet.put(d.cells, Damage.macro(target)), else: d.cells

    {deposit(state, target, into),
     %{
       d
       | thermal_mj: d.thermal_mj + into,
         radiation_mj: d.radiation_mj + mj - into,
         cells: cells
     }}
  end

  defp apply_thermal_release_single(state, d, target, cell_c, cell_t, mj, port) when mj < 0 do
    floor_k = max(100.0, port)
    drawn = min(-mj, max(0, trunc(cell_c * (cell_t - floor_k) * 1000)))
    cells = if drawn > 0, do: MapSet.put(d.cells, Damage.macro(target)), else: d.cells

    {extract(state, target, drawn),
     %{
       d
       | thermal_mj: d.thermal_mj - drawn,
         radiation_mj: d.radiation_mj - (-mj - drawn),
         cells: cells
     }}
  end

  defp apply_thermal_release_single(state, d, _target, _cell_c, _cell_t, 0, _port), do: {state, d}

  # 〈泄〉定向泄放目标格：沿 dir 取结构中心邻近宏格（先检查紧邻 1 格，跳过自身所在空气格时取同向第 1 个未细分可写热节点）。
  # 若落入他人保护区或无实体热节点，返回 nil（余量进辐射账，不越权写他人地块）。
  defp vent_target(state, %{position: {px, py, pz}, caster: caster}, dir) do
    {dx, dy, dz} = vent_offset(dir)
    base = {floor(px), floor(py), floor(pz)}
    cell = {elem(base, 0) + dx, elem(base, 1) + dy, elem(base, 2) + dz}

    if Access.writable?({:character, caster}, state.protection, [cell]) do
      {cx, cy, cz} = cell
      {target, state} = target_at({cx * 8 + 4, cy * 8 + 4, cz * 8 + 4}, state)

      if match?(%{granularity: 0}, target) and heat_node?(state, target) do
        {target, state}
      else
        {nil, state}
      end
    else
      {nil, state}
    end
  end

  defp vent_offset(:up), do: {0, 1, 0}
  defp vent_offset(:down), do: {0, -1, 0}
  defp vent_offset(:north), do: {0, 0, -1}
  defp vent_offset(:south), do: {0, 0, 1}
  defp vent_offset(:east), do: {1, 0, 0}
  defp vent_offset(:west), do: {-1, 0, 0}

  # 按去向记账（Q4-8，整数 mJ）：净热、发光、灵炁辐射（泄漏与释放的辐射半、活动能、落不进格的热），
  # 沉积进格的泄漏热与终止释放（运转储能热半 + 热份额 + 动能）。
  defp account(state, ledgers, deposit) do
    # 同一结构的步进与响应账按原顺序做一次归约。只有舍入尾差是浮点，先求本结构小计再累加。
    {heat, light, radiation, work, gravity_in, rounding} =
      Enum.reduce(ledgers, {0, 0, 0, 0, 0, 0}, fn ledger,
                                                  {heat, light, rad, work, gravity_in, rounding} ->
        out = ledger.out

        radiated =
          out.leak_radiation_mj + out.release_radiation_mj + out.vent_radiation_mj +
            out.memo_radiation_mj + out.activity_mj

        {heat + ledger.in.heat_mj, light + out.light_mj, rad + radiated,
         work + out.structure_mech_work_mj, gravity_in + ledger.in.gravity_work_mj,
         rounding + ledger.heat_rounding_mj}
      end)

    t = state.thermal

    thermal =
      Map.merge(t, %{
        structure_heat_in_mj: Map.get(t, :structure_heat_in_mj, 0) + heat,
        structure_gravity_work_mj: Map.get(t, :structure_gravity_work_mj, 0) + gravity_in,
        structure_light_mj: Map.get(t, :structure_light_mj, 0) + light,
        anima_radiated_mj: Map.get(t, :anima_radiated_mj, 0) + radiation + deposit.radiation_mj,
        structure_leak_heat_mj: Map.get(t, :structure_leak_heat_mj, 0) + deposit.leak_mj,
        structure_released_mj:
          Map.get(t, :structure_released_mj, 0) + deposit.heat_mj + deposit.thermal_mj,
        structure_mech_work_mj: Map.get(t, :structure_mech_work_mj, 0) + work,
        structure_rounding_mj: Map.get(t, :structure_rounding_mj, 0) + rounding
      })

    thermal =
      if gravity_in != 0,
        do: Thermal.ledger(thermal, :semblance_gravity_work_j, gravity_in / 1000),
        else: thermal

    %{state | thermal: thermal}
  end

  @doc """
  拍首邻居索引（设计 §5.3 第 1 步“本拍开始时建一次 8 m 空间网格”、§5.3.2）：`ordered` 是本拍步进的 `[{id, 条目}]`。

  返回包含 `sites`（按 id）、`buckets`（按桶分组）与 `ranked`（按 XYZ 排序的候选）的索引，`site = %{position, leak_w, bucket}`：位置取拍首，
  P_leak 取拍首的运行损耗（已定：实现决策，见决策稿 §11.3 #5），`bucket` 是边长 #{@grid_m} m 的网格桶。`sites` 供干预场按 id 取位置，
  `buckets` 供 `neighbors_of/4` 只看相邻 27 个桶，使每拍邻居查找的工作量与结构数成线性而不是平方。
  """
  def neighbor_index(ordered, catalog, now_us \\ nil) do
    {index, positions} = spatial_index(ordered, catalog, now_us)

    ranked =
      Map.new(positions, fn {position, _} ->
        {position, rank_neighbors(index.buckets, position, catalog.runtime)}
      end)

    Map.put(index, :ranked, ranked)
  end

  # 波包按途经位置查桶，不预排固定点邻居；只有热拍需要复用同位排序。
  defp spatial_index(ordered, catalog, now_us) do
    sites =
      for {id, %{structure: s} = entry} <- ordered, into: %{} do
        position = if now_us != nil, do: position(entry, now_us), else: position(entry)
        leak_w = Structure.neighbor_leak_w(s, entry.body, catalog)
        {id, %{position: position, leak_w: leak_w, bucket: bucket(position)}}
      end

    positions =
      Enum.group_by(sites, fn {_, site} -> site.position end, fn {id, site} ->
        {id, site.leak_w}
      end)

    buckets = Enum.group_by(positions, fn {position, _} -> bucket(position) end)
    {%{sites: sites, buckets: buckets, now_us: now_us}, positions}
  end

  defp bucket({x, y, z}), do: {floor(x / @grid_m), floor(y / @grid_m), floor(z / @grid_m)}

  @doc """
  结构 `id`（位于 `position`）本拍的邻居项（`Structure.step/4` 输入的 `neighbors`）：`position` 所在网格桶及相邻共 27 个桶里、
  距离 < 目录 `env_neighbor_radius_m` 的其他结构，按贡献 P_leak·(1 − d/r_N) 降序、并列按 id 升序，取前 `env_neighbor_max`
  个（设计 §5.3.2“只计贡献最大的 16 个邻居，并列按 id”）。排序键含唯一的 id，是全序，所以结果与桶内、桶间的遍历顺序无关。
  """
  def neighbors_of(index, id, position, %Catalog{runtime: rt}) do
    ranked =
      case index do
        %{passages: %{^id => by_id}} ->
          # 同一来源途中和停留共占一个邻居名额。合并后再截前 K，避免挤掉其他来源。
          fixed =
            neighbor_candidates(
              index.buckets,
              position,
              rt.env_neighbor_radius_m,
              nearby_buckets(position)
            )

          tick_s = Structure.tick_ms() / 1000

          weights =
            Map.new(fixed, fn {negative, sid, _, _} ->
              # 同一热拍已显现者只计显现后的运行时间，解码中的波包只取已记录的停留。
              fraction =
                case by_id[{:dwell, sid}] do
                  nil ->
                    1.0

                  {stop, _} when is_integer(index.now_us) ->
                    min(1.0, max(0, index.now_us - stop) / (tick_s * 1.0e6))

                  _ ->
                    0.0
                end

              {sid, -negative * fraction}
            end)

          by_id
          |> Enum.reduce(weights, fn {key, {_, energy}}, acc ->
            sid =
              case key do
                {:dwell, sid} -> sid
                sid -> sid
              end

            Map.update(acc, sid, energy / tick_s, &(&1 + energy / tick_s))
          end)
          |> passage_items()
          |> rank_items(rt)

        %{ranked: %{^position => items}} ->
          items

        _ ->
          rank_neighbors(index.buckets, position, rt)
      end

    select_neighbors(ranked, id, rt.env_neighbor_max)
  end

  # 同一 XYZ 共享全序，先取 K+1 再按 id 去掉自身。
  defp rank_neighbors(buckets, position, rt) do
    rank_items(
      neighbor_candidates(buckets, position, rt.env_neighbor_radius_m, nearby_buckets(position)),
      rt
    )
  end

  defp nearby_buckets(position) do
    {bx, by, bz} = bucket(position)
    for dx <- -1..1, dy <- -1..1, dz <- -1..1, do: {bx + dx, by + dy, bz + dz}
  end

  defp neighbor_candidates(buckets, position, radius, cells) do
    for cell <- cells,
        {at, group} <- Map.get(buckets, cell, []),
        d = if(at === position, do: 0.0, else: distance(position, at)),
        d < radius,
        weight = 1 - d / radius,
        {other, leak} <- group do
      {-leak * weight, other, leak, d}
    end
  end

  defp rank_items(items, rt) do
    items |> Enum.sort() |> Enum.take(rt.env_neighbor_max + 1)
  end

  defp select_neighbors(_, _, 0), do: []
  defp select_neighbors([], _, _), do: []

  defp select_neighbors([{_, id, _, _} | rest], id, n),
    do: select_neighbors(rest, id, n)

  defp select_neighbors([{_, _, w, d} | rest], id, n),
    do: [%{leak_w: w, distance_m: d} | select_neighbors(rest, id, n - 1)]

  # ---------------------------------------------------------------------------
  # P2-B：〈分〉碎片生成与〈改〉施法者远程调节
  # ---------------------------------------------------------------------------

  # 处理 `{:split_spawn, %{count, spread_deg, fragments}}`：
  # - 受施法者单人结构上限 `structures_per_caster` 约束（T7 有界生成）；
  # - 获准生成的碎片在命中/终止点周围按 `spread_deg` 对称展开，体积按 1/n 缩放、规则清空；
  # - 超出配额未能生成的碎片立即走 `Structure.dissipate/2` 释放，保证全链路整数热账闭差恒为 0。
  defp spawn_split_fragments(state, parent_entry, requests, site) do
    case Enum.find(requests, &match?({:split_spawn, _}, &1)) do
      nil ->
        {state, %{}}

      {:split_spawn, %{count: n, spread_deg: spread_deg, fragments: frags}} ->
        parent_body = parent_entry.body
        caster = parent_body.caster

        # 父体已从活跃表摘除。计配额时一并求同事务最大序号，保留父体终止记录与全部兄弟键。
        {seq, parent_n} = parent_entry.structure.id

        {own_count, last_n} =
          Enum.reduce(all(state), {0, parent_n}, fn {{birth, index}, e}, {count, last} ->
            {if(e.body.caster == caster, do: count + 1, else: count),
             if(birth == seq, do: max(last, index), else: last)}
          end)

        # 序号在线上是 u32；超过可用编号的份额与超配额碎片一样直接散解闭账。
        slots =
          max(0, min(state.magic.quotas.structures_per_caster - own_count, 0xFFFFFFFF - last_n))

        {admitted, overflow} = Enum.split(frags, slots)
        scale = :math.pow(n, -1.0 / 3.0)
        {hx, hy, hz} = parent_body.half
        child_half = {max(0.02, hx * scale), max(0.02, hy * scale), max(0.02, hz * scale)}
        {cx, cy, cz} = site.position

        spread_r =
          max(0.15, elem(child_half, 0) * 1.5) * :math.sin(spread_deg * :math.pi() / 180.0)

        now_us = MmoContracts.ServerTime.server_us(state.server_clock)

        # 父体若仍在飞行中，等质量碎片继承当前质心速度与飞行态，保证总动量与总动能精确守恒（不产生悬停幽灵动能）。
        {frag_vel, frag_flight, frag_flying?} =
          case parent_body.flight do
            %{age_s: age_s} ->
              v_now = Semblance.velocity(parent_body.velocity, age_s, parent_body.massless)
              {v_now, %{age_s: 0.0, source: nil}, true}

            nil ->
              {{0.0, 0.0, 0.0}, nil, false}
          end

        # 碎片是独立的自由体。即使历史父体有挂点，也不得继承面号、边长或宿主。
        free_body = parent_body |> Map.delete(:mount_size_m) |> Map.put(:mount_face, 0)

        {state, records} =
          admitted
          |> Enum.with_index()
          |> Enum.reduce({state, %{}}, fn {frag, idx}, {acc_state, acc_rec} ->
            frag = %{frag | id: {seq, last_n + idx + 1}}
            angle = 2.0 * :math.pi() * idx / max(1, length(admitted))
            pos = {cx + spread_r * :math.cos(angle), cy, cz + spread_r * :math.sin(angle)}

            child_coupling =
              Enum.filter(parent_body.coupling, &(&1 in [:thermal, :glow]))

            child_body = %{
              free_body
              | half: child_half,
                size1_m: max(0.02, parent_body.size1_m * scale),
                size2_mm:
                  if(parent_body.shape == 0,
                    do: 0,
                    else: max(1, round(parent_body.size2_mm * scale))
                  ),
                size3_mm:
                  if(parent_body.shape == 0,
                    do: 0,
                    else: max(1, round(parent_body.size3_mm * scale))
                  ),
                mass_g: parent_body.mass_g && parent_body.mass_g / n,
                ends_on_contact: false,
                coupling: child_coupling,
                origin: pos,
                velocity: frag_vel,
                t0_us: now_us,
                flight_s: 0.0,
                rest: pos,
                contact: nil,
                flight: frag_flight
            }

            child_wire =
              Structure.refresh_wire(
                frag,
                with_flight(parent_entry.wire, frag_flying?),
                state.magic
              )

            child_entry = %{structure: frag, body: child_body, wire: child_wire}
            acc_state = put_entry(acc_state, frag.id, child_entry)
            {acc_state, Map.put(acc_rec, frag.id, record(child_body, child_wire, 1))}
          end)

        state =
          Enum.reduce(overflow, state, fn frag, acc_state ->
            {_ended, ov_out} = Structure.dissipate(frag, acc_state.magic)
            {acc_state, ov_dep} = execute(acc_state, site, ov_out.requests)
            account(acc_state, [ov_out.ledger], ov_dep)
          end)

        {state, records}
    end
  end

  @doc """
  施法者眼睛射线对自有结构（角色编号）或接收端口（`:receiver`）求交：
  在 `max_distance` 射程内返回最近命中的合格世界结构 `{:ok, id, distance, center}`；未命中返回 `:none`。
  """
  def raycast_structure(state, cid, {ox, oy, oz}, {dx, dy, dz}, max_distance) do
    len = :math.sqrt(dx * dx + dy * dy + dz * dz)

    if len < 1.0e-9 do
      :none
    else
      dir = {dx / len, dy / len, dz / len}
      now_us = MmoContracts.ServerTime.server_us(state.server_clock)

      all(state)
      |> Enum.reduce(nil, fn {id, entry}, best ->
        body = entry.body

        eligible =
          if cid == :receiver,
            do: is_boolean(entry.structure.receive_enabled),
            else: body.caster == cid

        if entry.structure.status == :running and eligible and not Map.has_key?(body, :infowave) and
             body.anchor_type != @body_anchor and not is_map_key(entry, :delivery) do
          center = position(entry, now_us)

          case ray_hit_entry({ox, oy, oz}, dir, center, entry, now_us, max_distance) do
            {:ok, t} when best == nil or t < elem(best, 1) -> {id, t, center}
            _ -> best
          end
        else
          best
        end
      end)
      |> case do
        nil -> :none
        {id, dist, center} -> {:ok, id, dist, center}
      end
    end
  end

  # 旋转〈铰〉结构把射线反旋到局部系后按原生半尺寸盒求交，避免旋转门沿旧轴对齐盒误判。
  defp ray_hit_entry(
         {ox, oy, oz},
         dir,
         {cx, cy, cz},
         %{
           structure: %Structure{hinge: %{motion_kind: :revolute} = h} = s,
           body: %{flight: nil} = body
         },
         now_us,
         max_d
       ) do
    theta = Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0
    local_o = rotate_vec({ox - cx, oy - cy, oz - cz}, h.axis_vec, -theta)
    local_d = rotate_vec(dir, h.axis_vec, -theta)
    ray_hit_body(local_o, local_d, {0.0, 0.0, 0.0}, body, max_d)
  end

  defp ray_hit_entry(origin, dir, center, %{body: body}, _now_us, max_d),
    do: ray_hit_body(origin, dir, center, body, max_d)

  defp ray_hit_body({ox, oy, oz}, {dx, dy, dz}, {cx, cy, cz}, %{shape: 0, size1_m: r}, max_d) do
    mx = ox - cx
    my = oy - cy
    mz = oz - cz
    b = mx * dx + my * dy + mz * dz
    c = mx * mx + my * my + mz * mz - r * r
    disc = b * b - c

    if disc >= 0.0 do
      sq = :math.sqrt(disc)
      t = if -b - sq >= 0.0, do: -b - sq, else: -b + sq
      if t >= 0.0 and t <= max_d, do: {:ok, t}, else: :miss
    else
      :miss
    end
  end

  defp ray_hit_body({ox, oy, oz}, {dx, dy, dz}, {cx, cy, cz}, %{half: {hx, hy, hz}}, max_d) do
    slabs = [
      {ox, dx, cx - hx, cx + hx},
      {oy, dy, cy - hy, cy + hy},
      {oz, dz, cz - hz, cz + hz}
    ]

    Enum.reduce_while(slabs, {0.0, max_d}, fn {o, d, lo, hi}, {tmin, tmax} ->
      if abs(d) < 1.0e-9 do
        if o >= lo and o <= hi, do: {:cont, {tmin, tmax}}, else: {:halt, :miss}
      else
        t1 = (lo - o) / d
        t2 = (hi - o) / d
        {nmin, nmax} = {max(tmin, min(t1, t2)), min(tmax, max(t1, t2))}
        if nmin <= nmax, do: {:cont, {nmin, nmax}}, else: {:halt, :miss}
      end
    end)
    |> case do
      :miss -> :miss
      {tmin, _tmax} when tmin >= 0.0 and tmin <= max_d -> {:ok, tmin}
      _ -> :miss
    end
  end

  # 单弹重力做功（设计稿 §8 L298）：带质量飞行体在自然结算或重锚点按高度差同步一次 kinetic_mj 与机械功账目。
  defp settle_gravity(
         state,
         s,
         %{massless: false, mass_g: mass_g, origin: {_, oy, _}},
         {_, py, _}
       )
       when is_number(mass_g) and mass_g > 0 do
    delta_g_mj = round(mass_g * Semblance.gravity() * (oy - py))
    {next_s, g_out} = Structure.apply_gravity_work(s, delta_g_mj)
    {account(state, [g_out.ledger], zero_deposit()), next_s}
  end

  defp settle_gravity(state, s, _body, _point), do: {state, s}

  # C8 (#11)：在热拍外终止/受击前消费该结构已到达 World 的待结算接触载荷（含撞击与做功）；
  # 若载荷本身已导致结构崩解或衰竭，直接产出终止记录与延迟 E3 闭包，不再把已终止结构送入运行态操作。
  defp consume_pending_load_for(%{thermal: thermal} = state, id, entry, site, catalog, now_us) do
    case Map.get(thermal, :pending_contact_loads) do
      %{^id => by_cid} = pending ->
        state = %{
          state
          | thermal: Map.put(thermal, :pending_contact_loads, Map.delete(pending, id))
        }

        s = entry.structure
        body = entry.body
        {_p, _h, impact_load_mj, work_mj} = summarize_contact_loads(by_cid, s)

        {s, state, early_end} =
          if s.status == :running and impact_load_mj > 0 do
            {s_loaded, load_out} = Structure.apply_contact_load(s, impact_load_mj, catalog)

            {reqs, ledgers, mech_budget_mj} =
              reserve_burst_mech(
                state,
                load_out.requests,
                [load_out.ledger],
                load_out.events,
                body,
                catalog
              )

            {state, load_dep} = execute(state, site, reqs)
            state = account(state, ledgers, load_dep)

            {s_loaded, state,
             if(s_loaded.status != :running,
               do: {load_out, load_dep, mech_budget_mj, "hit=character_load"}
             )}
          else
            {s, state, nil}
          end

        {s, state, early_end} =
          if s.status == :running and work_mj > 0 do
            {s_worked, work_out} = Structure.apply_mech_work(s, work_mj, catalog)

            {reqs, ledgers, mech_budget_mj} =
              reserve_burst_mech(
                state,
                work_out.requests,
                [work_out.ledger],
                work_out.events,
                body,
                catalog
              )

            {state, work_dep} = execute(state, site, reqs)
            state = account(state, ledgers, work_dep)

            {s_worked, state,
             if(s_worked.status != :running,
               do: {work_out, work_dep, mech_budget_mj, "cause=mech_work"}
             )}
          else
            {s, state, early_end}
          end

        if s.status != :running do
          {:terminated, ending} = s.status
          {end_out, end_dep, mech_budget_mj, reason_tag} = early_end

          released_mj =
            Enum.sum(for {:terminated, _, %{released_mj: mj}} <- end_out.events, do: mj)

          wire = Structure.refresh_wire(s, entry.wire, catalog)
          state = %{state | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))}

          {state, bursts, e3_job} =
            release(state, id, site.position, released_mj, body, wire.temperature_k,
              mech_budget_mj: mech_budget_mj,
              now_us: now_us,
              defer_e3: true
            )

          e3_job = e3_job || fn -> :ok end

          {settled_body, _} = settle_flight(body)

          log_end(
            state,
            id,
            settled_body,
            ending,
            s.last_tick,
            released_mj,
            end_dep,
            site,
            reason_tag
          )

          extra =
            with_bursts(
              %{
                structures: %{
                  id =>
                    record(
                      settled_body,
                      with_flight(wire, false),
                      Codec.structure_end_live(ending)
                    )
                }
              },
              bursts
            )

          {:terminated, state, extra, e3_job}
        else
          {:running, state, s}
        end

      _ ->
        {:running, state, entry.structure}
    end
  end

  @doc """
  对自有运行中结构执行施法者远程调节（P2-B `act.adjust`）：
  由 `World.Casting.settle_adjust/5` 调用，执行旋钮调节、主动终止释放或重建泄放口并更新结构热账。
  传入 `defer_e3: true` 时返回 `{:ok, state, extra, e3_job}`，由调用方在事务落盘成功后再触发 E3 冲击波派发。
  """
  def apply_caster_adjust(state, id, cid, action, catalog, opts \\ []) do
    defer_e3? = Keyword.get(opts, :defer_e3, false)

    case Map.fetch(all(state), id) do
      :error ->
        {:error, :no_target}

      {:ok, %{body: %{caster: other}}} when other != cid ->
        {:error, :not_owner}

      {:ok, %{delivery: _}} ->
        {:error, :not_running}

      {:ok, entry} ->
        now_us = MmoContracts.ServerTime.server_us(state.server_clock)
        {site, state} = site_at(state, entry, now_us)

        pending_res =
          if action.params["target_op"] == "release" do
            consume_pending_load_for(state, id, entry, site, catalog, now_us)
          else
            {:running, state, entry.structure}
          end

        case pending_res do
          {:terminated, state, end_extra, e3_job} ->
            if defer_e3? do
              {:ok, state, end_extra, e3_job}
            else
              e3_job.()
              {:ok, state, end_extra}
            end

          {:running, state, base_s} ->
            # C6 / C8 (#07)：飞行中有质量结构远程释放时先按当前飞行位置结清重力功。
            {state, base_s} =
              if action.params["target_op"] == "release" and entry.body.flight != nil do
                settle_gravity(state, base_s, entry.body, position(entry.body))
              else
                {state, base_s}
              end

            case Structure.caster_adjust(base_s, action, catalog, now_us) do
              {:error, reason} ->
                {:error, reason}

              {:ok, next_s, out} ->
                if next_s.fold || next_s.appearance, do: log_optics(next_s)

                {reqs, ledgers, mech_budget_mj} =
                  if next_s.status != :running do
                    reserve_burst_mech(
                      state,
                      out.requests,
                      [out.ledger],
                      out.events,
                      entry.body,
                      catalog
                    )
                  else
                    {out.requests, [out.ledger], 0}
                  end

                {state, deposit} = execute(state, site, reqs)
                state = account(state, ledgers, deposit)
                wire = Structure.refresh_wire(next_s, entry.wire, catalog)

                if next_s.status != :running do
                  released_mj =
                    Enum.sum(for {:terminated, _, %{released_mj: mj}} <- out.events, do: mj)

                  state = %{
                    state
                    | thermal: Map.update!(state.thermal, :structures, &Map.delete(&1, id))
                  }

                  {state, bursts, e3_job} =
                    release(state, id, site.position, released_mj, entry.body, wire.temperature_k,
                      mech_budget_mj: mech_budget_mj,
                      now_us: now_us,
                      defer_e3: true
                    )

                  e3_job = e3_job || fn -> :ok end

                  live = Codec.structure_end_live(:released)

                  extra =
                    with_bursts(
                      %{structures: %{id => record(entry.body, with_flight(wire, false), live)}},
                      bursts
                    )

                  if defer_e3? do
                    {:ok, state, extra, e3_job}
                  else
                    e3_job.()
                    {:ok, state, extra}
                  end
                else
                  state = put_entry(state, id, %{entry | structure: next_s, wire: wire})
                  extra = %{structure_states: %{id => record(entry.body, wire, 1)}}
                  if defer_e3?, do: {:ok, state, extra, fn -> :ok end}, else: {:ok, state, extra}
                end
            end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # 干预场（切片 6，设计 §5.3 第 0′ 步、§7.3；决策稿 §6.1）
  # ---------------------------------------------------------------------------

  # 本拍仍有场的发出者（带〈乱〉且拍首预付的存续 t_eff > 0）：位置与网格桶取拍首（同邻居索引），战斗范围取施放时的快照。
  # 场的存续只依赖发出者自身的拍首状态（`Structure.disruption_field/4` 的契约），所以与结构的处理顺序无关。
  defp emitters(ordered, neighbors, tick, catalog) do
    for {id, %{structure: %Structure{activity: %{radius_m: radius}} = s, body: body}} <- ordered,
        probe = Structure.disruption_field(s, 0.0, tick, catalog),
        probe != nil do
      %{
        id: id,
        structure: s,
        caster: body.caster,
        scope: body.combat_scope,
        radius_m: radius,
        t_eff_s: probe.seconds
      }
      |> Map.merge(Map.take(neighbors.sites[id], [:position, :bucket]))
    end
  end

  # 每个目标本拍收到的干预场 %{目标 id => [field]}（设计 §7.3）：半径内全部运行中结构，含施法者自己的其他结构（误伤己方），
  # 不含发出者自身（v2.7 R2）。作用于他人结构先过 `MmoContracts.Harm`（发出者施放时的战斗范围、发出者位置、目标位置；
  # 设计 §14.0 Q7、决策稿 Q6-3）；同一施法者的结构不是“他人”，不判。每个发出者记一行 `voxel_structure_field`，`doses` 的
  # 剂量是“单位精度、零装载”的扰乱量 D0·env·t_eff（与施法者处同一口径，目标的实际欠账取决于它自己的精度与装载）。
  defp fields(state, emitters, ordered, neighbors, tick, catalog) do
    Enum.reduce(emitters, %{}, fn e, acc ->
      hits =
        for {id, %{body: body}} <- ordered,
            id != e.id,
            n = neighbors.sites[id],
            near_bucket?(e, n.bucket),
            d = distance(e.position, n.position),
            field = Structure.disruption_field(e.structure, d, tick, catalog),
            field != nil,
            do:
              {id, field,
               body.caster == e.caster or
                 VoxelRegion.World.structure_permitted?(state, e.scope, e.position, n.position)}

      Logger.info(
        "voxel_structure_field emitter=#{inspect(e.id)} cid=#{e.caster} tick=#{tick} t_eff_s=#{e.t_eff_s} radius_m=#{e.radius_m} " <>
          "targets=#{Enum.count(hits, &elem(&1, 2))} doses=#{inspect(for {id, f, ok} <- hits, do: {id, Structure.windup_dose(f, catalog), ok})}"
      )

      Enum.reduce(hits, acc, fn
        {id, field, true}, acc -> Map.update(acc, id, [field], &[field | &1])
        {_id, _field, false}, acc -> acc
      end)
    end)
  end

  # 施法者处的前摇扰乱量（设计 §5.5 打断行、§7.3“打断前摇”；落地稿 D7）：本拍对每个前摇中的施法者按“单位精度、零装载”
  # 累计 `Structure.windup_dose/2`，累计首次达到目录 `runtime.windup_interrupt_dose`（0.3）时向前摇 owner（Player）发一次
  # `{:windup_disrupted, 动作键, 累计量}`，由 Player 判断是否仍在前摇并打断（World 不持有前摇计时，D7）。
  # 位置取待施放里的施法者快照（前摇开始时给出，第 k 步检查时随快照刷新；决策稿 Q6-2：World 不向 Scene 拉位置，
  # 移动超过 0.25 m 已由 Player 打断，误差有界）。他人的场先过 Harm（施法者本人对自己的场不判）。
  defp windup_doses(state, [], _tick, _catalog), do: state

  defp windup_doses(
         %{pending_casts: casts} = state,
         emitters,
         tick,
         %Catalog{runtime: rt} = catalog
       ) do
    casts =
      Map.new(casts, fn {cid, pending} ->
        at = pending.actor.position

        dose =
          Enum.sum(
            for e <- emitters,
                e.caster == cid or
                  VoxelRegion.World.structure_permitted?(state, e.scope, e.position, at),
                field =
                  Structure.disruption_field(e.structure, distance(e.position, at), tick, catalog),
                field != nil,
                do: Structure.windup_dose(field, catalog)
          )

        {cid, accumulate_windup_dose(pending, dose, tick, rt.windup_interrupt_dose)}
      end)

    %{state | pending_casts: casts}
  end

  defp accumulate_windup_dose(pending, dose, _tick, _threshold) when dose == 0, do: pending

  defp accumulate_windup_dose(pending, dose, tick, threshold) do
    total = pending.windup_dose + dose
    key = pending.actor.action_key
    notify = total >= threshold and not pending.disrupted

    Logger.info(
      "voxel_cast_dose cid=#{pending.actor.cid} key=#{inspect(key)} tick=#{tick} dose=#{dose} total=#{total} " <>
        "threshold=#{threshold} notify=#{notify}"
    )

    if notify do
      send(pending.actor.player, {:windup_disrupted, key, total})

      Logger.info(
        "voxel_cast_disrupted cid=#{pending.actor.cid} key=#{inspect(key)} tick=#{tick} dose=#{total}"
      )
    end

    %{pending | windup_dose: total, disrupted: pending.disrupted or notify}
  end

  # 发出者的作用半径可达的网格桶（半径不超过网格边长时即相邻 27 桶）。
  defp near_bucket?(%{bucket: {ex, ey, ez}, radius_m: radius}, {x, y, z}) do
    reach = max(1, ceil(radius / @grid_m))
    abs(x - ex) <= reach and abs(y - ey) <= reach and abs(z - ez) <= reach
  end

  # ---------------------------------------------------------------------------
  # 终止释放剂量（设计 §5.5 P3-9；决策稿 §11.3 #6，用户 2026-11-26 裁定“下一热拍生效”）
  # ---------------------------------------------------------------------------

  # 终止释放事件：每次终止（热拍内、投射物提交点、交付、散解、恢复散解）都经过这里，一次释放有两个后果：
  #
  # 1. 邻近释放剂量：在 World 唯一的待生效队列 `thermal.structure_releases` 末尾追加一条
  #    `%{id, position, energy_mj, caster, scope, seq}`——释放者 id、释放位置、释放能量 E（终止事件的 `released_mj`）、
  #    施法者与施放时的战斗范围（作用于他人结构时判 Harm），以及释放时 World 最后一笔已提交事务的序号（收件人只取创建事务
  #    序号不大于它的结构，即释放时已经存在的）。须在终止的结构移出之后调用：结构已全部移出时没有收件人，队列一并删除，
  #    不留残余（没有魔法的世界 `thermal` 因此不出现这个键）。
  # 2. 能量爆发（Hello 49，规则在 `World.Bursts`）：同一释放位置、同一 E，温度取终态记录的端口温度 `temperature_k`，
  #    t0 取服务器时间线此刻。返回 `{state, 爆发增量}`，调用方把爆发随终止记录放进同一笔事务（只广播、不落盘）。
  # 自身锚没有世界接触格，也不产生爆发或邻近造物的释放扰乱剂量。
  defp positive_released_mj(events) do
    Enum.sum(
      for {:terminated, _, info} <- events do
        Map.get(info, :positive_released_mj, Map.get(info, :released_mj, 0))
      end
    )
  end

  @doc "按需加载已配置的异步后端模块并检查指定可选能力（避免 BEAM 首次懒加载前 `function_exported?/3` 误判 false）。"
  def backend_exported?(backend, fun, arity) when is_atom(backend) and backend != nil do
    Code.ensure_loaded?(backend) and function_exported?(backend, fun, arity)
  end

  def backend_exported?(_backend, _fun, _arity), do: false

  defp burst_shockwave_enabled?(state),
    do: backend_exported?(Map.get(state, :projectile_backend), :burst_candidates, 1)

  # C5：结构终止满足 E3 爆发门槛且 World 接入冲击波后端时，从正释放能（E_op + max(0, E_th)）
  # 一次性按 η_mech 预留整数机械预算记入 structure_mech_work_mj，并从热/辐射请求与账目扣减同等额度，消除双重造能。
  defp reserve_burst_mech(state, requests, ledgers, events, body, catalog) do
    pos_mj = positive_released_mj(events)

    if body.anchor_type != @body_anchor and burst_shockwave_enabled?(state) and
         pos_mj >= Bursts.threshold_mj() do
      budget = round(pos_mj * Momentum.eta_mech())

      deduct_mech_from_termination(
        requests,
        ledgers,
        budget,
        catalog.runtime.release_heat_fraction
      )
    else
      {requests, ledgers, 0}
    end
  end

  defp deduct_mech_from_termination(requests, ledgers, budget, heat_frac) when budget > 0 do
    op_heat_avail = Enum.sum(for l <- ledgers, do: Map.get(l.out, :release_heat_mj, 0))
    op_rad_avail = Enum.sum(for l <- ledgers, do: Map.get(l.out, :release_radiation_mj, 0))
    th_pos_avail = Enum.sum(for l <- ledgers, do: max(0, Map.get(l.out, :release_thermal_mj, 0)))
    op_avail = op_heat_avail + op_rad_avail

    op_deduct0 = min(op_avail, min(budget, round(op_avail * Momentum.eta_mech())))
    th_deduct = min(th_pos_avail, budget - op_deduct0)
    op_deduct = min(op_avail, budget - th_deduct)

    heat_deduct0 = min(op_heat_avail, round(op_deduct * heat_frac))
    rad_deduct = min(op_rad_avail, op_deduct - heat_deduct0)
    heat_deduct = min(op_heat_avail, op_deduct - rad_deduct)
    reserved = heat_deduct + rad_deduct + th_deduct

    if reserved == 0 do
      {requests, ledgers, 0}
    else
      {next_reqs, 0, 0} =
        Enum.reduce(requests, {[], heat_deduct, th_deduct}, fn req, {acc, h_rem, t_rem} ->
          case req do
            {:deposit_heat, mj, :release} when h_rem > 0 ->
              cut = min(mj, h_rem)
              rem_mj = mj - cut
              acc = if rem_mj > 0, do: [{:deposit_heat, rem_mj, :release} | acc], else: acc
              {acc, h_rem - cut, t_rem}

            {:release_thermal, mj, port} when mj > 0 and t_rem > 0 ->
              cut = min(mj, t_rem)
              rem_mj = mj - cut
              acc = if rem_mj > 0, do: [{:release_thermal, rem_mj, port} | acc], else: acc
              {acc, h_rem, t_rem - cut}

            other ->
              {[other | acc], h_rem, t_rem}
          end
        end)

      {next_ledgers, 0, 0, 0} =
        Enum.reduce(ledgers, {[], heat_deduct, rad_deduct, th_deduct}, fn l,
                                                                          {acc, h_rem, r_rem,
                                                                           t_rem} ->
          out = l.out
          h_cut = min(Map.get(out, :release_heat_mj, 0), h_rem)
          r_cut = min(Map.get(out, :release_radiation_mj, 0), r_rem)
          t_cut = min(max(0, Map.get(out, :release_thermal_mj, 0)), t_rem)
          cut_total = h_cut + r_cut + t_cut

          out =
            if cut_total > 0 do
              out
              |> Map.update!(:release_heat_mj, &(&1 - h_cut))
              |> Map.update!(:release_radiation_mj, &(&1 - r_cut))
              |> Map.update!(:release_thermal_mj, &(&1 - t_cut))
              |> Map.update(:structure_mech_work_mj, cut_total, &(&1 + cut_total))
            else
              out
            end

          {[%{l | out: out} | acc], h_rem - h_cut, r_rem - r_cut, t_rem - t_cut}
        end)

      {Enum.reverse(next_reqs), Enum.reverse(next_ledgers), reserved}
    end
  end

  defp deduct_mech_from_termination(requests, ledgers, _budget, _heat_frac),
    do: {requests, ledgers, 0}

  # 立即释放和热拍释放共享 E3 预留与事件构造；远程调节仅在追加成功后执行任务。
  defp release(state, id, position, released_mj, body, temperature_k, opts) do
    {next, bursts, logs, job} =
      prepare_release(state, id, position, released_mj, body, temperature_k, [], opts)

    Enum.each(logs, &emit_step_log/1)

    if Keyword.get(opts, :defer_e3, false) do
      {next, bursts, job}
    else
      if job, do: job.()
      {next, bursts}
    end
  end

  defp step_release(state, id, position, released_mj, body, temperature_k, logs, opts) do
    {next, bursts, logs, job} =
      prepare_release(state, id, position, released_mj, body, temperature_k, logs, opts)

    if job, do: job.()
    {next, bursts, logs}
  end

  defp prepare_release(
         state,
         _id,
         _position,
         _mj,
         %{anchor_type: @body_anchor},
         _temp,
         logs,
         _opts
       ),
       do: {state, %{}, logs, nil}

  defp prepare_release(state, id, position, released_mj, body, temperature_k, logs, opts) do
    event = %{
      id: id,
      position: position,
      energy_mj: released_mj,
      caster: body.caster,
      scope: body.combat_scope,
      seq: state.seq
    }

    thermal = state.thermal

    thermal =
      if thermal.structures == %{},
        do: Map.delete(thermal, :structure_releases),
        else: Map.update(thermal, :structure_releases, [event], &(&1 ++ [event]))

    now_us = Keyword.get(opts, :now_us) || MmoContracts.ServerTime.server_us(state.server_clock)
    bursts = Bursts.structure_release(id, position, released_mj, temperature_k, now_us)
    mech_budget_mj = Keyword.get(opts, :mech_budget_mj, 0)
    next_state = %{state | thermal: thermal}
    backend = Map.get(next_state, :projectile_backend)

    e3_job =
      if bursts != %{} and mech_budget_mj > 0 and backend_exported?(backend, :burst_candidates, 1) do
        %{{:structure, ^id} => burst} = bursts

        # D2-A (#12)：保留存活护盾原始半尺寸与旋转姿态，按爆心到 OBB 最短距离筛选，避免漏盾角或旋转空角误挡。
        obstacles = shield_obstacles_near(next_state, id, burst.center, burst.radius_m, now_us)
        scope = VoxelRegion.World.Projectiles.scope(state)

        fn ->
          dispatch_burst_shockwave(backend, scope, id, body, burst, mech_budget_mj, obstacles)
        end
      else
        nil
      end

    {next_state, bursts, [{:burst, id, body, released_mj, bursts} | logs], e3_job}
  end

  defp shield_obstacles_near(state, exclude_id, center, radius_m, now_us) do
    r2 = radius_m * radius_m

    Enum.reduce(all(state), [], fn {tid, %{structure: s, body: body} = entry}, acc ->
      if tid != exclude_id and not Map.has_key?(body, :infowave) and body.flight == nil and
           not Map.has_key?(entry, :delivery) and
           Structure.contact_enabled?(s) do
        pos = position(entry, now_us)
        rot = entry_rotation(s, now_us)

        if Semblance.point_obb_distance_sq(center, pos, body.half, rot) <= r2 do
          [%{center: pos, half: body.half, rot: rot} | acc]
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp entry_rotation(%Structure{hinge: %{motion_kind: :revolute} = h} = s, now_us),
    do: {h.axis_vec, Structure.hinge_angle_cdeg(s, now_us) * :math.pi() / 18_000.0}

  defp entry_rotation(_s, _now_us), do: nil

  # 动量切片 3（E3 能量预算法）：异步采集存活角色上下文，回到 World 做权威体素与护盾遮挡分账。
  defp dispatch_burst_shockwave(backend, scope, id, body, burst, mech_budget_mj, shield_obstacles) do
    world_pid = self()

    Task.start(fn ->
      candidates = backend.burst_candidates(scope)
      # 只给内部交付附上施法时控制者，爆发广播仍使用原始记录。
      burst = Map.put(burst, :controller, body.controller)

      send(
        world_pid,
        {:burst_shockwave_candidates, id, burst, body.caster, body.combat_scope, mech_budget_mj,
         shield_obstacles, candidates}
      )
    end)

    :ok
  end

  # 可观测面（AGENTS §3）：每次终止一行；爆发时带全部线上字段，未到门槛时带门槛，便于直接对照 `voxel_structure_end`。
  defp log_burst(id, body, released_mj, bursts) when bursts == %{},
    do:
      Logger.info(
        "voxel_burst source=structure sid=#{inspect(id)} cid=#{body.caster} emitted=false released_mj=#{released_mj} " <>
          "threshold_mj=#{Bursts.threshold_mj()}"
      )

  defp log_burst(id, body, _released_mj, bursts) do
    %{{:structure, ^id} => b} = bursts

    Logger.info(
      "voxel_burst source=structure sid=#{inspect(id)} cid=#{body.caster} emitted=true t0_us=#{b.t0_us} " <>
        "center=#{inspect(b.center)} radius_m=#{b.radius_m} energy_mj=#{b.energy_mj} temperature_k=#{b.temperature_k}"
    )
  end

  # 投射物提交点的事务附加字段：有爆发时才带 `bursts` 键（无爆发的事务与 Hello 49 之前逐位相同）。
  defp with_bursts(extra, bursts) when bursts == %{}, do: extra
  defp with_bursts(extra, bursts), do: Map.put(extra, :bursts, bursts)

  # 热拍拍首取走待生效队列（用完清空：键随之删除）。
  defp take_releases(%{thermal: thermal} = state) do
    {releases, thermal} = Map.pop(thermal, :structure_releases, [])
    {releases, %{state | thermal: thermal}}
  end

  # 热拍拍首取走本拍累计的角色单向接触载荷（用完清空：键随之删除）。
  defp take_contact_loads(%{thermal: thermal} = state) do
    {loads, thermal} = Map.pop(thermal, :pending_contact_loads, %{})
    {loads, %{state | thermal: thermal}}
  end

  # 动量切片 3c（C4）：把单热拍（dt = 0.5 s = 30 个 60 Hz 模拟拍）内各角色对同一结构的载荷汇总为：
  # - `pressure_n`（牛顿近似，lin16 `0..65535`）：Σ impulse_ns / 0.5 + Σ_cid min(support_ticks / 30.0, 1.0) * weight_n
  # - `mech_hit?`：本拍是否发生法向接触冲击
  # - `impact_load_mj`：仅对明显撞击（max_approach_mps >= 1.5 m/s 且 impulse_ns > 0）换算机械冲击能量，
  #   避免角色静立或轻步行走在桥面上消耗护盾/桥板承载分段。
  defp summarize_contact_loads(by_cid, _s) when map_size(by_cid) == 0, do: {0, false, 0, 0}

  defp summarize_contact_loads(by_cid, s) do
    dt_s = Structure.tick_ms() / 1000.0
    contact_enabled? = Structure.contact_enabled?(s)

    {total_impulse_ns, total_hits, support_force_n, impact_load_mj, total_work_mj} =
      Enum.reduce(by_cid, {0.0, 0, 0.0, 0, 0}, fn {_cid, l}, {imp, hits, sup, impact, work} ->
        cid_impact_mj =
          if contact_enabled? and l.impulse_ns > 0.0 and l.max_approach_mps >= 1.5,
            do: round(0.5 * l.impulse_ns * l.max_approach_mps * 1000),
            else: 0

        {
          imp + l.impulse_ns,
          hits + l.hit_count,
          sup + min(l.support_ticks / 30.0, 1.0) * l.weight_n,
          impact + cid_impact_mj,
          work + Map.get(l, :work_mj, 0)
        }
      end)

    raw_n = total_impulse_ns / dt_s + support_force_n
    pressure_n = raw_n |> max(0.0) |> min(65_535.0) |> round()
    mech_hit? = total_impulse_ns > 0.0 or total_hits > 0

    {pressure_n, mech_hit?, impact_load_mj, total_work_mj}
  end

  # 第 6 步的剂量输入（`Structure.step/4` 的 `release_doses`）：`releases` 是上一热拍以来的全部释放事件（按终止先后），
  # `ordered` 是本拍步进的结构（不含冻结交付：冻结期不受剂量，与干预场一致）。距离按拍首位置（邻居索引的 `sites`，与邻居项、
  # 干预场同一快照）；候选只看释放位置所在网格桶及其相邻桶（半径不超过网格边长时即 27 桶）。收件人只限释放时已经存在的
  # 结构（id 的创建事务序号 ≤ 事件的 `seq`）；作用于他人结构先过 `MmoContracts.Harm`（释放者施放时的战斗范围、释放位置、
  # 目标位置），同一施法者的结构不判——与干预场 `fields/5` 同一条判定。每个事件记一行 `voxel_structure_release`
  # （`doses=[{目标 id, 距离 m, 是否准许}]`）。返回 %{目标 id => [%{energy_mj, distance_m}]}；每个目标的剂量按（距离, 能量）
  # 排序，使 `Structure.step/4` 里的浮点求和与释放的先后无关。
  defp release_doses(_state, [], _ordered, _neighbors, _tick, _catalog), do: %{}

  defp release_doses(state, releases, ordered, neighbors, tick, %Catalog{runtime: rt}) do
    radius = rt.release_dose_radius_m
    reach = max(1, ceil(radius / @grid_m))
    casters = Map.new(ordered, fn {id, %{body: body}} -> {id, body.caster} end)

    releases
    |> Enum.flat_map(fn r ->
      {bx, by, bz} = bucket(r.position)

      targets =
        for(
          dx <- -reach..reach,
          dy <- -reach..reach,
          dz <- -reach..reach,
          {at, group} <- Map.get(neighbors.buckets, {bx + dx, by + dy, bz + dz}, []),
          d = distance(r.position, at),
          d < radius,
          {id, _} <- group,
          elem(id, 0) <= r.seq,
          do:
            {id, d,
             casters[id] == r.caster or
               VoxelRegion.World.structure_permitted?(state, r.scope, r.position, at)}
        )
        |> Enum.sort()

      Logger.info(
        "voxel_structure_release sid=#{inspect(r.id)} cid=#{r.caster} tick=#{tick} energy_mj=#{r.energy_mj} " <>
          "targets=#{Enum.count(targets, &elem(&1, 2))} doses=#{inspect(targets)}"
      )

      for {id, d, true} <- targets, do: {id, %{energy_mj: r.energy_mj, distance_m: d}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, doses} -> {id, Enum.sort_by(doses, &{&1.distance_m, &1.energy_mj})} end)
  end

  defp distance({ax, ay, az}, {bx, by, bz}),
    do: :math.sqrt((bx - ax) ** 2 + (by - ay) ** 2 + (bz - az) ** 2)

  @doc """
  物理体弹道的 canonical 求交（`Magic.Semblance.trace/8`、`segment/5` 的 `cast` 回调；施放时的预测与飞行驱动共用）：
  与工具同一 Amanatides–Woo 射线，命中返回 `{{目标, 进入的微格}, state}`，否则 `{nil, state}`。
  """
  def cast(origin, direction, length, state),
    do: cast(origin, direction, length, state, &target_at/2)

  defp cast(origin, direction, length, state, lookup) do
    at = fn micro, s ->
      {target, s} = lookup.(micro, s)
      {target && {target, micro}, s}
    end

    case Damage.raycast(origin, direction, length, state, at) do
      {:ok, hit, state} -> {hit, state}
      {:error, :no_target, state} -> {nil, state}
    end
  end
end
