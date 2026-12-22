defmodule VoxelRegion.TestSupport.Blueprint do
  @moduledoc "只测试：空地形与角色替身，真实目录、文件日志、供料与蓝图放置。"
  alias VoxelRegion.{World, Prefab, TestSupport}

  @doc "每例独占目录，返回可冷重启的参数。"
  def setup_world(ctx) do
    root =
      Path.join(
        System.tmp_dir!(),
        "binding_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    dir = Path.join(root, "prefabs")
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    catalog = Path.expand("../../../../deploy/gameplay/qinglan/properties.json", __DIR__)
    env = Path.join(root, "env.json")

    File.write!(
      env,
      Jason.encode!(%{
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 10.0,
        tolerance_kelvin: 0.01,
        emissivity: 0.0,
        view_range_cells: 8,
        circuit_min_power_w: 1.0
      })
    )

    opts = [
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: TestSupport.Source,
      observer: self(),
      name: nil,
      root: root,
      log: VoxelRegion.OverlayLog.File,
      property_catalog_path: catalog,
      thermal_environment_path: env,
      prefab_catalog_path: dir,
      production_materials: [8, 11, 15, 16, 19, 20, 21, 24, 32, 46],
      liquid_bounds: ctx[:bounds]
    ]

    opts = Keyword.merge(opts, Map.get(ctx, :world_opts, []))
    w = ExUnit.Callbacks.start_supervised!({World, opts})
    %{w: w, opts: opts, actor: actor(1001, self())}
  end

  @doc "独立角色与连接身份。"
  def actor(cid, gate, extras \\ %{}) do
    a =
      Map.merge(
        %{
          cid: cid,
          gate: gate,
          identity: cid,
          refresh: &TestSupport.Actor.tool_context/2,
          position: {1.5, 1.9, 1.5},
          eye: {1.5, 2.5, 1.5},
          tick_us: 16_667
        },
        extras
      )

    Map.put(
      a,
      :player,
      ExUnit.Callbacks.start_supervised!({TestSupport.Actor, a}, id: make_ref())
    )
  end

  @doc "放置铜核心（及可选附加炉体块），作业坐标相对核心。"
  def install(c, actions, supply, anchor \\ {8, 8, 8}, extra_macros \\ []) do
    macros = [{{0, 0, 0}, 24} | extra_macros]

    bytes =
      Prefab.encode(%{
        cells: [],
        children: [],
        macro_cells: macros,
        action_bindings:
          Enum.map(actions, fn
            {kind, mat, triggers, cells} ->
              %{
                action: kind,
                filter: if(is_integer(mat), do: {:exact, mat}, else: mat),
                label: "",
                triggers: triggers,
                cells: cells
              }

            {kind, mat, cells} ->
              %{
                action: kind,
                filter: if(is_integer(mat), do: {:exact, mat}, else: mat),
                label: "",
                triggers: [{0, 0, 0}],
                cells: cells
              }
          end)
      })

    dir = c.opts[:prefab_catalog_path]
    File.write!(Path.join(dir, "frame.vxpd"), bytes)
    :ok = World.publish_prefabs(c.w, dir)

    build_supply =
      Enum.reduce(macros, supply, fn {_, mat}, acc ->
        Map.update(acc, mat, 2_097_152, &(&1 + 2_097_152))
      end)

    {:ok, _} = World.material_supply(c.w, c.actor.cid, "frame", build_supply)

    {:ok, seq} =
      World.prefab_intent(c.w, c.actor, :voxel_prefab_place_v1, %{
        definition_id: :crypto.hash(:sha256, bytes),
        anchor: anchor,
        orientation: 0,
        client_intent_seq: 1
      })

    Map.merge(c, %{id: {seq, 0}, definition: :crypto.hash(:sha256, bytes)})
  end
end
