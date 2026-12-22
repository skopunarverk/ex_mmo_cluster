Code.require_file("item_case.exs", __DIR__)

defmodule VoxelRegion.WorldEquipmentTest do
  use VoxelRegion.ItemCase, async: false

  setup_all do
    MmoTest.Database.start!()
    on_exit(&reset_assets/0)
  end

  setup do: reset_assets()

  defp reset_assets do
    Ecto.Adapters.SQL.query!(
      DataService.Repo,
      """
      TRUNCATE TABLE character_asset_receipts, character_materials, character_items,
                     character_loadouts, prefab_license_holders, prefab_licenses
      RESTART IDENTITY CASCADE
      """,
      []
    )

    :ok
  end

  test "锻造八槽、归零、日志与页恢复", %{root: root, catalog: catalog, env: env} do
    # 发布目录缺少 items 键时走正式默认目录。
    data = catalog |> File.read!() |> Jason.decode!()
    File.write!(catalog, Jason.encode!(Map.put(data, "items", [])))
    explicit = VoxelRegion.Damage.load(catalog)
    assert explicit.items.list == []
    assert explicit.raw_bytes == File.read!(catalog)
    assert explicit.digest == :crypto.hash(:sha256, explicit.raw_bytes)
    File.write!(catalog, Jason.encode!(Map.delete(data, "items")))
    assert length(VoxelRegion.Damage.load(catalog).items.list) == 17
    opts = world_opts(root, catalog, env)
    w = start_supervised!({World, opts})
    :ok = TestSupport.activate_simulation(w, {{-2, -2, -2}, {12, 12, 12}})
    a = actor(1001, {3.5, 2.5, 2.5})
    assert {:error, :insufficient_item} = World.equip_item(w, 1001, :main_hand, 1, [{"head", 11}])

    {:ok, _} =
      World.material_supply(w, 1001, "equipment", %{
        11 => 100 * @micro,
        19 => 100 * @micro,
        24 => 100 * @micro
      })

    {:ok, _} = World.apply_edit(w, :operator, {4, 2, 2}, 24)
    :ok = World.thermal_experiment(w, heat_fixture(root, {4, 2, 2}, 200_000_000.0, 400_000_000.0))
    send(w, :thermal_commit)

    for {id, k, m, slot} <- [
          {1, "head", 11, :main_hand},
          {7, "frame", 19, :off_hand},
          {8, "lining", 19, :head},
          {9, "plate", 24, :chest},
          {10, "lining", 19, :hands},
          {11, "plate", 24, :legs},
          {12, "sole", 19, :feet},
          {13, "core", 11, :accessory}
        ] do
      req = %{item_id: id, slots: [{k, m}], station_coord: {4, 2, 2}}
      assert {:ok, _} = craft(w, a, req, 40)
      assert {:ok, _} = World.equip_item(w, 1001, slot, id, req.slots)
    end

    assert {:error, :wrong_slot} = World.equip_item(w, 1001, :head, 1, [{"head", 11}])
    sheet = World.equipment_state(w, 1001)
    assert length(sheet.slots) == 8
    assert length(World.item_balances(w, 1001)) == 8

    assert {:ok, _} =
             craft(w, a, %{item_id: 2, slots: [{"head", 24}], station_coord: {4, 2, 2}}, 40)

    assert {:ok, _} = World.apply_edit(w, :operator, {3, 2, 4}, 11)
    assert sheet.mining_power == 36.0
    assert_in_delta pick_damage(w, a, 1), sheet.mining_power - 8, 1.0e-6
    assert {:ok, bag} = World.unequip_item(w, 1001, :main_hand)
    assert_in_delta bag.mining_power, 79.11, 1.0e-6
    assert_in_delta pick_damage(w, a, 2), bag.mining_power - 8, 1.0e-6
    assert {:ok, ^sheet} = World.equip_item(w, 1001, :main_hand, 1, [{"head", 11}])
    stop_supervised!(World)
    w = start_supervised!({World, opts})
    assert World.equipment_state(w, 1001) == sheet

    {:ok, _} =
      CharacterServer.Economy.settle(%{
        settlement_id: "last",
        kind: "p2p_trade",
        scene_id: 1,
        transfers: [%{from: 1001, to: 1002, asset: {:item, 1, [{"head", 11}], 1}}]
      })

    after_trade = World.equipment_state(w, 1001)
    assert after_trade.mining_power == bag.mining_power
    refute Enum.any?(after_trade.slots, &(&1.slot == 1))
    assert {:ok, left} = World.unequip_item(w, 1001, :head)
    assert length(left.slots) == 6
    :ok = World.compact(w)
    stop_supervised!(World)
    w = start_supervised!({World, opts})
    assert World.equipment_state(w, 1001) == left
    assert {:ok, %{slots: []}} = World.unequip_all(w, 1001)
  end

  test "恢复后写回失效引用，旧目录恢复时不复活；背包镐与面板同口径", ctx do
    opts = world_opts(ctx.root, ctx.catalog, ctx.env)
    raw = File.read!(ctx.catalog)
    data = Jason.decode!(raw)
    w = start_supervised!({World, opts})
    {:ok, _} = World.material_supply(w, 1001, "tools", %{11 => 32 * @micro, 19 => 16 * @micro})
    slots = [{"head", 11}]
    {:ok, _} = World.craft_item(w, actor(1001), %{item_id: 1, slots: slots})
    assert World.equipment_state(w, 1001).mining_power == 36.0
    {:ok, _} = World.equip_item(w, 1001, :main_hand, 1, slots)
    stop_supervised!(World)
    [pick | rest] = data["items"]

    File.write!(
      ctx.catalog,
      Jason.encode!(Map.put(data, "items", [Map.put(pick, "equip_slot", nil) | rest]))
    )

    w = start_supervised!({World, opts})
    assert World.equipment_state(w, 1001).slots == []
    stop_supervised!(World)
    File.write!(ctx.catalog, raw)
    w = start_supervised!({World, opts})
    assert World.equipment_state(w, 1001).slots == []
  end

  defp pick_damage(w, actor, seq) do
    actor = %{actor | received_us: seq * 1_000_000}

    query = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      tool_id: 1
    }

    assert {:ok, target} = World.tool_intent(w, actor, query)

    attack =
      Map.merge(
        %{query | action: 1},
        Map.take(target, [:micro, :incarnation, :owner, :material])
      )

    assert {:ok, _} = World.tool_intent(w, actor, attack)
    assert {:ok, remaining} = World.tool_intent(w, actor, query)
    target.hp - remaining.hp
  end

  defp craft(w, a, req, n) do
    case World.craft_item(w, a, req) do
      {:error, {:station_too_cold, _, _}} when n > 0 ->
        send(w, :thermal_commit)
        assert Enum.any?(1..1000, fn _ -> TestSupport.simulation_settled?(w) end)
        craft(w, a, req, n - 1)

      result ->
        result
    end
  end
end
