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
        base = %{
          material_id: id,
          max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
          defense: 2.0,
          tags: [],
          responses: [%{action: "damage", multiplier: 1.0}]
        }

        case id do
          20 ->
            Map.merge(base, %{
              heat_capacity_per_macro: 2.0e6,
              thermal_conductivity: 2.0,
              heat_resistance_kelvin: 1000.0,
              phase_peer_material_id: 21,
              phase_transition_kelvin: 273.15,
              latent_heat_per_macro_j: 3.0e8
            })

          21 ->
            Map.merge(base, %{
              heat_capacity_per_macro: 4.18e6,
              thermal_conductivity: 0.6,
              heat_resistance_kelvin: 1000.0,
              phase_peer_material_id: 20,
              phase_transition_kelvin: 273.15,
              latent_heat_per_macro_j: 3.0e8
            })

          _ ->
            base
        end
      end

    catalog = %{
      schema_version: 1,
      items: [],
      tags: [%{id: "damage"}, %{id: "circuit.toggle"}],
      materials: materials,
      liquid: %{
        "step_seconds" => 0.2,
        "gravity_units_per_step" => 128,
        "side_units_per_step" => 64,
        "side_threshold_units" => 0
      },
      tools: [
        %{
          id: "pickaxe",
          tool_id: 1,
          action: "damage",
          power: 50.0,
          range_macro: 8.0,
          interval_seconds: 0.1
        },
        %{
          id: "circuit.toggle",
          tool_id: 7,
          action: "circuit.toggle",
          power: 1.0,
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
        production_materials: [11, 19, 20, 21]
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
      life_generation: 1,
      tick_us: 500_000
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

    assert :ok = ProfileGate.admit(nil, {:set_prefab_license, %{}, <<0::256>>, :public_free, 0})

    assert {:error, :module_disabled} =
             ProfileGate.admit(profile, {:set_prefab_license, %{}, <<0::256>>, :public_free, 0})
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

  test "关闭魔法时拒绝进图补满，异步投递不提交也不推送余额", c do
    {:ok, profile} = WorldProfile.sandbox_default("sbx_no_magic", %{modules: %{magic: false}})
    world = start_supervised!({World, base_opts(c, world_profile: profile)})
    identity = %{session_epoch: 1, scene_id: 1, scene_epoch: 1}
    episode = "map_entry:join:1001:1"
    seq = World.seq(world)

    assert {:error, :module_disabled} =
             ProfileGate.admit(profile, {:caster_map_entry, 1001, episode, self(), identity})

    World.caster_map_entry(world, 1001, episode, self(), identity)
    assert World.seq(world) == seq
    refute_receive {:mmo_voxel_bytes, ^identity, <<0x83, _::binary>>}, 0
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

    {:ok, valid_profile} = WorldProfile.sandbox_default("sbx_a")

    assert {:error, {:invalid_world_profile, :world_id_mismatch}} =
             World.start_link(base_opts(c, world_id: "sbx_b", world_profile: valid_profile))
  end

  test "模块禁用时严格忽略全局 Application env 与主世界钩子，并拒绝经济/主权/异步施法入口", c do
    prev_thermal = Application.get_env(:voxel_region, :thermal_environment_path)
    prev_liquid = Application.get_env(:voxel_region, :liquid_bounds)
    prev_guard = Application.get_env(:voxel_region, :voxel_edit_guard_fn)
    prev_commit = Application.get_env(:voxel_region, :on_voxels_committed_fn)

    Application.put_env(:voxel_region, :thermal_environment_path, c.env_path)
    Application.put_env(:voxel_region, :liquid_bounds, {{0, 0, 0}, {16, 16, 16}})
    Application.put_env(:voxel_region, :voxel_edit_guard_fn, fn _, _, _ -> raise("leak") end)

    Application.put_env(:voxel_region, :on_voxels_committed_fn, fn _, _, _, _ -> raise("leak") end)

    on_exit(fn ->
      restore_env(:thermal_environment_path, prev_thermal)
      restore_env(:liquid_bounds, prev_liquid)
      restore_env(:voxel_edit_guard_fn, prev_guard)
      restore_env(:on_voxels_committed_fn, prev_commit)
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
    assert state.voxel_edit_guard_fn == nil
    assert state.on_voxels_committed_fn == nil

    # 经济与主权模块关闭时在统一入口拒绝
    assert {:error, :module_disabled} =
             World.set_prefab_license(w, %{cid: 1001}, <<0::256>>, :public_free, 0)

    assert {:error, :module_disabled} =
             World.claim_units(w, 1001, {0, 0}, {4, 4})

    # 异步 {:player_spell_request, ...} 同样被 ProfileGate 拦截（不绕过）
    ref = make_ref()
    send(w, {:player_spell_request, ref, {self(), ref}, {:quote_cast, %{}, %{}, %{}}})
    assert_receive {^ref, {:error, :module_disabled}}, 1_000
  end

  test "modules.circuit: false 在热模块开启时仍显式拦截 circuit.toggle 工具操作", c do
    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_no_circuit", %{
        modules: %{thermal: true, circuit: false, magic: false, liquid: false}
      })

    w = start_supervised!({World, base_opts(c, world_profile: profile)})
    assert {:ok, _} = World.apply_edit(w, :operator, {0, 1, 1}, 11)

    actor = Map.merge(make_actor(), %{received_us: 500_000, tick_us: 500_000, clock_node: node()})

    query = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 0,
      tool_id: 7,
      granularity: 0,
      material: 11,
      owner: {0, 0},
      incarnation: 0,
      micro: {0, 8, 8},
      direction: {0.0, 0.0, 1.0}
    }

    assert {:ok, target} = World.tool_intent(w, actor, query)

    toggle_req =
      query
      |> Map.merge(Map.take(target, [:micro, :incarnation, :owner, :material]))
      |> Map.merge(%{action: 1, request_id: 2, client_intent_seq: 2})

    assert {:error, :module_disabled} = World.tool_intent(w, actor, toggle_req)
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

    assert [%{material: 19}] =
             World.material_snapshot(w_creative, [], [{2, 1, 0}]).probe_occupancy

    # P0-1 回归：空背包创意放置相变材料（冰 20）不除零崩溃且余额保持 0
    ice_build = %{build | request_id: 2, client_intent_seq: 2, material: 20, coord: {3, 1, 0}}
    assert {:ok, seq2} = World.production_intent(w_creative, actor, ice_build)
    assert seq2 > seq

    assert [%{material: 20}] =
             World.material_snapshot(w_creative, [], [{3, 1, 0}]).probe_occupancy

    balances = World.material_balances(w_creative, 1001) |> Map.new(&{&1.material, &1.balance})
    assert Map.get(balances, 19, 0) == 0
    assert Map.get(balances, 20, 0) == 0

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
