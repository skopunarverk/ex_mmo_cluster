defmodule VoxelRegion.Vehicle.Grid do
  @moduledoc """
  全局系统功能：载具本地静态体素网格构造器与信任边界一次编译器。

  在本地轴对齐整数坐标系（+X 船头、+Y 向上、+Z 右舷，1 格 = 1 m）中构建载具几何，
  并一次性派生不可变的 `MmoContracts.Vehicle.Spec`：
  - 总质量与质心；
  - 封闭气囊内部空腔体积 `V_bag`（3D 泛洪）；
  - 双侧推进器挂载点与相对质心的力臂 `lever_arm`（供差动偏航力矩 `τ = Σ(-r_z · F_x)` 涌现计算）；
  - 宽敞可行走木质甲板范围 `deck_bounds` 与驾驶舵位 `helm_pos`（供乘员本地坐标系附着）；
  - 碰撞代理球列表。
  """

  alias MmoContracts.Vehicle.{Cell, CollisionSphere, Spec, Thruster}
  alias MmoContracts.VoxelMaterialCatalog

  # 现有真实材料 ID（来自 MmoContracts.VoxelMaterialCatalog / voxim_materials.json）
  @mat_stone 11
  @mat_coal_ore 15
  @mat_glowstone 23
  @mat_copper 24
  @mat_switch 41
  @mat_energy_stone 42
  @mat_glass 44
  @mat_timber_boards 49
  @mat_gilded_stone 51
  @mat_bamboo_culm 61
  @mat_silk_gauze 74
  @mat_lined_canopy_cloth 75
  @mat_red_lacquer_wood 76
  @mat_natural_oiled_wood 85

  @role_mass_kg %{
    keel: 13.0,
    hull: 8.5,
    railing: 4.0,
    ornament: 6.0,
    glass: 4.0,
    lantern: 3.0,
    helm: 8.0,
    furnace_wall: 20.0,
    fuel: 35.0,
    battery: 24.0,
    switch: 4.0,
    switch_port: 4.0,
    switch_starboard: 4.0,
    conductor: 4.5,
    thruster: 18.0,
    thruster_port: 18.0,
    thruster_starboard: 18.0,
    rigging: 3.5,
    envelope: 1.35,
    envelope_stripe: 1.45,
    fin: 2.0
  }

  @doc """
  构建并编译载人双桨版「青岚试验飞空艇」（`qinglan_airship_v2`）。

  结构亮点：
  - 宽敞可步行的木质吊舱甲板（`x = -4..4, z = -2..2`，中央留出通畅步行通道，前部为驾驶舵位 `helm_pos`）；
  - 中部煤炉（`coal_ore 15` + 耐热石炉壁）与司炉员站位；
  - 左右舷对称双支路推进短舱：左舷开关 41 (`switch_port`) → 左舷推进器 (`z = -3`)，右舷开关 41 (`switch_starboard`) → 右舷推进器 (`z = +3`)，
    两支路共享 6 格串联蓄能石（`energy_stone 42`）总线，由 `DCNetwork.solve/1` 同步求解差动电流与真实偏航力矩；
  - 顶部空心流线型气囊（~276 m³ 封闭空腔）。
  """
  @spec qinglan_airship() :: {:ok, Spec.t()} | {:error, term()}
  def qinglan_airship do
    cells =
      []
      |> add_gondola()
      |> add_powertrain()
      |> add_rigging()
      |> add_envelope()
      |> dedup_cells()

    compile(%{
      id: "qinglan_airship_v2",
      name: "青岚载人双桨飞空艇",
      kind: :airship,
      cells: cells
    })
  end

  @doc "信任边界一次编译：校验材料与格点唯一性，派生质量、质心、空腔体积、推进器力臂与甲板包络。"
  @spec compile(map()) :: {:ok, Spec.t()} | {:error, term()}
  def compile(%{id: id, name: name, kind: kind, cells: raw_cells})
      when is_binary(id) and byte_size(id) > 0 and is_binary(name) and is_list(raw_cells) and
             raw_cells != [] do
    with :ok <- validate_cells(raw_cells) do
      cells =
        raw_cells
        |> Enum.map(fn %Cell{} = c ->
          mass = if c.mass_kg > 0.0, do: c.mass_kg * 1.0, else: Map.get(@role_mass_kg, c.role, 8.0)
          %{c | mass_kg: mass}
        end)
        |> Enum.sort_by(& &1.pos)

      bounds = compute_bounds(cells)
      {total_mass, com} = compute_mass_and_com(cells)
      {env_vol, env_surface} = compute_envelope_cavity(cells, bounds)
      {front_a, lat_a, vert_a} = compute_projected_areas(cells)
      spheres = derive_collision_spheres(cells, bounds)
      burner_pos = average_pos(cells, :fuel, {0.5, 1.5, 0.5})
      thrusters = derive_thrusters(cells, com)

      thruster_pos =
        case thrusters do
          [] -> {-4.5, 1.5, 0.5}
          list ->
            n = length(list)
            {sx, sy, sz} =
              Enum.reduce(list, {0.0, 0.0, 0.0}, fn %Thruster{pos: {x, y, z}}, {ax, ay, az} ->
                {ax + x, ay + y, az + z}
              end)
            {sx / n, sy / n, sz / n}
        end

      # 舵位位于船头舵盘后方 1.0 m，站在 y=1.0 甲板面中央
      helm_cell = average_pos(cells, :helm, {3.5, 1.5, 0.5})
      helm_pos = {elem(helm_cell, 0) - 1.1, 1.0, elem(helm_cell, 2)}

      # 吊舱甲板内部可行走范围（z=-1 格 [-1..0] 为左舷通道，z=0 格 [0..1] 为中轴，z=1 格 [1..2] 为右舷通道）
      deck_bounds = {{-2.5, -0.65}, {2.5, 1.65}}
      fuel_count = Enum.count(cells, &(&1.role == :fuel))
      battery_count = Enum.count(cells, &(&1.role == :battery))

      {:ok,
       %Spec{
         id: id,
         name: name,
         kind: kind,
         bounds: bounds,
         cells: cells,
         total_mass_kg: total_mass,
         center_of_mass: com,
         envelope_volume_m3: env_vol * 1.0,
         envelope_surface_m2: env_surface * 1.0,
         frontal_area_m2: front_a * 1.0,
         lateral_area_m2: lat_a * 1.0,
         vertical_area_m2: vert_a * 1.0,
         collision_spheres: spheres,
         burner_pos: burner_pos,
         thruster_pos: thruster_pos,
         thrusters: thrusters,
         helm_pos: helm_pos,
         deck_bounds: deck_bounds,
         deck_floor_y: 1.0,
         fuel_cell_count: fuel_count,
         battery_cell_count: battery_count
       }}
    end
  end

  def compile(_), do: {:error, :invalid_vehicle_grid}

  # ---------------------------------------------------------------------------
  # 青岚载人双桨飞空艇本地网格几何定义
  # ---------------------------------------------------------------------------

  defp add_gondola(acc) do
    # 宽敞木质甲板（y = 0，x = -4..4，z = -2..2）
    floor_cells =
      for x <- -4..4, z <- -2..2, abs(x) + abs(z) <= 5 do
        if z == 0 do
          cell({x, 0, z}, @mat_natural_oiled_wood, :keel)
        else
          cell({x, 0, z}, @mat_timber_boards, :hull)
        end
      end

    # 船舷朱漆雕栏（y = 1 外圈，船尾留宽敞甲板便于双桨短舱连接与乘员视野）
    rail_cells =
      for x <- -4..4, z <- -2..2, abs(x) + abs(z) == 5 or (abs(z) == 2 and x in -3..3) do
        cond do
          x == 4 and z == 0 -> cell({x, 1, z}, @mat_gilded_stone, :ornament)
          x == 3 and abs(z) == 1 -> cell({x, 1, z}, @mat_glass, :glass)
          x == 2 and abs(z) == 2 -> cell({x, 2, z}, @mat_glowstone, :lantern)
          x == -4 and z == 0 -> nil
          true -> cell({x, 1, z}, @mat_red_lacquer_wood, :railing)
        end
      end
      |> Enum.reject(&is_nil/1)

    # 船艏尖饰 + 驾驶舵台 + 玻璃挡风檐
    bow_cells = [
      cell({5, 1, 0}, @mat_gilded_stone, :ornament),
      cell({4, 2, 0}, @mat_glass, :glass),
      cell({3, 2, 0}, @mat_timber_boards, :hull),
      cell({3, 1, 0}, @mat_natural_oiled_wood, :helm)
    ]

    acc ++ floor_cells ++ rail_cells ++ bow_cells
  end

  defp add_powertrain(acc) do
    # 煤炉（放在甲板中前偏右一点不完全堵死过道？居中 x=0, z=0，左右 z=-1/+1 留出宽敞双侧走廊！）
    furnace = [
      cell({0, 1, 0}, @mat_coal_ore, :fuel),
      cell({1, 1, 0}, @mat_stone, :furnace_wall),
      cell({-1, 1, 0}, @mat_stone, :furnace_wall),
      cell({0, 2, 0}, @mat_stone, :furnace_wall)
    ]

    # 6 格串联蓄能石（位于船尾两侧护栏旁，不挡中央甲板通道）
    # 左舷支路（z = -2..-3）：开关 41 (port) → 铜母线 → 左舷外伸短舱推进器 (-4, 1, -3)
    # 右舷支路（z = +2..+3）：开关 41 (starboard) → 铜母线 → 右舷外伸短舱推进器 (-4, 1, +3)
    electric = [
      cell({-2, 1, -2}, @mat_energy_stone, :battery),
      cell({-2, 1, 2}, @mat_energy_stone, :battery),
      cell({-3, 1, -2}, @mat_energy_stone, :battery),
      cell({-3, 1, 2}, @mat_energy_stone, :battery),
      cell({-2, 2, -2}, @mat_energy_stone, :battery),
      cell({-2, 2, 2}, @mat_energy_stone, :battery),
      # 左舷独立开关 41 + 铜母线 + 外伸推进短舱
      cell({-3, 1, -1}, @mat_switch, :switch_port),
      cell({-4, 1, -2}, @mat_copper, :conductor),
      cell({-4, 1, -3}, @mat_copper, :thruster_port),
      # 右舷独立开关 41 + 铜母线 + 外伸推进短舱
      cell({-3, 1, 1}, @mat_switch, :switch_starboard),
      cell({-4, 1, 2}, @mat_copper, :conductor),
      cell({-4, 1, 3}, @mat_copper, :thruster_starboard)
    ]

    acc ++ furnace ++ electric
  end

  defp add_rigging(acc) do
    posts =
      for x <- [-3, 2], z <- [-2, 2], y <- 2..4 do
        cell({x, y, z}, @mat_bamboo_culm, :rigging)
      end

    acc ++ posts
  end

  defp add_envelope(acc) do
    {cx, cy, cz} = {0.0, 7.6, 0.0}
    {rx, ry, rz} = {8.6, 3.8, 4.0}

    inside? = fn x, y, z ->
      dx = (x - cx) / rx
      dy = (y - cy) / ry
      dz = (z - cz) / rz
      dx * dx + dy * dy + dz * dz <= 1.0
    end

    envelope_set =
      for x <- -9..9, y <- 4..12, z <- -4..4, inside?.(x, y, z), into: MapSet.new(), do: {x, y, z}

    shell_cells =
      for {x, y, z} = p <- MapSet.to_list(envelope_set),
          Enum.any?(neighbors6(p), &(not MapSet.member?(envelope_set, &1))) do
        cond do
          x == 0 and y == 4 and z == 0 ->
            nil

          y == 8 or rem(abs(x), 4) == 0 ->
            cell(p, @mat_silk_gauze, :envelope_stripe)

          true ->
            cell(p, @mat_lined_canopy_cloth, :envelope)
        end
      end
      |> Enum.reject(&is_nil/1)

    fins =
      (for x <- -9..-7, y <- 9..11, not MapSet.member?(envelope_set, {x, y, 0}) do
         cell({x, y, 0}, @mat_red_lacquer_wood, :fin)
       end) ++
        (for x <- -9..-7, z <- [-4, 4], not MapSet.member?(envelope_set, {x, 8, z}) do
           cell({x, 8, z}, @mat_red_lacquer_wood, :fin)
         end)

    acc ++ shell_cells ++ fins
  end

  defp cell(pos, mat, role), do: %Cell{pos: pos, material: mat, role: role}

  defp dedup_cells(cells) do
    cells
    |> Enum.reduce(%{}, fn %Cell{pos: p} = c, map -> Map.put(map, p, c) end)
    |> Map.values()
  end

  # ---------------------------------------------------------------------------
  # 编译与派生计算
  # ---------------------------------------------------------------------------

  defp validate_cells(cells) do
    positions = Enum.map(cells, & &1.pos)

    cond do
      length(positions) != length(Enum.uniq(positions)) ->
        {:error, :duplicate_cell_position}

      not Enum.all?(cells, fn %Cell{material: m} -> m > 0 and VoxelMaterialCatalog.valid_id?(m) end) ->
        {:error, :invalid_material_id}

      true ->
        :ok
    end
  end

  defp compute_bounds(cells) do
    xs = Enum.map(cells, fn %Cell{pos: {x, _, _}} -> x end)
    ys = Enum.map(cells, fn %Cell{pos: {_, y, _}} -> y end)
    zs = Enum.map(cells, fn %Cell{pos: {_, _, z}} -> z end)
    {{Enum.min(xs), Enum.min(ys), Enum.min(zs)}, {Enum.max(xs), Enum.max(ys), Enum.max(zs)}}
  end

  defp compute_mass_and_com(cells) do
    {mass, sx, sy, sz} =
      Enum.reduce(cells, {0.0, 0.0, 0.0, 0.0}, fn %Cell{pos: {x, y, z}, mass_kg: m},
                                                  {tm, ax, ay, az} ->
        {tm + m, ax + (x + 0.5) * m, ay + (y + 0.5) * m, az + (z + 0.5) * m}
      end)

    {mass, {sx / mass, sy / mass, sz / mass}}
  end

  defp derive_thrusters(cells, {cx, cy, cz}) do
    cells
    |> Enum.filter(&(&1.role in [:thruster_port, :thruster_starboard, :thruster]))
    |> Enum.map(fn %Cell{pos: {x, y, z}, role: role} ->
      id =
        case role do
          :thruster_port -> :port
          :thruster_starboard -> :starboard
          :thruster -> :center
        end

      pos = {x + 0.5, y + 0.5, z + 0.5}
      lever = {elem(pos, 0) - cx, elem(pos, 1) - cy, elem(pos, 2) - cz}
      %Thruster{id: id, pos: pos, lever_arm: lever}
    end)
    |> Enum.sort_by(& &1.id)
  end

  defp compute_envelope_cavity(cells, _bounds) do
    env_cells = Enum.filter(cells, &(&1.role in [:envelope, :envelope_stripe]))

    if env_cells == [] do
      {0, 0}
    else
      occ = MapSet.new(env_cells, & &1.pos)
      xs = Enum.map(env_cells, fn %Cell{pos: {x, _, _}} -> x end)
      ys = Enum.map(env_cells, fn %Cell{pos: {_, y, _}} -> y end)
      zs = Enum.map(env_cells, fn %Cell{pos: {_, _, z}} -> z end)
      {x0, x1} = {Enum.min(xs) - 1, Enum.max(xs) + 1}
      {y0, y1} = {Enum.min(ys), Enum.max(ys) + 1}
      {z0, z1} = {Enum.min(zs) - 1, Enum.max(zs) + 1}

      throat_sealed =
        for x <- Enum.min(xs)..Enum.max(xs),
            z <- Enum.min(zs)..Enum.max(zs),
            not MapSet.member?(occ, {x, y0, z}),
            Enum.any?(
              [{-1, 0}, {1, 0}, {0, -1}, {0, 1}],
              fn {dx, dz} -> MapSet.member?(occ, {x + dx, y0, z + dz}) end
            ),
            into: occ do
          {x, y0, z}
        end

      start = {x0, y1, z0}
      outside = bfs_outside([start], MapSet.new([start]), throat_sealed, {x0, x1, y0, y1, z0, z1})

      interior_count =
        for x <- (x0 + 1)..(x1 - 1),
            y <- y0..(y1 - 1),
            z <- (z0 + 1)..(z1 - 1),
            p = {x, y, z},
            not MapSet.member?(throat_sealed, p),
            not MapSet.member?(outside, p),
            reduce: 0 do
          n -> n + 1
        end

      surface_m2 =
        Enum.reduce(env_cells, 0, fn %Cell{pos: p}, acc ->
          acc + Enum.count(neighbors6(p), &MapSet.member?(outside, &1))
        end)

      {interior_count, max(surface_m2, length(env_cells))}
    end
  end

  defp bfs_outside([], seen, _solid, _box), do: seen

  defp bfs_outside([p | rest], seen, solid, {x0, x1, y0, y1, z0, z1} = box) do
    {next_queue, next_seen} =
      Enum.reduce(neighbors6(p), {rest, seen}, fn {nx, ny, nz} = np, {q, s} ->
        in_box? = nx >= x0 and nx <= x1 and ny >= y0 and ny <= y1 and nz >= z0 and nz <= z1

        if in_box? and not MapSet.member?(s, np) and not MapSet.member?(solid, np) do
          {[np | q], MapSet.put(s, np)}
        else
          {q, s}
        end
      end)

    bfs_outside(next_queue, next_seen, solid, box)
  end

  defp compute_projected_areas(cells) do
    front = cells |> Enum.map(fn %Cell{pos: {_, y, z}} -> {y, z} end) |> Enum.uniq() |> length()
    lateral = cells |> Enum.map(fn %Cell{pos: {x, y, _}} -> {x, y} end) |> Enum.uniq() |> length()
    vertical = cells |> Enum.map(fn %Cell{pos: {x, _, z}} -> {x, z} end) |> Enum.uniq() |> length()
    {front, lateral, vertical}
  end

  defp derive_collision_spheres(cells, {{x0, y0, _z0}, {x1, y1, _z1}}) do
    mid_y = (y0 + y1) / 2.0
    gondola = Enum.filter(cells, fn %Cell{pos: {_, y, _}} -> y < mid_y end)
    upper = Enum.filter(cells, fn %Cell{pos: {_, y, _}} -> y >= mid_y end)

    spheres_for_band(gondola, :gondola, 2.2) ++
      spheres_for_band(upper, :envelope, max(2.8, (x1 - x0) / 5.5))
  end

  defp spheres_for_band([], _zone, _radius), do: []

  defp spheres_for_band(band_cells, zone, radius) do
    xs = Enum.map(band_cells, fn %Cell{pos: {x, _, _}} -> x end)
    {min_x, max_x} = {Enum.min(xs), Enum.max(xs)}
    span = max(max_x - min_x, 1)
    count = max(2, min(4, ceil(span / (radius * 1.4))))

    for i <- 0..(count - 1) do
      lo = min_x + span * i / count
      hi = min_x + span * (i + 1) / count

      bucket =
        Enum.filter(band_cells, fn %Cell{pos: {x, _, _}} ->
          x >= lo and (i == count - 1 or x < hi)
        end)

      bucket = if bucket == [], do: band_cells, else: bucket
      n = length(bucket)

      {sx, sy, sz} =
        Enum.reduce(bucket, {0.0, 0.0, 0.0}, fn %Cell{pos: {x, y, z}}, {ax, ay, az} ->
          {ax + x + 0.5, ay + y + 0.5, az + z + 0.5}
        end)

      %CollisionSphere{center: {sx / n, sy / n, sz / n}, radius_m: radius, zone: zone}
    end
  end

  defp average_pos(cells, role, fallback) do
    matched = Enum.filter(cells, &(&1.role == role))

    case matched do
      [] ->
        fallback

      list ->
        n = length(list)

        {sx, sy, sz} =
          Enum.reduce(list, {0.0, 0.0, 0.0}, fn %Cell{pos: {x, y, z}}, {ax, ay, az} ->
            {ax + x + 0.5, ay + y + 0.5, az + z + 0.5}
          end)

        {sx / n, sy / n, sz / n}
    end
  end

  defp neighbors6({x, y, z}) do
    [{x - 1, y, z}, {x + 1, y, z}, {x, y - 1, z}, {x, y + 1, z}, {x, y, z - 1}, {x, y, z + 1}]
  end
end
