defmodule VoxelRegion.Electromagnetism do
  @moduledoc """
  全局系统功能：电磁加速与轨道炮涌现判定的唯一物理事实源（SSOT）。

  路线 B（体素工坊直流电路轨道炮）与路线 C（魔法 `cpl.conduct` 超电磁炮）共用加速公式，分档限制速度与效率。
  总消耗严格等于新增动能和电弧损耗之和（整数 mJ）。
  - 工坊轨道炮最小出膛速度门槛 `40.0 m/s`、最小电枢横向电流门槛 `100.0 A`。

  本模块是纯函数模块，不读取 World 状态、不写入世界、不产生副作用。
  """

  alias VoxelRegion.{Circuit, Damage}

  @micro VoxelRegion.Spatial.micro_resolution()
  @micro_m 1.0 / @micro

  # 增强型体素磁轨等效电感梯度（H/m）
  @rail_inductance_h_per_m 5.0e-3
  # 电磁加速效率（动能 / 总消耗电能），余下进入电弧与轨道损耗
  @em_efficiency 0.85
  # 弹丸安全速度上限（m/s）
  @max_speed_mps 300.0
  # 工坊轨道炮最小有效出膛速度（m/s）
  @min_launch_speed_mps 40.0
  # 工坊轨道炮最小电枢横向电流（A）
  @min_armature_current_a 100.0
  # 工坊微格电枢默认质量（g，铜/合金微格标定）
  @default_armature_mass_g 500
  # 有效并行加速导轨长度上限（m）
  @workshop_dc_max_rail_length_m 2.5
  @workshop_dc_max_speed_mps 75.0
  @workshop_dc_efficiency 0.55
  # 电源侧最小并行导轨延伸微格数（2 微格 = 0.25 m）
  @min_back_rail_micros 2
  # 单侧导轨跟踪步数上限，避免异常环路无界递归
  @max_rail_walk_steps 64

  @doc "工坊直流轨道炮的速度上限（m/s）。"
  def workshop_dc_max_speed_mps, do: @workshop_dc_max_speed_mps

  @doc "工坊直流轨道炮的动能转换效率。"
  def workshop_dc_efficiency, do: @workshop_dc_efficiency

  @doc "工坊直流轨道炮的有效轨长上限（m）。"
  def workshop_dc_max_rail_length_m, do: @workshop_dc_max_rail_length_m

  @doc "增强型体素磁轨等效电感梯度 L'_eff（H/m）。"
  @spec rail_inductance_h_per_m() :: float()
  def rail_inductance_h_per_m, do: @rail_inductance_h_per_m

  @doc "电磁加速转换效率 η_em。"
  @spec em_efficiency() :: float()
  def em_efficiency, do: @em_efficiency

  @doc "电磁弹丸安全速度上限（m/s）。"
  @spec max_speed_mps() :: float()
  def max_speed_mps, do: @max_speed_mps

  @doc "工坊轨道炮最小出膛速度门槛（m/s）。"
  @spec min_launch_speed_mps() :: float()
  def min_launch_speed_mps, do: @min_launch_speed_mps

  @doc "工坊轨道炮最小电枢横向电流门槛（A）。"
  @spec min_armature_current_a() :: float()
  def min_armature_current_a, do: @min_armature_current_a

  @doc "工坊微格电枢默认质量（g）。"
  @spec default_armature_mass_g() :: pos_integer()
  def default_armature_mass_g, do: @default_armature_mass_g

  @doc """
  电磁轨道加速纯物理计算（唯一事实源）。

  输入：
  - `mass_g`：弹丸质量（g，正数）；
  - `v0_mps`：初速度（m/s，非负）；
  - `current_a`：电枢电流（A，正数）；
  - `rail_length_m`：有效加速导轨长度（m，正数）；
  - `available_energy_j`：可用电能上限（J 或 `:infinity`）。

  公式：`E_want = 0.5 * L'_eff * I^2 * L_rail`，受 `available_energy_j * η_em` 与速度上限 `@max_speed_mps`
  对应动能差双重截断；换算为整数 mJ 后严格保证 `total_cost_mj == added_kinetic_mj + arc_loss_mj`，并按实际
  入账整数动能重算 `v_final_mps`。
  """
  @spec accelerate(number(), number(), number(), number(), number() | :infinity) :: %{
          v_final_mps: float(),
          added_kinetic_mj: non_neg_integer(),
          total_cost_mj: non_neg_integer(),
          arc_loss_mj: non_neg_integer()
        }
  def accelerate(mass_g, v0_mps, current_a, rail_length_m, available_energy_j \\ :infinity)

  def accelerate(mass_g, v0_mps, current_a, rail_length_m, available_energy_j) do
    accelerate(
      mass_g,
      v0_mps,
      current_a,
      rail_length_m,
      available_energy_j,
      @max_speed_mps,
      @em_efficiency
    )
  end

  defp accelerate(
         mass_g,
         v0_mps,
         current_a,
         rail_length_m,
         available_energy_j,
         max_speed,
         efficiency
       )
       when is_number(mass_g) and mass_g > 0 and is_number(v0_mps) and v0_mps >= 0 and
              is_number(current_a) and current_a > 0 and is_number(rail_length_m) and
              rail_length_m > 0 do
    v0 = v0_mps * 1.0

    avail_ok? =
      available_energy_j == :infinity or
        (is_number(available_energy_j) and available_energy_j > 0.0)

    if v0 >= max_speed or not avail_ok? do
      %{v_final_mps: v0, added_kinetic_mj: 0, total_cost_mj: 0, arc_loss_mj: 0}
    else
      m_kg = mass_g / 1000.0
      e0_j = 0.5 * m_kg * v0 * v0
      e_max_j = 0.5 * m_kg * max_speed * max_speed
      e_cap_speed_j = max(e_max_j - e0_j, 0.0)
      e_want_j = 0.5 * @rail_inductance_h_per_m * current_a * current_a * rail_length_m

      e_cap_avail_j =
        case available_energy_j do
          :infinity -> e_want_j
          avail -> max(avail * efficiency, 0.0)
        end

      e_kin_add_j = min(e_want_j, min(e_cap_speed_j, e_cap_avail_j))
      raw_added_mj = max(round(e_kin_add_j * 1000.0), 0)
      raw_total_mj = max(round(raw_added_mj / efficiency), raw_added_mj)

      {added_kinetic_mj, total_cost_mj} =
        case available_energy_j do
          :infinity ->
            {raw_added_mj, raw_total_mj}

          avail ->
            avail_mj = max(floor(avail * 1000.0), 0)
            capped_total = min(raw_total_mj, avail_mj)
            capped_added = min(raw_added_mj, capped_total)
            {capped_added, capped_total}
        end

      arc_loss_mj = total_cost_mj - added_kinetic_mj
      e_final_j = e0_j + added_kinetic_mj / 1000.0
      v_final_mps = min(max_speed, :math.sqrt(2.0 * e_final_j / m_kg))

      %{
        v_final_mps: v_final_mps,
        added_kinetic_mj: added_kinetic_mj,
        total_cost_mj: total_cost_mj,
        arc_loss_mj: arc_loss_mj
      }
    end
  end

  defp accelerate(_mass_g, v0_mps, _current_a, _rail_length_m, _available_energy_j, _, _) do
    v0 = if is_number(v0_mps), do: max(v0_mps * 1.0, 0.0), else: 0.0
    %{v_final_mps: v0, added_kinetic_mj: 0, total_cost_mj: 0, arc_loss_mj: 0}
  end

  @doc """
  从直流电路求解结果 `plan` 中涌现检测满足 U 型轨道炮几何与电流门槛的独立导电微格发射记录。

  判定条件（缺一不可）：
  1. 候选电枢是独立导电微格（`granularity == 1`，非开关、非蓄能石、目录电导率 `> 0`）；
  2. 在某横向轴 `w_axis` 的 `-1` 与 `+1` 两个相对面均与实体导体接触，且横向穿过电枢的净电流 `I_arm >= 100 A`；
  3. 存在垂直于 `w_axis` 的导轨延伸轴 `d_axis` 及出膛方向 `dir_sign ∈ {-1, +1}`：
     - 电枢沿 `+dir_sign` 无阻挡导体（出膛口敞开）；
     - 两侧导轨沿 `-dir_sign`（电源侧）至少并行延伸 2 个微格（`>= 0.25 m`）；
     - 两侧导轨沿 `d_axis` 流动的轴向电流方向相反（标准 U 型回路，洛伦兹力指向 `+dir_sign`）；
  4. 按并行导轨总长（含电枢所在位，上限 2.5 m）与默认质量 `500 g` 按弱电档加速，满足 `v_final_mps >= 40 m/s`。

  返回按电枢行键确定性排序的发射记录列表；同一连通电源组内多门轨道炮共享剩余蓄能石余额、互不透支。
  """
  @spec detect_launches(map(), list(), map(), map()) :: [map()]
  def detect_launches(plan, _contacts, _damage, catalog) do
    solid_currents = Map.get(plan, :solid_currents, [])

    if solid_currents == [] do
      []
    else
      {adj, targets} = build_adjacency(solid_currents)
      networks = Map.get(plan, :solid_networks)
      sources = Map.get(plan, :sources, %{})

      # 记录每块参与供电的蓄能石当前剩余可用储能（J），多电枢共享时按确定序递减，防止透支。
      battery_pool =
        for {key, view} <- sources,
            Circuit.battery?(catalog.materials[view.target.material]),
            view.stored_j > 0.0,
            into: %{},
            do: {key, %{target: view.target, stored_j: view.stored_j}}

      # 候选电枢按行键序排列，保证并发多炮结算次序完全确定（AGENTS §2.2）。
      candidates =
        targets
        |> Enum.filter(fn {_key, target} -> armature_eligible?(target, catalog) end)
        |> Enum.sort_by(fn {_key, target} -> Damage.key(target) end)

      {launches, _pool} =
        Enum.reduce(candidates, {[], battery_pool}, fn {ak, armature}, {acc, pool} ->
          case detect_for_armature(ak, armature, adj, catalog, networks, pool) do
            nil ->
              {acc, pool}

            {launch, next_pool} ->
              {[launch | acc], next_pool}
          end
        end)

      Enum.reverse(launches)
    end
  end

  # 构建双向实体导体邻接表：key => %{{axis, face_sign} => [%{key, target, out_i}]}，out_i 为从 key 经该面流出的带号电流。
  defp build_adjacency(solid_currents) do
    Enum.reduce(solid_currents, {%{}, %{}}, fn edge, {adj, targets} ->
      %{a: a, b: b, a_key: ak, b_key: bk, axis: axis, side: side, current_a: i} = edge

      adj =
        adj
        |> put_face_edge(ak, {axis, side}, %{key: bk, target: b, out_i: i})
        |> put_face_edge(bk, {axis, -side}, %{key: ak, target: a, out_i: -i})

      targets = targets |> Map.put_new(ak, a) |> Map.put_new(bk, b)
      {adj, targets}
    end)
  end

  defp put_face_edge(adj, key, face, entry) do
    Map.update(adj, key, %{face => [entry]}, fn faces ->
      Map.update(faces, face, [entry], &[entry | &1])
    end)
  end

  defp armature_eligible?(%{granularity: 1, material: mat_id}, catalog) do
    case Map.get(catalog.materials, mat_id) do
      nil ->
        false

      m ->
        Map.get(m, "electrical_conductivity", 0.0) > 0.0 and
          not Map.get(m, "circuit_switch", false) and
          not Circuit.battery?(m)
    end
  end

  defp armature_eligible?(_target, _catalog), do: false

  defp detect_for_armature(ak, armature, adj, catalog, networks, pool) do
    faces = Map.get(adj, ak, %{})

    # 在 3 条坐标轴上寻找满足相对面接触与电流门槛的最佳 U 型回路配置。
    best =
      for w_axis <- 0..2,
          neg_edges = Map.get(faces, {w_axis, -1}, []),
          pos_edges = Map.get(faces, {w_axis, 1}, []),
          neg_edges != [] and pos_edges != [],
          i_neg_out = Enum.reduce(neg_edges, 0.0, &(&1.out_i + &2)),
          i_pos_out = Enum.reduce(pos_edges, 0.0, &(&1.out_i + &2)),
          # 电流必须一进一出（异号），避免把并联分流节点误判为横向电枢。
          i_neg_out * i_pos_out < 0.0,
          i_arm = min(abs(i_neg_out), abs(i_pos_out)),
          i_arm >= @min_armature_current_a,
          d_axis <- 0..2,
          d_axis != w_axis,
          dir_sign <- [-1, 1],
          # 出膛口（+dir_sign）不能有阻挡导体接触电枢。
          Map.get(faces, {d_axis, dir_sign}, []) == [],
          r_neg = primary_edge(neg_edges),
          r_pos = primary_edge(pos_edges),
          rail_info =
            evaluate_u_rails(ak, armature, r_neg, r_pos, d_axis, dir_sign, i_arm, adj, catalog),
          rail_info != nil do
        %{
          w_axis: w_axis,
          d_axis: d_axis,
          dir_sign: dir_sign,
          i_arm: i_arm,
          rail_length_m: rail_info.rail_length_m
        }
      end
      |> Enum.max_by(&(&1.i_arm * &1.i_arm * &1.rail_length_m), fn -> nil end)

    case best do
      nil ->
        nil

      cfg ->
        battery_keys = connected_battery_keys(ak, adj, networks, pool)
        avail_j = Enum.reduce(battery_keys, 0.0, fn bk, sum -> sum + pool[bk].stored_j end)

        if avail_j <= 0.0 do
          nil
        else
          em =
            accelerate(
              @default_armature_mass_g,
              0.0,
              cfg.i_arm,
              cfg.rail_length_m,
              avail_j,
              @workshop_dc_max_speed_mps,
              @workshop_dc_efficiency
            )

          if em.v_final_mps >= @min_launch_speed_mps and em.total_cost_mj > 0 do
            cost_j = em.total_cost_mj / 1000.0
            {allocations, next_pool} = allocate_battery_cost(battery_keys, pool, cost_j)

            launch = %{
              armature: armature,
              origin: micro_center(armature.micro),
              direction: unit_axis_vector(cfg.d_axis, cfg.dir_sign),
              speed_mps: em.v_final_mps,
              mass_g: @default_armature_mass_g,
              kinetic_mj: em.added_kinetic_mj,
              total_cost_mj: em.total_cost_mj,
              arc_loss_mj: em.arc_loss_mj,
              current_a: cfg.i_arm,
              rail_length_m: cfg.rail_length_m,
              sources: allocations
            }

            {launch, next_pool}
          else
            nil
          end
        end
    end
  end

  defp primary_edge(edges), do: Enum.max_by(edges, &abs(&1.out_i))

  # 评估两条导轨是否构成电源在 -dir_sign 侧、反向电流的 U 型轨道炮回路，并返回有效并行导轨总长。
  defp evaluate_u_rails(ak, armature, r_neg, r_pos, d_axis, dir_sign, i_arm, adj, catalog) do
    arm_d = elem(armature.micro, d_axis)
    back_sign = -dir_sign

    {back_neg_micros, i_neg_d} =
      walk_back_rail(
        r_neg.key,
        r_neg.target,
        d_axis,
        back_sign,
        arm_d,
        ak,
        r_pos.key,
        adj,
        catalog
      )

    {back_pos_micros, i_pos_d} =
      walk_back_rail(
        r_pos.key,
        r_pos.target,
        d_axis,
        back_sign,
        arm_d,
        ak,
        r_neg.key,
        adj,
        catalog
      )

    min_axial = max(@min_armature_current_a * 0.5, i_arm * 0.5)

    # 两侧导轨均须沿电源侧并行延伸 >= 2 微格，且沿导轨轴电流方向相反（洛伦兹力朝 +dir_sign）。
    if back_neg_micros >= @min_back_rail_micros and back_pos_micros >= @min_back_rail_micros and
         i_neg_d * i_pos_d < 0.0 and min(abs(i_neg_d), abs(i_pos_d)) >= min_axial do
      front_neg_micros =
        walk_front_rail(
          r_neg.key,
          r_neg.target,
          d_axis,
          dir_sign,
          arm_d,
          ak,
          r_pos.key,
          adj,
          catalog
        )

      front_pos_micros =
        walk_front_rail(
          r_pos.key,
          r_pos.target,
          d_axis,
          dir_sign,
          arm_d,
          ak,
          r_neg.key,
          adj,
          catalog
        )

      parallel_micros =
        1 + min(back_neg_micros, back_pos_micros) + min(front_neg_micros, front_pos_micros)

      rail_length_m = min(parallel_micros * @micro_m, @workshop_dc_max_rail_length_m)
      %{rail_length_m: rail_length_m}
    else
      nil
    end
  end

  # 沿电源侧（back_sign = -dir_sign）追踪单侧导轨，统计延伸微格数与沿 +dir_sign 方向的轴向电流。
  defp walk_back_rail(
         start_key,
         start_target,
         d_axis,
         back_sign,
         arm_d,
         ak,
         other_key,
         adj,
         catalog
       ) do
    own = own_span_beyond(start_target, d_axis, back_sign, arm_d)

    # 沿 back_sign 面流出的电流记作 out_i，因此沿 +dir_sign（朝向炮口）的轴向电流为 -out_i。
    start_back_edges =
      adj
      |> Map.get(start_key, %{})
      |> Map.get({d_axis, back_sign}, [])
      |> Enum.reject(&(&1.key in [ak, other_key]))

    axial_i = -Enum.reduce(start_back_edges, 0.0, &(&1.out_i + &2))

    extra =
      walk_rail_steps(
        start_key,
        d_axis,
        back_sign,
        MapSet.new([ak, other_key, start_key]),
        adj,
        catalog,
        0,
        @max_rail_walk_steps
      )

    {own + extra, axial_i}
  end

  # 沿出膛口前侧（dir_sign）追踪并行炮管延长段（可选），允许把弹丸装填在导轨中段以利用全长导轨加速。
  defp walk_front_rail(
         start_key,
         start_target,
         d_axis,
         dir_sign,
         arm_d,
         ak,
         other_key,
         adj,
         catalog
       ) do
    own = own_span_beyond(start_target, d_axis, dir_sign, arm_d)

    extra =
      walk_rail_steps(
        start_key,
        d_axis,
        dir_sign,
        MapSet.new([ak, other_key, start_key]),
        adj,
        catalog,
        0,
        @max_rail_walk_steps
      )

    own + extra
  end

  defp walk_rail_steps(_curr, _d_axis, _step_sign, _visited, _adj, _catalog, acc, 0), do: acc

  defp walk_rail_steps(curr, d_axis, step_sign, visited, adj, catalog, acc, left) do
    next_candidates =
      adj
      |> Map.get(curr, %{})
      |> Map.get({d_axis, step_sign}, [])
      |> Enum.reject(fn e ->
        MapSet.member?(visited, e.key) or Circuit.battery?(catalog.materials[e.target.material])
      end)

    case next_candidates do
      [] ->
        acc

      list ->
        chosen = Enum.max_by(list, &abs(&1.out_i))
        step_micros = conductor_span(chosen.target)

        walk_rail_steps(
          chosen.key,
          d_axis,
          step_sign,
          MapSet.put(visited, chosen.key),
          adj,
          catalog,
          acc + step_micros,
          left - 1
        )
    end
  end

  defp conductor_span(%{granularity: 0}), do: @micro
  defp conductor_span(_), do: 1

  defp own_span_beyond(target, d_axis, step_sign, arm_d) do
    lo = elem(target.micro, d_axis)
    hi = lo + conductor_span(target) - 1
    if step_sign < 0, do: max(0, arm_d - lo), else: max(0, hi - arm_d)
  end

  # 找到与电枢处于同一连通电路网络的全部有余量蓄能石键（按键序排序，保证分摊确定性）。
  defp connected_battery_keys(ak, adj, networks, pool) when is_map(networks) do
    case Map.get(networks, ak) do
      nil ->
        connected_battery_keys_bfs(ak, adj, pool)

      net_id ->
        pool
        |> Map.keys()
        |> Enum.filter(&(Map.get(networks, &1) == net_id and pool[&1].stored_j > 0.0))
        |> Enum.sort()
    end
  end

  defp connected_battery_keys(ak, adj, _networks, pool),
    do: connected_battery_keys_bfs(ak, adj, pool)

  defp connected_battery_keys_bfs(ak, adj, pool) do
    reached = bfs_solid_component([ak], MapSet.new([ak]), adj)

    found =
      pool
      |> Map.keys()
      |> Enum.filter(&(MapSet.member?(reached, &1) and pool[&1].stored_j > 0.0))
      |> Enum.sort()

    if found != [] do
      found
    else
      # 若蓄能石经附件导线接入且调用方未传 solid_networks，兜底取当前求解网络里全部有余量蓄能石。
      pool |> Map.keys() |> Enum.filter(&(pool[&1].stored_j > 0.0)) |> Enum.sort()
    end
  end

  defp bfs_solid_component([], visited, _adj), do: visited

  defp bfs_solid_component([curr | rest], visited, adj) do
    neighbors =
      for {_face, edges} <- Map.get(adj, curr, %{}),
          %{key: nk} <- edges,
          not MapSet.member?(visited, nk),
          uniq: true,
          do: nk

    next_visited = Enum.into(neighbors, visited)
    bfs_solid_component(rest ++ neighbors, next_visited, adj)
  end

  # 按各蓄能石当前剩余储能占比扣减本次发射消耗（J），末格补齐浮点尾差以保证总额精确。
  defp allocate_battery_cost(battery_keys, pool, cost_j) do
    total_avail = Enum.reduce(battery_keys, 0.0, fn bk, sum -> sum + pool[bk].stored_j end)

    {allocs, next_pool, _rem} =
      battery_keys
      |> Enum.with_index(1)
      |> Enum.reduce({[], pool, cost_j}, fn {bk, idx}, {acc, p, remaining} ->
        avail = p[bk].stored_j

        take =
          if idx == length(battery_keys) do
            min(avail, max(remaining, 0.0))
          else
            min(avail, max(cost_j * (avail / total_avail), 0.0))
          end

        left = max(avail - take, 0.0)
        next_p = put_in(p[bk].stored_j, left)

        entry = %{
          key: bk,
          damage_key: Damage.key(p[bk].target),
          target: p[bk].target,
          deducted_j: take,
          stored_j: left
        }

        {[entry | acc], next_p, max(remaining - take, 0.0)}
      end)

    {Enum.reverse(allocs), next_pool}
  end

  defp micro_center({mx, my, mz}),
    do: {(mx + 0.5) * @micro_m, (my + 0.5) * @micro_m, (mz + 0.5) * @micro_m}

  defp unit_axis_vector(axis, sign), do: put_elem({0.0, 0.0, 0.0}, axis, sign * 1.0)
end
