defmodule SceneServer.Mob.TerritoriesTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Field, Navigation, Spawner, Species, Territories}
  @moduletag :t0
  @deploy Path.expand("../../../../../deploy", __DIR__)
  @file_path Path.join(@deploy, "mobs/qinglan/territories.json")

  test "启动时非法领地令整个 Runtime 失败" do
    assert {:error, {%ArgumentError{}, _}} =
             SceneServer.Mob.Runtime.start(%{scene_id: 1, initial_territories: [%{}]})
  end

  @tag :taxonomy
  test "青岚七个领地覆盖六物种，整个圆盘避开创世城区" do
    pack = Territories.load_file!(@file_path)
    specs = Territories.for_scene(pack, 1)
    catalog = Territories.species_catalog(pack)
    assert map_size(catalog) == 6
    assert Map.take(catalog, Species.ids()) == Species.all()
    assert Territories.for_scene(pack, 2) == []
    assert length(specs) == 7
    assert MapSet.new(specs, & &1.species_id) == MapSet.new(Map.keys(catalog))

    genesis =
      Path.join(@deploy, "genesis/qinglan/genesis.json") |> File.read!() |> Jason.decode!()

    %{"rects" => [_ | _] = rects, "security_tier" => "city"} =
      Enum.find(genesis["sovereignty_zones"], &(&1["zone_id"] == 1))

    for %{anchor: {x, _, z}, radius_m: r} <- specs, [a, b, c, d] <- rects do
      dx = max(max(a - x, x - (c + 1)), 0)
      dz = max(max(b - z, z - (d + 1)), 0)
      assert dx * dx + dz * dz > r * r
    end
  end

  @tag :taxonomy
  test "青岚六物种材料都属于生产白名单" do
    tables = Territories.load_file!(@file_path) |> Territories.loot_tables()

    assert Enum.sort(Map.keys(tables)) == [
             :arcanist,
             :boar,
             :deer,
             :wolf,
             "azure_slime",
             "ember_drake"
           ]

    assert %{
             currency: %{min: 2, max: 5},
             materials: [
               %{material_id: 91, rarity: :common, min_units: 1, max_units: 2, chance: 0.65}
             ]
           } = tables["azure_slime"]

    assert %{
             currency: %{min: 14, max: 26},
             materials: [
               %{material_id: 91, rarity: :common, min_units: 2, max_units: 4, chance: 1.0},
               %{material_id: 23, rarity: :rare, min_units: 16384, max_units: 16384, chance: 0.55}
             ]
           } = tables["ember_drake"]

    assert [
             %{material_id: 91, rarity: :common},
             %{material_id: 23, rarity: :rare, min_units: 12288}
           ] = tables.arcanist.materials

    [_, ids] =
      Regex.run(
        ~r/^VOXIM_PRODUCTION_MATERIALS=([0-9,]+)/m,
        File.read!(Path.join(@deploy, ".env.example"))
      )

    allowed = String.split(ids, ",") |> Enum.map(&String.to_integer/1)

    for {_, table} <- tables do
      assert table.materials != []
      for row <- table.materials, do: assert(row.material_id in allowed)
    end
  end

  @tag :tmp_dir
  test "旧包无表，领地覆盖随刷新规格传递", %{tmp_dir: dir} do
    pack = File.read!(@file_path) |> Jason.decode!() |> Map.delete("loot_tables")
    file = Path.join(dir, "local.json")

    row =
      Map.put(hd(pack["territories"]), "loot_table", %{currency: %{min: 8, max: 8, chance: 1.0}})

    File.write!(file, Jason.encode!(%{pack | "territories" => [row]}))
    loaded = Territories.load_file!(file)
    assert Territories.loot_tables(loaded) == %{}
    [spec] = Territories.for_scene(loaded, 1)
    {:ok, f} = Spawner.put(Field.new(), spec)
    assert f.territories[spec.id].spec.loot_table.currency.min == 8
  end

  @tag :tmp_dir
  test "非法版本、未知物种、非法时段及重名领地整包拒绝", %{tmp_dir: dir} do
    pack = @file_path |> File.read!() |> Jason.decode!()
    [row | _] = pack["territories"]
    file = Path.join(dir, "bad.json")

    for bad <- [
          Map.put(pack, "species", %{"wolf" => %{"toughness_j" => 0}}),
          Map.put(pack, "unknown", %{}),
          Map.put(pack, "loot_tables", %{"bad" => %{}}),
          Map.put(pack, "loot_tables", %{"wolf" => %{"typo" => 1}}),
          %{pack | "territories" => [Map.put(row, "loot_table", nil)]},
          %{pack | "schema" => "bad"},
          %{pack | "territories" => [row, row]},
          %{pack | "territories" => [%{row | "species_id" => "bad"}]},
          %{pack | "territories" => [Map.put(row, "active_hours", [25, 3])]}
        ] do
      File.write!(file, Jason.encode!(bad))
      assert_raise ArgumentError, fn -> Territories.load_file!(file) end
    end
  end

  test "单列按最近站立面落脚，净空不足或读取失败不沿用锚点" do
    s = Species.fetch!(:deer)
    pos = {-0.5, 5.8, 2.5}

    for foot <- [3, 7] do
      grid = fn {-1, 1, 2}, {-1, 10, 2} ->
        fn {_, y, _} -> if y < foot, do: :solid, else: :open end
      end

      assert Navigation.resolve_ground(grid, pos, s, 3) == {:ok, {-0.5, foot * 1.0, 2.5}}
    end

    for grid <- [fn _ -> :solid end, %{{-1, 4, 2} => :solid, {-1, 5, 2} => :open}] do
      assert {:error, :no_ground} = Navigation.resolve_ground(fn _, _ -> grid end, pos, s)
    end

    assert {:ok, {-0.5, 6.0, 2.5}} =
             Navigation.resolve_ground(
               fn _, _ -> fn {_, y, _} -> if y in [2, 5], do: :solid, else: :open end end,
               pos,
               s
             )

    for failure <- [{:error, :read}, {:unavailable, :read}] do
      assert {:unavailable, _} = Navigation.resolve_ground(fn _, _ -> failure end, pos, s)
    end
  end

  test "缺地换点，保护按实际脚点检查，故障不再重试" do
    spec = %{
      id: :hill,
      species_id: :deer,
      anchor: {0, 5, 0},
      radius_m: 5,
      max_alive: 1,
      respawn_delay_ms: 100,
      pack_id: nil
    }

    {:ok, f} = Spawner.put(Field.new(), spec)
    counter = :counters.new(1, [])

    ground = fn {x, _, z} = pos, s ->
      :counters.add(counter, 1, 1)
      send(self(), {:attempt, x, z})

      if :counters.get(counter, 1) == 1 do
        {:error, :no_ground}
      else
        Navigation.resolve_ground(
          fn _, _ -> fn {_, y, _} -> if y <= floor(x), do: :solid, else: :open end end,
          pos,
          s
        )
      end
    end

    check = fn {x, y, _} ->
      assert y == floor(x) + 1
      false
    end

    {field, [{:mob_spawn, id}]} = Spawner.step(f, 0, 0, check, 1, ground)
    assert_received {:attempt, a, b}
    assert_received {:attempt, x, z}
    refute {a, b} == {x, z}
    assert {:ok, %{pos: {^x, y, ^z}}} = Field.observe_mob(field, id)
    assert y == floor(x) + 1

    failure = fn _, _ ->
      send(self(), :read)
      {:unavailable, :offline}
    end

    assert {_, [{:mob_spawn_skipped, :hill, :offline}]} = Spawner.step(f, 0, 0, check, 1, failure)
    assert_received :read
    refute_received :read
  end
end
