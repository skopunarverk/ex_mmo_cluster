defmodule VoxelRegion.CatalogMiningHardnessEvolutionTest do
  # 只测试：五档采掘硬度分层（max_hp_per_macro / defense）与洗矿核心材料（ore.sort sluice_core_materials）
  # 从清岚线上 d895178a 在线升级到采掘改版 e40a3260 的兼容性、
  # 存量受损行 HP 按比例重标与冷启动恢复；相态热参数与其它受保护字段的守卫保持不变。
  use ExUnit.Case, async: false
  @moduletag :t0
  alias VoxelRegion.{Damage, ParameterEvolution, World}
  alias VoxelRegion.TestSupport.{Actor, Log, Source, WorldClock}

  @playable Path.expand("../../../../Voxim/Content/Voxel/Properties/Playable/Published", __DIR__)
  @qinglan_prev "d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199"
  # 804e87ac 的清岚目录原始字节。后续弱电改版变更了持久储能容量，须分别验证热切成功和拒绝。
  @hardness Path.expand(
              "fixtures/qinglan_migration/e40a32605480e1b4b0054440c99f8c3778d1300f8d40f60379f8a3321ea260a2.json",
              __DIR__
            )
  @qinglan_curr Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__)
  @ice 20
  @dirt 7
  @stone 11
  @iron_ore 17
  @pick 1

  test "d895178a upgrades cleanly to e40a3260; phase & tool guards stay" do
    old = Damage.load(Path.join(@playable, @qinglan_prev <> ".json"))
    new = Damage.load(@hardness)
    assert Base.encode16(old.source_digest, case: :lower) == @qinglan_prev

    assert Base.encode16(new.digest, case: :lower) ==
             "e40a32605480e1b4b0054440c99f8c3778d1300f8d40f60379f8a3321ea260a2"

    assert ParameterEvolution.compatible?(old, new)

    deployed = Damage.load(@qinglan_curr)

    assert Base.encode16(deployed.digest, case: :lower) ==
             "84b5b33305fae5db0a55a9e70166e312d2a3ea23cfde1531612fcfa8b921d8f0"

    refute ParameterEvolution.compatible?(old, deployed)
    refute ParameterEvolution.compatible?(new, deployed)

    # 相态材料（冰）的相变热力学参数与工具射程仍严格禁止在线修改。
    refute ParameterEvolution.compatible?(
             new,
             put_in(new.materials[@ice]["phase_transition_kelvin"], 250.0)
           )

    refute ParameterEvolution.compatible?(new, put_in(new.tools[@pick]["range_macro"], 99))
  end

  test "rescale_hardness preserves damaged HP ratio and updates defense on live damage rows" do
    old = Damage.load(Path.join(@playable, @qinglan_prev <> ".json"))
    new = Damage.load(@qinglan_curr)
    old_ore = old.materials[@iron_ore]
    new_ore = new.materials[@iron_ore]
    assert old_ore["max_hp_per_macro"] == 100
    assert new_ore["max_hp_per_macro"] == 160
    assert old_ore["defense"] == 8
    assert new_ore["defense"] == 24

    row = %{
      granularity: 0,
      micro: {8, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: @iron_ore,
      hp: 40.0,
      max_hp: 100.0,
      defense: 8.0,
      digest: old.digest,
      seq: 1,
      request_id: 0,
      flags: 0
    }

    key = Damage.key(row)
    rescaled = ParameterEvolution.rescale_hardness(%{key => row}, old, new)
    updated = Map.fetch!(rescaled, key)

    assert_in_delta updated.max_hp, 160.0, 1.0e-6
    assert_in_delta updated.hp, 64.0, 1.0e-6
    assert_in_delta updated.defense, 24.0, 1.0e-6
  end

  test "World.publish_parameters upgrades live world from d895178a to e40a3260 and cold-restarts cleanly" do
    dir =
      Path.join(System.tmp_dir!(), "voxim_hardness_evol_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    old_path = Path.join(@playable, @qinglan_prev <> ".json")
    old_cat = Damage.load(old_path)
    new_cat = Damage.load(@hardness)
    clock = start_supervised!({WorldClock, 0})

    w =
      start_supervised!(
        {World,
         [
           source: Source,
           world_profile: VoxelRegion.TestSupport.isolated_profile(),
           log: Log,
           clock: {WorldClock, clock},
           root: dir,
           observer: self(),
           name: nil,
           property_catalog_path: old_path,
           production_materials: [@dirt, @stone]
         ]},
        id: :evol_old
      )

    # 放置一块泥土（d895178a hp=100 def=8 -> e40a3260 hp=50 def=2）并用镐造成部分损伤
    assert {:ok, _} = World.apply_edits(w, [{{0, 0, 0}, @dirt}])

    a = %{
      cid: 1001,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {0.5, 1.5, 0.5},
      tick_us: 16_667
    }

    a = Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))

    q = %{
      request_id: 2,
      client_intent_seq: 2,
      logical_scene_id: 1,
      action: 0,
      tool_id: @pick,
      direction: {0.0, -1.0, 0.0},
      micro: {4, 4, 4},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    {:ok, target} = World.tool_intent(w, a, q)
    r = Map.merge(q, Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    {:ok, _} =
      World.tool_intent(w, Map.merge(a, %{received_us: 2_000_000, clock_node: node()}), %{
        r
        | action: 1
      })

    [before_row] = Map.values(:sys.get_state(w).damage)
    assert before_row.material == @dirt
    assert before_row.hp < before_row.max_hp
    old_ratio = before_row.hp / before_row.max_hp

    assert {:error, :property_version_in_use} =
             World.publish_parameters(w, @qinglan_curr, old_cat.digest)

    assert :sys.get_state(w).properties.digest == old_cat.digest
    assert :ok = World.publish_parameters(w, @hardness, old_cat.digest)
    after_state = :sys.get_state(w)
    assert after_state.properties.digest == new_cat.digest
    [after_row] = Map.values(after_state.damage)
    assert after_row.digest == new_cat.digest
    assert_in_delta after_row.max_hp, 50.0, 1.0e-6
    assert_in_delta after_row.hp / after_row.max_hp, old_ratio, 1.0e-6
    assert_in_delta after_row.defense, 2.0, 1.0e-6

    :ok = stop_supervised(:evol_old)

    # 冷启动直接以 e40a3260 恢复成功
    w2 =
      start_supervised!(
        {World,
         [
           source: Source,
           world_profile: VoxelRegion.TestSupport.isolated_profile(),
           log: Log,
           clock: {WorldClock, clock},
           root: dir,
           observer: self(),
           name: nil,
           property_catalog_path: @hardness,
           production_materials: [@dirt, @stone]
         ]},
        id: :evol_new
      )

    assert :sys.get_state(w2).properties.digest == new_cat.digest
    [reloaded_row] = Map.values(:sys.get_state(w2).damage)
    assert reloaded_row.digest == new_cat.digest
    assert_in_delta reloaded_row.max_hp, 50.0, 1.0e-6
    assert_in_delta reloaded_row.defense, 2.0, 1.0e-6
    :ok = stop_supervised(:evol_new)
  end
end
