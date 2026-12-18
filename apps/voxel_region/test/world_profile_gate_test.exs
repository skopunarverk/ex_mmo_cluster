defmodule VoxelRegion.WorldProfileGateTest do
  @moduledoc """
  契约：验证 S1 `VoxelRegion.World` 对 `MmoContracts.WorldProfile` 的接入：
  - 纯策略点 `ProfileGate.admit/2` 按模块开关与 `terrain_edit` 精确放行/拒绝，且无法通过 `prepare_intent` 包装绕过；
  - 真实 `World` 启动边界拒绝非法 `WorldProfile`；
  - 模块禁用时绝不回退全局 `Application.get_env`（热环境、魔法、液体均为 nil），并拒绝已关闭模块入口；
  - 隔离沙盒 `:creative_unlimited` 支持空背包建造且不产生负余额，而 `:inventory` 模式仍严格拒绝空背包建造。
  层次：纯函数（`@tag :t0`）+ 真实 `VoxelRegion.World` 模块集成（文件日志、无数据库）。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.WorldProfile
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.TestSupport.{Actor, Source}
  alias VoxelRegion.World.ProfileGate

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_profile_gate_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    catalog_path = Path.join(root, "properties.json")
    env_path = Path.join(root, "environment.json")

    materials =
      for id <- 0..23 do
        %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }
      end

    catalog = %{
      schema_version: 1,
      items: [],
      tags: [%{id: "damage"}],
      materials: materials,
      tools: [
        %{
          id: "pickaxe",
          tool_id: 1,
          action: "damage",
          power: 50.0,
          range_macro: 8.0,
          interval_seconds: 0.1
        }
      ],
      definitions: []
    }

    File.write!(catalog_path, Jason.encode!(catalog))

    File.write!(
      env_path,
      Jason.encode!(%{
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 0.0,
        tolerance_kelvin: 0.01,
        emissivity: 0.0,
        view_range_cells: 8,
        circuit_min_power_w: 1.0
      })
    )

    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root, catalog_path: catalog_path, env_path: env_path}
  end

  defp base_opts(c, extra) do
    Keyword.merge(
      [
        source: Source,
        log: OverlayLog.File,
        root: c.root,
        observer: self(),
        property_catalog_path: c.catalog_path,
        name: nil,
        production_materials: [11, 19]
      ],
      extra
    )
  end

  defp make_actor do
    identity = %{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    actor_state = %{
      cid: 1001,
      gate: self(),
      identity: identity,
      eye: {0.5, 1.5, -1.0},
      feet: {0.5, 0.0, -1.0},
      life_generation: 1
    }

    player = start_supervised!({Actor, actor_state})

    actor_state
    |> Map.put(:player, player)
    |> Map.put(:refresh, &Actor.tool_context/2)
  end

  @tag :t0
  test "ProfileGate.admit/2 精确拦截已关闭模块与禁用地形编辑，且准备包装无法绕过" do
    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_locked", %{
        modules: %{thermal: false, circuit: false, magic: false, mechanisms: false},
        rules: %{terrain_edit: :disabled}
      })

    assert :ok = ProfileGate.admit(nil, {:settle_trade, "s1", [], %{}})
    assert {:error, :module_disabled} = ProfileGate.admit(profile, {:settle_trade, "s1", [], %{}})
    assert {:error, :module_disabled} = ProfileGate.admit(profile, {:claim_units, 1, [], %{}, 1})

    assert {:error, :module_disabled} =
             ProfileGate.admit(profile, {:prepare_intent, {:spell_intent, %{}, %{}}})

    assert {:error, :module_disabled} =
             ProfileGate.admit(profile, {:mechanism_intent, %{}, %{}})

    assert {:error, :terrain_edit_disabled} =
             ProfileGate.admit(profile, {:production_intent, %{}, %{action: 1}})

    # 合成（action 4）不改地形，仍放行
    assert :ok = ProfileGate.admit(profile, {:production_intent, %{}, %{action: 4}})

    assert {:error, :terrain_edit_disabled} =
             ProfileGate.admit(profile, {:tool_intent, %{}, %{action: 1}})

    # 只读探测 action 0 仍放行
    assert :ok = ProfileGate.admit(profile, {:tool_intent, %{}, %{action: 0}})
    assert :ok = ProfileGate.admit(profile, :world_profile)
  end

  test "启动拒绝非法 WorldProfile", c do
    Process.flag(:trap_exit, true)

    bad_profile = %WorldProfile{
      world_id: "",
      kind: :sandbox,
      profile_revision: 0,
      template: {:flat, %{size_m: 256}},
      modules: %{},
      isolation: %{},
      quota: %{},
      rules: %{},
      movement_profile: nil,
      sim_params: %{}
    }

    assert {:error, {:invalid_world_profile, :invalid_world_id}} =
             World.start_link(base_opts(c, world_profile: bad_profile))
  end

  test "模块禁用时严格忽略全局 Application env，并拒绝经济与主权入口", c do
    prev_thermal = Application.get_env(:voxel_region, :thermal_environment_path)
    prev_liquid = Application.get_env(:voxel_region, :liquid_bounds)

    Application.put_env(:voxel_region, :thermal_environment_path, c.env_path)
    Application.put_env(:voxel_region, :liquid_bounds, {{0, 0, 0}, {16, 16, 16}})

    on_exit(fn ->
      restore_env(:thermal_environment_path, prev_thermal)
      restore_env(:liquid_bounds, prev_liquid)
    end)

    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_minimal", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false}
      })

    w = start_supervised!({World, base_opts(c, world_profile: profile)})

    assert World.world_profile(w) == profile
    state = :sys.get_state(w)
    assert state.world_id == "sbx_minimal"
    assert state.thermal == nil
    assert state.magic == nil
    assert state.liquid_bounds == nil
    assert state.claim_policy == nil

    # 经济与主权模块关闭时在统一入口拒绝
    assert {:error, :module_disabled} =
             World.settle_trade(w, "sbx-trade", [
               %{from: 1001, to: 1002, asset: {:material, 11, 1}}
             ])

    assert {:error, :module_disabled} =
             World.claim_units(w, 1001, {0, 0}, {4, 4})
  end

  test "沙盒 creative_unlimited 支持空背包建造且不产生负余额；inventory 模式拒绝空背包", c do
    actor = make_actor()

    build = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 1,
      tool_id: 1,
      material: 19,
      coord: {2, 1, 0}
    }

    # 1. 隔离沙盒 + 无限创意供料：空背包直接建成功，余额仍为 0
    {:ok, creative_profile} =
      WorldProfile.sandbox_default("sbx_creative", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false}
      })

    w_creative =
      start_supervised!(
        Supervisor.child_spec({World, base_opts(c, world_profile: creative_profile)},
          id: :world_creative
        )
      )

    assert {:ok, seq} = World.production_intent(w_creative, actor, build)
    assert seq >= 1

    assert [%{material: 0}, %{material: 19}] = [
             %{material: 0},
             hd(World.material_snapshot(w_creative, [], [{2, 1, 0}]).probe_occupancy)
           ]

    balances = World.material_balances(w_creative, 1001) |> Map.new(&{&1.material, &1.balance})
    assert Map.get(balances, 19, 0) == 0

    # 2. 对照：关闭无限供料（:inventory）后，空背包建同一格显式返回 :insufficient_material
    inv_root = Path.join(c.root, "inv_world")
    File.mkdir_p!(Path.join(inv_root, "prefabs"))

    {:ok, inv_profile} =
      WorldProfile.sandbox_default("sbx_inventory", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false},
        rules: %{supply_mode: :inventory}
      })

    w_inv =
      start_supervised!(
        Supervisor.child_spec({World, base_opts(c, root: inv_root, world_profile: inv_profile)},
          id: :world_inventory
        )
      )

    assert {:error, :insufficient_material} = World.production_intent(w_inv, actor, build)
  end

  defp restore_env(key, nil), do: Application.delete_env(:voxel_region, key)
  defp restore_env(key, value), do: Application.put_env(:voxel_region, key, value)
end
