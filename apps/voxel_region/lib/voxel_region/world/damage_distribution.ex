defmodule VoxelRegion.World.DamageDistribution do
  @moduledoc """
  Phase 3 跨尺度统一局部格破坏分配内核（宏格 `granularity: 0`、普通结构微格 `granularity: 1`、Fine64 Solid 活砖 `granularity: 1`）。

  - **爆破应力场** `blast_stress/3`：能量守恒径向 `p = 4, κ = 35` 球体积分（按实际可用机械断裂能量 `E_mech` 对应的 Hopkinson–Cranz 断裂半径
    `R_frac = min(R_air, 5 m · (E_mech / 1 MJ)^(1/3))` 及 `200 J/HP` 闭合），令同材质 `1 m` 宏格、`1/8 m` 微格与 `1/64 m` Fine64 Solid 墙体呈现严格尺度不变的弹坑半径；
  - **工具作用球** `tool_sphere_damage/5`：采用无量纲剩余挥击份额 `f_left ∈ [0, 1]`，逐格校验各自 `Damage.amount(m_i, tool, 0)`，
    单次总扣血上限为 `min(d_hit, 作用球内受击格总剩余血量)`（不向作用球外结转），并彻底杜绝“软木跳板秒切高防黑曜石”的防御穿透漏洞。
  """
  alias VoxelRegion.{Access, Damage, Prefab, Protection, Spatial}
  alias VoxelRegion.World.{Canonical, Edits, Fine}

  @micro Spatial.micro_resolution()
  @j_per_hp 200.0
  @blast_p 4
  @blast_kappa 35.0
  @default_tool_radius_m 0.25
  @max_tool_micros 64

  @doc "爆破径向体积应力场 `S(d)`（单位 `HP / m³`），满足 `∫_0^R S(r)·4πr² dr ≡ E_j / 200`。"
  @spec blast_stress(number(), number(), number()) :: float()
  def blast_stress(distance_m, radius_m, energy_j)
      when is_number(distance_m) and is_number(radius_m) and radius_m > 0 and is_number(energy_j) and energy_j > 0 do
    if distance_m >= radius_m do
      0.0
    else
      u = max(0.0, 1.0 - distance_m / radius_m)
      sphere_vol = 4.0 / 3.0 * :math.pi() * radius_m * radius_m * radius_m
      energy_j / (@j_per_hp * sphere_vol) * @blast_kappa * :math.pow(u, @blast_p)
    end
  end

  def blast_stress(_, _, _), do: 0.0

  @doc "按材料响应倍率、防御与格体积计算单格受爆破损伤（`HP`）。"
  @spec blast_cell_damage(map(), number(), number(), number(), number(), String.t()) :: float()
  def blast_cell_damage(material, distance_m, radius_m, energy_j, volume_m3, action \\ "damage") do
    s = blast_stress(distance_m, radius_m, energy_j)

    if s <= 0.0 or volume_m3 <= 0.0 do
      0.0
    else
      mult = best_multiplier(material, action)
      eff = max(0.0, s * mult - material["defense"] * 1.0)
      eff * volume_m3
    end
  end

  @doc """
  对爆破球 `(center_m, radius_m, energy_j)` 内所有受击实占格计算跨尺度局部破坏差集：
  - 按宏格独立过 `Access.writable?` 与 `Edits.guard_damage`（受保护格跳过，不穿透也不全盘回滚）；
  - 混装微格/Fine64 宏格仅当最硬材质在最远角点仍达全毁才走整宏格批清，否则逐格独立结算。
  """
  def blast_targets(state, principal, {cx, cy, cz} = center_m, radius_m, energy_j, opts \\ []) do
    action = Keyword.get(opts, :action, "damage")
    x0 = floor(cx - radius_m)
    x1 = floor(cx + radius_m)
    y0 = floor(cy - radius_m)
    y1 = floor(cy + radius_m)
    z0 = floor(cz - radius_m)
    z1 = floor(cz + radius_m)
    r2 = radius_m * radius_m
    center_macro = {floor(cx), floor(cy), floor(cz)}

    initial = %{
      rows: [],
      dead_macros: [],
      dead_micros: [],
      dead_fine_bricks: [],
      energy_consumed_j: 0.0,
      state: state
    }

    res =
      for x <- x0..x1, y <- y0..y1, z <- z0..z1, reduce: initial do
        acc ->
          cell = {x, y, z}
          # 宏格包围盒到球心的最短距离平方初筛
          dx = clamp_dist(cx, x * 1.0, x + 1.0)
          dy = clamp_dist(cy, y * 1.0, y + 1.0)
          dz = clamp_dist(cz, z * 1.0, z + 1.0)

          if dx * dx + dy * dy + dz * dz > r2 or not Edits.valid_edit_coord?(cell) or
               not blast_cell_writable?(acc.state, principal, center_macro, cell) do
            acc
          else
            eval_blast_macro(acc, cell, center_m, radius_m, energy_j, action)
          end
      end

    %{res | energy_consumed_j: min(energy_j * 1.0, res.energy_consumed_j)}
  end

  defp eval_blast_macro(acc, {x, y, z} = cell, {cx, cy, cz} = center_m, radius_m, energy_j, action) do
    s = acc.state

    has_refined? = Map.has_key?(s.refined, cell)
    has_fine_solid? = Fine.solid_reserved?(s, cell)

    if has_refined? or has_fine_solid? do
      acc =
        if has_refined? do
          slots = Map.fetch!(s.refined, cell) |> VoxelRegion.RefinedSlots.to_map()
          eval_blast_refined_slots(acc, cell, slots, center_m, radius_m, energy_j, action, false)
        else
          acc
        end

      if has_fine_solid? do
        slots = Fine.solid_slots_at(s, cell)
        eval_blast_refined_slots(acc, cell, slots, center_m, radius_m, energy_j, action, true)
      else
        acc
      end
    else
        d_center = dist3({x + 0.5, y + 0.5, z + 0.5}, {cx, cy, cz})

        if d_center >= radius_m do
          acc
        else
          micro = {x * @micro, y * @micro, z * @micro}

          case Canonical.fetch_target_at(micro, s) do
            {:ok, %{granularity: 0} = hit, next_s} ->
              row = Canonical.property_state(next_s, hit)
              mat = Map.fetch!(next_s.properties.materials, row.material)
              vol = Canonical.finite_volume(next_s, hit)
              dmg = blast_cell_damage(mat, d_center, radius_m, energy_j, vol, action)

              if dmg <= 0.0 do
                %{acc | state: next_s}
              else
                hp = max(0.0, row.hp - dmg)
                applied = row.hp - hp
                spent_j = acc.energy_consumed_j + applied * @j_per_hp
                updated = %{row | hp: hp, seq: next_s.seq + 1, request_id: 0}

                if hp == 0.0 do
                  %{
                    acc
                    | state: next_s,
                      energy_consumed_j: spent_j,
                      rows: [%{updated | flags: 1} | acc.rows],
                      dead_macros: [cell | acc.dead_macros]
                  }
                else
                  %{acc | state: next_s, energy_consumed_j: spent_j, rows: [updated | acc.rows]}
                end
              end

            {:ok, _, next_s} ->
              %{acc | state: next_s}

            {:error, _, next_s} ->
              %{acc | state: next_s}
          end
        end
    end
  end

  defp eval_blast_refined_slots(acc, {x, y, z} = cell, slots, {cx, cy, cz}, radius_m, energy_j, action, fine?) do
    s = acc.state
    materials = s.properties.materials

    # 异质安全核心区整清判据：最远角点对格内最硬材质（最大 max_hp + defense）仍达全毁才跳过逐格距离计算。
    d_max = dist3({x + 0.5, y + 0.5, z + 0.5}, {cx, cy, cz}) + 0.8660254037844386

    batch_clear? =
      d_max < radius_m and
        Enum.all?(slots, fn {_slot, {mat_id, owner}} ->
          (fine? or Canonical.local_damage_owner?(s, owner)) and
            (
              mat = Map.fetch!(materials, mat_id)
              blast_cell_damage(mat, d_max, radius_m, energy_j, 1.0, action) >= mat["max_hp_per_macro"] * 1.0
            )
        end)

    Enum.reduce(Enum.sort(slots), acc, fn {slot, {mat_id, owner}}, inner ->
      if not fine? and not Canonical.local_damage_owner?(inner.state, owner) do
        inner
      else
        micro = Prefab.micro_coord(cell, slot)
        {mx, my, mz} = micro
        d = dist3({(mx + 0.5) / @micro, (my + 0.5) / @micro, (mz + 0.5) / @micro}, {cx, cy, cz})

        if not batch_clear? and d >= radius_m do
          inner
        else
          {target, mass_frac} = micro_target_for_slot(inner.state, micro, mat_id, owner, fine?)
          row = Canonical.property_state(inner.state, target)
          mat = Map.fetch!(materials, mat_id)
          vol = Damage.volume(1) * mass_frac
          dmg = if batch_clear?, do: row.hp, else: blast_cell_damage(mat, d, radius_m, energy_j, vol, action)

          if dmg <= 0.0 do
            inner
          else
            hp = max(0.0, row.hp - dmg)
            applied = row.hp - hp
            spent_j = inner.energy_consumed_j + applied * @j_per_hp
            updated = %{row | hp: hp, seq: inner.state.seq + 1, request_id: 0}

            cond do
              hp > 0.0 ->
                %{inner | energy_consumed_j: spent_j, rows: [updated | inner.rows]}

              fine? ->
                entry = %{micro: micro, owner: owner, material: mat_id, fine_brick: target.fine_brick}
                %{
                  inner
                  | energy_consumed_j: spent_j,
                    rows: [%{updated | flags: 1} | inner.rows],
                    dead_fine_bricks: [entry | inner.dead_fine_bricks]
                }

              true ->
                entry = %{micro: micro, owner: owner, material: mat_id}
                %{
                  inner
                  | energy_consumed_j: spent_j,
                    rows: [%{updated | flags: 1} | inner.rows],
                    dead_micros: [entry | inner.dead_micros]
                }
            end
          end
        end
      end
    end)
  end

  @doc """
  玩家工具命中 `granularity: 1` 结构微格或 Fine64 Solid 活砖时的无量纲比例预算分配（`f_left ∈ [0, 1]`）。
  - 命中点先单独核 `d_hit = Damage.amount(m_hit, tool, 0) > 0.0`，否则拒 `:ineffective_tool`；
  - 球内每格独立算 `d_i = Damage.amount(m_i, tool, 0)`，`d_i <= 0` 跳过零伤，彻底杜绝软木跳板穿透高防石材。
  """
  def tool_sphere_damage(state, principal, %{granularity: 1} = hit_target, tool) do
    hit_mat = Map.fetch!(state.properties.materials, hit_target.material)
    d_hit = Damage.amount(hit_mat, tool, 0)

    if d_hit <= 0.0 do
      {:error, :ineffective_tool}
    else
      radius_m = Map.get(tool, "voxel_radius_m", @default_tool_radius_m) * 1.0
      r_micro = max(0, ceil(radius_m * @micro))
      r2_m = radius_m * radius_m
      {hx, hy, hz} = hit_target.micro

      candidates =
        for dx <- -r_micro..r_micro,
            dy <- -r_micro..r_micro,
            dz <- -r_micro..r_micro,
            micro = {hx + dx, hy + dy, hz + dz},
            dist2_m = (dx * dx + dy * dy + dz * dz) / (@micro * @micro),
            dist2_m <= r2_m + 1.0e-9,
            reduce: [] do
          acc ->
            case resolve_local_micro(state, principal, micro) do
              nil -> acc
              info -> [{dist2_m, micro, info} | acc]
            end
        end
        |> Enum.sort_by(fn {d2, micro, _} -> {d2, micro} end)
        |> Enum.take(@max_tool_micros)

      {_, rows, dead_micros, dead_fine_bricks} =
        Enum.reduce_while(candidates, {1.0, [], [], []}, fn {_d2, micro, info}, {f_left, rows, dm, df} ->
          if f_left <= 1.0e-9 do
            {:halt, {0.0, rows, dm, df}}
          else
            mat = Map.fetch!(state.properties.materials, info.target.material)
            d_i = Damage.amount(mat, tool, 0)

            if d_i <= 0.0 do
              {:cont, {f_left, rows, dm, df}}
            else
              row = Canonical.property_state(state, info.target)
              applied = min(row.hp, d_i * f_left)
              next_f = max(0.0, f_left - applied / d_i)
              hp = max(0.0, row.hp - applied)
              updated = %{row | hp: hp, seq: state.seq + 1, request_id: 0}

              cond do
                hp > 1.0e-9 ->
                  {:cont, {next_f, [updated | rows], dm, df}}

                info.fine? ->
                  entry = %{micro: micro, owner: info.target.owner, material: info.target.material, fine_brick: info.target.fine_brick}
                  {:cont, {next_f, [%{updated | hp: 0.0, flags: 1} | rows], dm, [entry | df]}}

                true ->
                  entry = %{micro: micro, owner: info.target.owner, material: info.target.material}
                  {:cont, {next_f, [%{updated | hp: 0.0, flags: 1} | rows], [entry | dm], df}}
              end
            end
          end
        end)

      {:ok,
       %{
         rows: Enum.reverse(rows),
         dead_micros: Enum.reverse(dead_micros),
         dead_fine_bricks: Enum.reverse(dead_fine_bricks)
       }}
    end
  end

  defp resolve_local_micro(state, principal, micro) do
    {cell, slot} = Prefab.macro_slot(micro)

    if Edits.valid_edit_coord?(cell) and cell_writable?(state, principal, cell) do
      ref_hit =
        with {:ok, slots} <- Map.fetch(state.refined, cell),
             {:ok, {mat_id, owner}} <- VoxelRegion.RefinedSlots.fetch(slots, slot) do
          {:refined, mat_id, owner}
        else
          _ -> :none
        end

      case ref_hit do
        {:refined, mat_id, owner} ->
          if Canonical.local_damage_owner?(state, owner) do
            {target, _} = micro_target_for_slot(state, micro, mat_id, owner, false)
            %{target: target, fine?: false}
          end

        :none ->
          case Fine.solid_at(state, micro) do
            {:ok, mat_id, owner, brick_idx, mass_frac} ->
              {birth, _} = owner

              %{
                target: %{
                  micro: micro,
                  granularity: 1,
                  incarnation: birth,
                  owner: owner,
                  material: mat_id,
                  fine_brick: brick_idx,
                  mass_fraction: mass_frac
                },
                fine?: true
              }

            :error ->
              nil
          end
      end
    end
  end

  defp micro_target_for_slot(_state, micro, mat_id, {birth, _} = owner, false) do
    {%{micro: micro, granularity: 1, incarnation: birth, owner: owner, material: mat_id}, 1.0}
  end

  defp micro_target_for_slot(state, micro, mat_id, {birth, _} = owner, true) do
    case Fine.solid_at(state, micro) do
      {:ok, ^mat_id, ^owner, brick_idx, mass_frac} ->
        {%{
           micro: micro,
           granularity: 1,
           incarnation: birth,
           owner: owner,
           material: mat_id,
           fine_brick: brick_idx,
           mass_fraction: mass_frac
         }, mass_frac}

      _ ->
        {%{micro: micro, granularity: 1, incarnation: birth, owner: owner, material: mat_id, mass_fraction: 1.0}, 1.0}
    end
  end

  defp blast_cell_writable?(state, :system, center_macro, cell) do
    Protection.same_holder?(state.protection, center_macro, cell) and
      Edits.guard_damage(state, cell, :system) == :ok
  end

  defp blast_cell_writable?(state, principal, _center_macro, cell) do
    cell_writable?(state, principal, cell)
  end

  defp cell_writable?(state, principal, cell) do
    Access.writable?(principal, state.protection, [cell]) and Edits.guard_damage(state, cell, principal) == :ok
  end

  defp best_multiplier(material, action) do
    material["responses"]
    |> Enum.filter(fn r ->
      ra = r["action"]
      action == ra or String.starts_with?(action, ra <> ".") or String.starts_with?(ra, action <> ".")
    end)
    |> Enum.map(&(&1["multiplier"] * 1.0))
    |> Enum.max(fn -> 0.0 end)
  end

  defp clamp_dist(p, lo, hi) do
    cond do
      p < lo -> lo - p
      p > hi -> p - hi
      true -> 0.0
    end
  end

  defp dist3({x1, y1, z1}, {x2, y2, z2}) do
    dx = x1 - x2
    dy = y1 - y2
    dz = z1 - z2
    :math.sqrt(dx * dx + dy * dy + dz * dz)
  end
end
