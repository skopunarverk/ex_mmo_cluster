Code.require_file("item_case.exs", __DIR__)

defmodule VoxelRegion.WorldConsumablesTest do
  use VoxelRegion.ItemCase, async: false

  test "制作、拒绝、只扣一件，日志恢复库存和未交付收据", ctx do
    opts =
      Keyword.put(
        world_opts(ctx.root, ctx.catalog, ctx.env),
        :world_profile,
        VoxelRegion.TestSupport.isolated_profile()
      )

    w = start_supervised!({World, opts})
    assert {:error, :not_consumable} = World.consume_item(w, 1001, 1, [{"head", 11}])
    assert {:error, :invalid_item_slots} = World.consume_item(w, 1001, 14, [{"head", 11}])
    assert {:error, :insufficient_item} = World.consume_item(w, 1001, 14, [])
    {:ok, _} = World.material_supply(w, 1001, "herbs", %{36 => 8 * @micro, 21 => 8 * @micro})
    assert {:ok, _} = World.craft_item(w, actor(1001), %{item_id: 14, slots: [], count: 2})
    assert {:ok, spec} = World.inspect_consumable(w, 14, [])

    assert {:error, :consumable_changed} =
             World.consume_item(w, 1001, 14, [], %{spec | duration_s: 1.0})

    assert {:ok, %{seq: seq, item_id: 14, slots: [], consumable: ^spec, remaining_count: 1}} =
             World.consume_item(w, 1001, 14, [])

    stop_supervised!(World)
    w = start_supervised!({World, opts})
    assert [%{item_id: 14, count: 1}] = World.item_balances(w, 1001)
    assert World.seq(w) >= seq
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, {{0, 0, 0}, {1, 1, 1}}, self(), ref, false)

    assert_receive {:canonical_snapshot, ^ref,
                    %{food_receipts: %{1001 => %{^seq => %{consumable: ^spec}}}}},
                   5000

    assert {:ok, %{remaining_count: 0}} = World.consume_item(w, 1001, 14, [])
    assert World.item_balances(w, 1001) == []
    assert {:error, :insufficient_item} = World.consume_item(w, 1001, 14, [])
  end
end
