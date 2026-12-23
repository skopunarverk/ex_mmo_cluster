defmodule VoxelRegion.ItemCase do
  @moduledoc "只测试，独立文件日志、发布材料与热实验夹具。"
  use ExUnit.CaseTemplate
  import ExUnit.Assertions
  alias VoxelRegion.{OverlayLog, TestSupport, World}

  using do
    quote do
      import VoxelRegion.ItemCase
      alias VoxelRegion.{World, TestSupport}
      @micro 4096
    end
  end

  @capacity 512 * 4_096

  @playable_catalog Path.expand(
                      "../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
                      __DIR__
                    )
  @thermal_env Path.expand("fixtures/combustion/environment-radiation.json", __DIR__)

  defmodule Source do
    @moduledoc "只测试：指定远端基底读失败，其余区域使用共用的空世界。"
    defdelegate open(opts), to: TestSupport.Source
    defdelegate content_version(state), to: TestSupport.Source
    defdelegate world_dir(state), to: TestSupport.Source
    defdelegate generated(state), to: TestSupport.Source
    defdelegate ensure(state, level, region), to: TestSupport.Source
    def read(_, 0, {4, 4, 4}), do: {:error, :source_unavailable}
    def read(state, level, region), do: TestSupport.Source.read(state, level, region)
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_items_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "author"))
    catalog = Path.join(root, "catalog.json")

    data =
      @playable_catalog
      |> File.read!()
      |> Jason.decode!()
      |> Map.update!("tools", fn rows ->
        Enum.map(rows, fn
          %{"action" => "ore.sort"} = row -> Map.put(row, "sluice_core_materials", [49])
          row -> row
        end)
      end)
      |> Map.put("items", MmoContracts.Items.default_raw_items())
      |> Map.put_new("liquid", %{
        "step_seconds" => 0.5,
        "gravity_units_per_step" => @capacity,
        "side_units_per_step" => div(@capacity, 16),
        "side_threshold_units" => 0
      })

    File.write!(catalog, Jason.encode!(data))
    env = Path.join(root, "environment.json")
    File.cp!(@thermal_env, env)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, catalog: catalog, env: env}
  end

  def world_opts(root, catalog, env) do
    [
      source: Source,
      root: root,
      observer: self(),
      name: nil,
      log: OverlayLog.File,
      property_catalog_path: catalog,
      thermal_environment_path: env,
      prefab_catalog_path: Path.join(root, "author"),
      production_materials: [11, 12, 15, 16, 19, 21, 24, 36, 37, 40, 41, 49, 89],
      liquid_bounds: {{0, 0, 0}, {16, 16, 16}}
    ]
  end

  @doc "从已热锻台经正式角色通道制作单件，按热提交推进到工件就绪。"
  def forge_pick!(world, actor, pick) do
    key = make_ref()
    :ok = World.prepare_craft(world, key, actor, pick)
    assert_receive {:craft_prepared, ^key, {:ok, :forge}}, 1500
    :ok = World.start_forge(world, key, actor, pick)

    assert Enum.any?(1..24, fn _ ->
             send(world, :thermal_commit)
             assert Enum.any?(1..1000, fn _ -> TestSupport.simulation_settled?(world) end)

             receive do
               {:forge_ready, ^key, result} -> assert result == :ok
             after
               0 -> false
             end
           end)

    :ok = World.commit_craft(world, key, actor, pick)
    assert_receive {:craft_committed, ^key, {:ok, %{count: 1}}}, 1500
  end

  def heat_fixture(root, cell, power_w, energy_j) do
    path = Path.join(root, "heat_#{System.unique_integer([:positive])}.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: Tuple.to_list(cell),
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 0.01,
        tolerance_kelvin: 0.001,
        emissivity: 0.0,
        view_range_cells: 8,
        power_w: power_w,
        energy_j: energy_j
      })
    )

    path
  end

  def actor(cid, eye \\ {2.5, 2.5, 2.5}) do
    base = %{
      cid: cid,
      identity: {cid, 1},
      player: self(),
      gate: self(),
      eye: eye,
      feet: {2.5, 1.0, 2.5},
      tick_us: 16_667
    }

    Map.merge(base, %{
      received_us: 100_000,
      clock_node: node(),
      refresh: fn _player, _id -> {:ok, base} end
    })
  end
end
