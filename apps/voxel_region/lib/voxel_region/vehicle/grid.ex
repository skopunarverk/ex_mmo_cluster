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
  alias VoxelRegion.Assembly
  alias VoxelRegion.Vehicle.ControlCompiler

  # 现有真实材料 ID（来自 MmoContracts.VoxelMaterialCatalog / voxim_materials.json）
  @mat_stone 11
  @mat_basalt 13
  @mat_marble 14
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

  @mat_anima_stone 91
  @rotors [:rotor_fl, :rotor_fr, :rotor_rl, :rotor_rr]
  @units [:repulsor_fl, :repulsor_fr, :repulsor_rl, :repulsor_rr]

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
    duct: 1.5,
    anima: 18.0,
    generator: 28.0,
    track_pod: 26.0,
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
      powertrain_summary: "Thermal Buoyancy + Dual DC Props",
      deck_bounds: {{-2.5, -0.65}, {2.5, 1.65}},
      max_pitch_rad: 0.35,
      max_roll_rad: 0.35,
      cells: cells
    })
  end

  @doc "兼容旧蓝图调用，始终构造涵道四旋翼艇。"
  def arcane_skiff, do: quad_rotor_skiff()

  @doc "星穹涵道四旋翼艇。四个涵道围绕左右两列蓄能石，侧推器各有独立开关。"
  def quad_rotor_skiff do
    hull =
      for x <- -4..4, z <- -2..2, abs(x) + abs(z) <= 5 do
        cond do
          abs(z) == 2 and x in -3..2 -> cell({x, 0, z}, @mat_energy_stone, :battery)
          z == 0 -> cell({x, 0, z}, @mat_gilded_stone, :keel)
          true -> cell({x, 0, z}, @mat_timber_boards, :hull)
        end
      end

    ducts =
      for {id, x, z} <- [
            {:rotor_fl, 3, -5},
            {:rotor_fr, 3, 5},
            {:rotor_rl, -3, -5},
            {:rotor_rr, -3, 5}
          ] do
        # 四根桨臂连接轴心与涵道内壁，留出直径三米的桨盘。
        ring =
          for dx <- -2..2, dz <- -2..2, max(abs(dx), abs(dz)) == 2 do
            cell({x + dx, 0, z + dz}, @mat_copper, :duct)
          end

        arms =
          for {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}],
              do: cell({x + dx, 0, z + dz}, @mat_bamboo_culm, :rigging)

        [cell({x, 0, z}, @mat_copper, id) | ring ++ arms]
      end

    trim = [
      cell({3, 1, 0}, @mat_natural_oiled_wood, :helm),
      cell({4, 1, 0}, @mat_glass, :glass),
      cell({-2, 1, -2}, @mat_switch, :switch_port),
      cell({-2, 1, 2}, @mat_switch, :switch_starboard),
      cell({-3, 1, -2}, @mat_copper, :thruster_port),
      cell({-3, 1, 2}, @mat_copper, :thruster_starboard)
    ]

    compile(%{
      id: "quad_rotor_skiff_v1",
      name: "星穹涵道四旋翼艇",
      kind: :quad_rotor,
      powertrain_summary: "Electric Ducted Quad Rotor + Dual Vector Thrusters",
      deck_bounds: {{-2.4, -1.25}, {2.2, 1.85}},
      max_pitch_rad: 0.38,
      max_roll_rad: 0.42,
      cells: hull ++ trim ++ List.flatten(ducts)
    })
  end

  @doc "灵穹质量排斥浮舟。四根石柱向甲板传力，聚灵石和侧推电源嵌入船底。"
  def mass_repulsor_barge do
    deck =
      for x <- -5..5, z <- -3..3 do
        cond do
          abs(x) in [3, 4] and abs(z) == 2 -> cell({x, 0, z}, @mat_anima_stone, :anima)
          abs(x) == 1 and abs(z) == 2 -> cell({x, 0, z}, @mat_energy_stone, :battery)
          true -> cell({x, 0, z}, @mat_timber_boards, :hull)
        end
      end

    rail =
      for x <- -4..4, z <- [-3, 3] do
        case {x, z} do
          {-2, -3} -> cell({x, 1, z}, @mat_switch, :switch_port)
          {-2, 3} -> cell({x, 1, z}, @mat_switch, :switch_starboard)
          _ -> cell({x, 1, z}, @mat_red_lacquer_wood, :railing)
        end
      end

    corners =
      for {id, x, z} <- [
            {:repulsor_fl, 5, -3},
            {:repulsor_fr, 5, 3},
            {:repulsor_rl, -5, -3},
            {:repulsor_rr, -5, 3}
          ] do
        [
          cell({x, 1, z}, @mat_stone, :keel),
          cell({x, 2, z}, @mat_gilded_stone, :keel),
          cell({x, 3, z}, @mat_glowstone, id)
        ]
      end

    trim = [
      cell({4, 1, 0}, @mat_gilded_stone, :helm),
      cell({-2, 1, -4}, @mat_copper, :thruster_port),
      cell({-2, 1, 4}, @mat_copper, :thruster_starboard)
    ]

    compile(%{
      id: "mass_repulsor_barge_v1",
      name: "灵穹质量排斥浮舟",
      kind: :mass_repulsor,
      powertrain_summary: "Mass Coupling + Radial Damping + Twin DC Trim",
      deck_bounds: {{-4.25, -1.75}, {3.5, 2.75}},
      cells: deck ++ rail ++ trim ++ List.flatten(corners)
    })
  end

  @doc """
  构建并编译「赤铁蒸汽履带战车」（`ironclad_rover_v1`，`:ground_vehicle`）。

  动力涌现特征（完全区别于空中载具）：
  - **燃煤蒸汽锅炉 → 卡诺热机实时发电充能 → 双侧履带直流差动驱动**（油电/煤电混动陆地装甲车）；
  - 双侧独立履带动力舱 + 独立开关 41，支持零半径坦克原地掉头；
  - 敞开式后部木质载人货厢，随起伏地形与急加速/制动/坡道飞跃实时传递真实表观重力与短暂飞跃失重！
  """
  @spec ironclad_rover() :: {:ok, Spec.t()} | {:error, term()}
  def ironclad_rover do
    cells =
      []
      |> add_rover_chassis()
      |> add_rover_steam_electric()
      |> add_rover_tracks()
      |> dedup_cells()

    compile(%{
      id: "ironclad_rover_v1",
      name: "赤铁蒸汽履带战车",
      kind: :ground_vehicle,
      powertrain_summary: "Coal Steam-Electric Gen + Dual Tracked Drive",
      deck_bounds: {{-2.6, -0.75}, {0.9, 1.75}},
      helm_pos: {0.5, 1.0, 0.5},
      max_pitch_rad: 0.32,
      max_roll_rad: 0.30,
      cells: cells
    })
  end

  @doc "银翼·星穹魔导截击机（西幻魔导高速截击机，60 Hz 连续三维球簇扫掠与双矢量推进）。"
  @spec aether_interceptor() :: {:ok, Spec.t()} | {:error, term()}
  def aether_interceptor do
    fuselage =
      for x <- -6..7, z <- -1..1, abs(z) == 0 or x in -5..4 do
        cond do
          x == 3 and z == 0 -> cell({x, 0, z}, @mat_marble, :helm)
          abs(z) == 1 and x in -3..2 -> cell({x, 0, z}, @mat_energy_stone, :battery)
          x in [-2, -1] and z == 0 -> cell({x, 0, z}, @mat_anima_stone, :anima)
          z == 0 -> cell({x, 0, z}, @mat_marble, :keel)
          true -> cell({x, 0, z}, @mat_basalt, :hull)
        end
      end

    canopy = [
      cell({4, 1, 0}, @mat_glass, :glass),
      cell({3, 1, 0}, @mat_glass, :glass),
      cell({2, 1, 0}, @mat_gilded_stone, :ornament)
    ]

    ducts =
      for {id, x, z} <- [
            {:rotor_fl, 2, -4},
            {:rotor_fr, 2, 4},
            {:rotor_rl, -3, -4},
            {:rotor_rr, -3, 4}
          ] do
        ring =
          for dx <- -2..2, dz <- -2..2, max(abs(dx), abs(dz)) == 2 do
            cell({x + dx, 0, z + dz}, @mat_copper, :duct)
          end

        arms =
          for {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}],
              do: cell({x + dx, 0, z + dz}, @mat_gilded_stone, :rigging)

        [cell({x, 0, z}, @mat_copper, id) | ring ++ arms]
      end

    propulsion = [
      cell({-4, 1, -1}, @mat_switch, :switch_port),
      cell({-4, 1, 1}, @mat_switch, :switch_starboard),
      cell({-6, 1, -1}, @mat_copper, :thruster_port),
      cell({-6, 1, 1}, @mat_copper, :thruster_starboard),
      cell({-6, 2, -2}, @mat_marble, :fin),
      cell({-6, 2, 2}, @mat_marble, :fin)
    ]

    compile(%{
      id: "aether_interceptor_v1",
      name: "银翼·星穹魔导截击机",
      kind: :quad_rotor,
      powertrain_summary: "Twin Ducted Arcane Turbines + Dual Vector Thrusters",
      deck_bounds: {{-1.5, -0.6}, {4.0, 0.6}},
      helm_pos: {3.0, 1.0, 0.0},
      max_pitch_rad: 0.55,
      max_roll_rad: 0.85,
      cells: dedup_cells(fuselage ++ canopy ++ propulsion ++ List.flatten(ducts))
    })
  end

  @doc "按载具 ID 查找并编译内置多动力载具目录。"
  @spec by_id(String.t() | atom()) :: {:ok, Spec.t()} | {:error, :unknown_vehicle}
  def by_id(id)
      when id in ["aether_interceptor_v1", "aether_interceptor", "interceptor", :interceptor],
      do: aether_interceptor()

  def by_id(id) when id in ["qinglan_airship_v2", "qinglan_airship", "airship", :airship],
    do: qinglan_airship()

  def by_id(id)
      when id in [
             "quad_rotor_skiff_v1",
             "quad_rotor_skiff",
             "quad_rotor",
             :quad_rotor,
             "arcane_skiff_v1",
             "arcane_skiff",
             "skiff",
             "magic_flyer",
             :magic_flyer
           ],
      do: quad_rotor_skiff()

  def by_id(id)
      when id in [
             "mass_repulsor_barge_v1",
             "mass_repulsor_barge",
             "mass_repulsor",
             :mass_repulsor,
             "barge"
           ],
      do: mass_repulsor_barge()

  def by_id(id)
      when id in [
             "ironclad_rover_v1",
             "ironclad_rover",
             "rover",
             "ground_vehicle",
             :ground_vehicle
           ],
      do: ironclad_rover()

  def by_id(_), do: {:error, :unknown_vehicle}

  @doc "返回全部可用多动力载具 ID 列表。"
  @spec catalog() :: [String.t()]
  def catalog,
    do: [
      "qinglan_airship_v2",
      "quad_rotor_skiff_v1",
      "ironclad_rover_v1",
      "mass_repulsor_barge_v1"
    ]

  @doc "信任边界一次编译：校验材料与格点唯一性，派生质量、质心、空腔体积、推进器力臂与甲板包络。"
  @spec compile(map()) :: {:ok, Spec.t()} | {:error, term()}
  def compile(attrs), do: compile_grid(attrs, nil)

  @doc """
  以主线装配为质量属性唯一来源。roles 仅能指向实体宏格，未标注的宏格按船体处理。
  微格和点载仍计入刚体，不能冒充宏格挂点。甲板默认取底层上表面，可显式给定。
  """
  @spec from_assembly(Assembly.t(), map()) :: {:ok, Spec.t()} | {:error, term()}
  def from_assembly(%Assembly{} = body, %{roles: roles} = attrs) when is_map(roles) do
    cells =
      for %{key: {:macro, pos}, material_id: material, mass_kg: mass} <- body.cells do
        %Cell{pos: pos, material: material, role: Map.get(roles, pos, :hull), mass_kg: mass}
      end

    mounts = MapSet.new(cells, & &1.pos)

    cond do
      cells == [] or not Enum.all?(Map.keys(roles), &MapSet.member?(mounts, &1)) ->
        {:error, :empty_mount}

      not Enum.all?(
        Map.values(roles),
        &(Map.has_key?(@role_mass_kg, &1) or &1 in @rotors or &1 in @units)
      ) ->
        {:error, :invalid_role}

      true ->
        compile_grid(Map.put(attrs, :cells, cells), body)
    end
  end

  def from_assembly(_, _), do: {:error, :invalid_vehicle_grid}

  defp compile_grid(%{id: id, name: name, kind: kind, cells: raw_cells} = attrs, body)
       when is_binary(id) and byte_size(id) > 0 and is_binary(name) and is_list(raw_cells) and
              raw_cells != [] do
    with :ok <- validate_cells(raw_cells),
         {:ok, rotors, units, area} <- compile_mounts(kind, raw_cells) do
      sorted = Enum.sort_by(raw_cells, & &1.pos)
      {cells, total_mass, com, inertia} = mass_properties(sorted, body)
      {{x0, y0, z0}, {x1, _, z1}} = bounds = compute_bounds(cells)
      {env_vol, env_surface} = compute_envelope_cavity(cells, bounds)
      {front_a, lat_a, vert_a} = compute_projected_areas(cells)
      spheres = derive_collision_spheres(cells, bounds)
      burner_pos = average_pos(cells, :fuel, {0.5, 1.5, 0.5})
      thrusters = derive_thrusters(cells, com)

      thruster_pos =
        case thrusters do
          [] ->
            {-4.5, 1.5, 0.5}

          list ->
            n = length(list)

            {sx, sy, sz} =
              Enum.reduce(list, {0.0, 0.0, 0.0}, fn %Thruster{pos: {x, y, z}}, {ax, ay, az} ->
                {ax + x, ay + y, az + z}
              end)

            {sx / n, sy / n, sz / n}
        end

      floor_y = if body, do: Map.get(attrs, :deck_floor_y, y0 + 1.0), else: 1.0

      deck =
        if body,
          do: {{x0 + 0.5, z0 + 0.5}, {x1 + 0.5, z1 + 0.5}},
          else: {{-2.5, -0.65}, {2.5, 1.65}}

      deck_bounds = Map.get(attrs, :deck_bounds, deck)
      {hx, _, hz} = average_pos(cells, :helm, if(body, do: com, else: {3.5, 1.5, 0.5}))
      helm_pos = Map.get(attrs, :helm_pos, {if(body, do: hx, else: hx - 1.1), floor_y, hz})
      max_pitch_rad = Map.get(attrs, :max_pitch_rad, 0.35)
      max_roll_rad = Map.get(attrs, :max_roll_rad, 0.35)
      powertrain_summary = Map.get(attrs, :powertrain_summary, "Thermal Buoyancy + Dual DC Props")
      fuel_count = Enum.count(cells, &(&1.role == :fuel))
      battery_count = Enum.count(cells, &(&1.role == :battery))

      spec = %Spec{
        id: id,
        name: name,
        kind: kind,
        bounds: bounds,
        cells: cells,
        total_mass_kg: total_mass,
        center_of_mass: com,
        inertia_kg_m2: inertia,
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
        deck_floor_y: floor_y,
        fuel_cell_count: fuel_count,
        battery_cell_count: battery_count,
        anima_cell_count: Enum.count(cells, &(&1.material == @mat_anima_stone)),
        rotors: rotors,
        rotor_swept_area_m2: area,
        repulsor_units: units,
        max_pitch_rad: max_pitch_rad,
        max_roll_rad: max_roll_rad,
        powertrain_summary: powertrain_summary
      }

      {:ok, %{spec | control_profile: ControlCompiler.compile(spec)}}
    end
  end

  defp compile_grid(_, _), do: {:error, :invalid_vehicle_grid}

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
      for x <- -9..-7, y <- 9..11, not MapSet.member?(envelope_set, {x, y, 0}) do
        cell({x, y, 0}, @mat_red_lacquer_wood, :fin)
      end ++
        for x <- -9..-7, z <- [-4, 4], not MapSet.member?(envelope_set, {x, 8, z}) do
          cell({x, 8, z}, @mat_red_lacquer_wood, :fin)
        end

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

    # 当前控制契约只为每个舵位和左右闸刀各分配一个身份，不能平均或覆盖它们的位置。
    controls =
      for %Cell{role: role} <- cells, role in [:helm, :switch_port, :switch_starboard], do: role

    cond do
      length(positions) != length(Enum.uniq(positions)) ->
        {:error, :duplicate_cell_position}

      controls != Enum.uniq(controls) ->
        {:error, :duplicate_control_role}

      not Enum.all?(cells, fn %Cell{material: m} ->
        m > 0 and VoxelMaterialCatalog.valid_id?(m)
      end) ->
        {:error, :invalid_material_id}

      true ->
        :ok
    end
  end

  defp compile_mounts(kind, cells) do
    rotors = mounts(cells, @rotors)
    units = mounts(cells, @units)
    walls = for %Cell{role: :duct, pos: pos} <- cells, do: pos
    radii = Enum.map(rotors, &duct_radius(&1.pos, walls))

    cond do
      kind == :quad_rotor and (Enum.map(rotors, & &1.id) != @rotors or 0.0 in radii) ->
        {:error, :invalid_ducts}

      kind == :mass_repulsor and Enum.map(units, & &1.id) != @units ->
        {:error, :invalid_repulsors}

      true ->
        {:ok, rotors, units, Enum.reduce(radii, 0.0, fn r, a -> a + :math.pi() * r * r end)}
    end
  end

  defp mounts(cells, ids) do
    for %Cell{role: id, pos: {x, y, z}} <- cells, id in ids do
      %{id: id, pos: {x + 0.5, y + 0.5, z + 0.5}}
    end
    |> Enum.sort_by(& &1.id)
  end

  # 沿四条半轴量到最近内壁。缺少任一侧的壁，编译时拒绝该涵道。
  defp duct_radius({cx, cy, cz}, walls) do
    for {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}] do
      for {x, y, z} <- walls,
          y + 0.5 == cy,
          rx = x + 0.5 - cx,
          rz = z + 0.5 - cz,
          rx * dz == rz * dx,
          distance = rx * dx + rz * dz,
          distance > 0 do
        distance - 0.5
      end
      |> Enum.min(fn -> 0.0 end)
    end
    |> Enum.min()
  end

  defp compute_bounds(cells) do
    xs = Enum.map(cells, fn %Cell{pos: {x, _, _}} -> x end)
    ys = Enum.map(cells, fn %Cell{pos: {_, y, _}} -> y end)
    zs = Enum.map(cells, fn %Cell{pos: {_, _, z}} -> z end)
    {{Enum.min(xs), Enum.min(ys), Enum.min(zs)}, {Enum.max(xs), Enum.max(ys), Enum.max(zs)}}
  end

  defp mass_properties(cells, %Assembly{} = body),
    do: {cells, body.mass_kg, body.center_m, body.inertia_kg_m2}

  defp mass_properties(raw, nil) do
    cells =
      Enum.map(raw, fn c ->
        mass =
          cond do
            c.mass_kg > 0.0 -> c.mass_kg * 1.0
            c.role in @units -> 14.0
            c.role in @rotors -> 12.0
            true -> Map.get(@role_mass_kg, c.role, 8.0)
          end

        %{c | mass_kg: mass}
      end)

    {mass, sx, sy, sz} =
      Enum.reduce(cells, {0.0, 0.0, 0.0, 0.0}, fn %Cell{pos: {x, y, z}, mass_kg: m},
                                                  {tm, ax, ay, az} ->
        {tm + m, ax + (x + 0.5) * m, ay + (y + 0.5) * m, az + (z + 0.5) * m}
      end)

    {cx, cy, cz} = center = {sx / mass, sy / mass, sz / mass}

    # 仅本地蓝图需要积分，所有格边长均为一米，自转项之和为总质量的六分之一。
    own = mass / 6

    {xx, yy, zz, xy, xz, yz} =
      Enum.reduce(cells, {own, own, own, 0.0, 0.0, 0.0}, fn c, {xx, yy, zz, xy, xz, yz} ->
        {x, y, z} = c.pos
        {dx, dy, dz} = {x + 0.5 - cx, y + 0.5 - cy, z + 0.5 - cz}
        m = c.mass_kg

        {xx + m * (dy * dy + dz * dz), yy + m * (dx * dx + dz * dz), zz + m * (dx * dx + dy * dy),
         xy - m * dx * dy, xz - m * dx * dz, yz - m * dy * dz}
      end)

    {cells, mass, center, {{xx, xy, xz}, {xy, yy, yz}, {xz, yz, zz}}}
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

    vertical =
      cells |> Enum.map(fn %Cell{pos: {x, _, z}} -> {x, z} end) |> Enum.uniq() |> length()

    {front, lateral, vertical}
  end

  # 按 XYZ 分桶，球覆盖桶内全部实占格的八个角。固定排序保持弹道代理编号确定。
  defp derive_collision_spheres(cells, {{_, y0, _}, {_, y1, _}}) do
    cells
    |> Enum.group_by(fn %Cell{pos: {x, y, z}} ->
      {Integer.floor_div(x, 3), Integer.floor_div(y, 3), Integer.floor_div(z, 3)}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_, bucket} ->
      {{x, y, z}, {a, b, c}} = compute_bounds(bucket)
      center = {(x + a + 1) / 2, (y + b + 1) / 2, (z + c + 1) / 2}
      radius = :math.sqrt((a - x + 1) ** 2 + (b - y + 1) ** 2 + (c - z + 1) ** 2) / 2
      zone = if elem(center, 1) <= (y0 + y1 + 1) / 2, do: :gondola, else: :envelope
      %CollisionSphere{center: center, radius_m: radius, zone: zone}
    end)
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

  # ---------------------------------------------------------------------------
  # 赤铁蒸汽履带战车（ironclad_rover_v1）：燃煤蒸汽锅炉 → 实时发电充能 → 双侧履带差动驱动
  # ---------------------------------------------------------------------------

  defp add_rover_chassis(acc) do
    # 装甲底盘 + 敞开式后部木质载人货厢（y=0，x=-3..3, z=-1..1）
    floor =
      for x <- -3..3, z <- -1..1 do
        cond do
          x >= 2 -> cell({x, 0, z}, @mat_stone, :keel)
          z == 0 -> cell({x, 0, z}, @mat_natural_oiled_wood, :keel)
          true -> cell({x, 0, z}, @mat_timber_boards, :hull)
        end
      end

    # 重装甲前车头与敞开货厢护栏（y=1）
    armor =
      [
        cell({3, 1, -1}, @mat_stone, :hull),
        cell({3, 1, 0}, @mat_stone, :hull),
        cell({3, 1, 1}, @mat_stone, :hull),
        cell({3, 2, -1}, @mat_glowstone, :lantern),
        cell({3, 2, 1}, @mat_glowstone, :lantern),
        cell({1, 1, 0}, @mat_natural_oiled_wood, :helm),
        # 后部敞开货厢四周护栏（方便双人站在车厢里随起伏地形晃动/打滑/抓栏！）
        cell({-3, 1, -1}, @mat_red_lacquer_wood, :railing),
        cell({-3, 1, 0}, @mat_red_lacquer_wood, :railing),
        cell({-3, 1, 1}, @mat_red_lacquer_wood, :railing),
        cell({-2, 1, -2}, @mat_red_lacquer_wood, :railing),
        cell({-1, 1, -2}, @mat_red_lacquer_wood, :railing),
        cell({0, 1, -2}, @mat_red_lacquer_wood, :railing),
        cell({-2, 1, 2}, @mat_red_lacquer_wood, :railing),
        cell({-1, 1, 2}, @mat_red_lacquer_wood, :railing),
        cell({0, 1, 2}, @mat_red_lacquer_wood, :railing)
      ]

    acc ++ floor ++ armor
  end

  defp add_rover_steam_electric(acc) do
    # 前置大型蒸汽燃煤锅炉（2 格煤矿 1600 MJ + 铜质蒸汽发电机组 + 4 格蓄能石缓冲电容）
    power = [
      cell({2, 1, 0}, @mat_coal_ore, :fuel),
      cell({2, 2, 0}, @mat_coal_ore, :fuel),
      cell({2, 1, -1}, @mat_stone, :furnace_wall),
      cell({2, 1, 1}, @mat_stone, :furnace_wall),
      cell({1, 1, -1}, @mat_copper, :generator),
      cell({1, 1, 1}, @mat_copper, :generator),
      cell({1, 2, -1}, @mat_energy_stone, :battery),
      cell({1, 2, 1}, @mat_energy_stone, :battery),
      cell({-3, 1, -2}, @mat_energy_stone, :battery),
      cell({-3, 1, 2}, @mat_energy_stone, :battery),
      # 左右履带离合开关 41
      cell({1, 1, -2}, @mat_switch, :switch_port),
      cell({1, 1, 2}, @mat_switch, :switch_starboard)
    ]

    acc ++ power
  end

  defp add_rover_tracks(acc) do
    # 左右重型装甲履带箱（z=-2 / z=+2，x=-3..3），中段设双侧推进挂载点
    tracks =
      for z <- [-2, 2], x <- -3..3 do
        role =
          cond do
            x == 0 and z < 0 -> :thruster_port
            x == 0 and z > 0 -> :thruster_starboard
            true -> :track_pod
          end

        mat = if role in [:thruster_port, :thruster_starboard], do: @mat_copper, else: @mat_stone
        cell({x, 0, z}, mat, role)
      end

    acc ++ tracks
  end
end
