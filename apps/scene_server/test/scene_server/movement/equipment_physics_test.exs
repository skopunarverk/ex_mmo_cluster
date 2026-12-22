Code.require_file("body_case.exs", __DIR__)

Code.require_file("../../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
Code.require_file("../../../../voxel_region/test/item_case.exs", __DIR__)

defmodule SceneServer.Movement.EquipmentPhysicsTest do
  use SceneServer.Movement.BodyCase, async: false
  use VoxelRegion.ItemCase, async: false

  test "保暖、三部位冲击、非浸没正向隔热", %{body_store: store} do
    st = healthy_player(store)
    st = %{st | climate: %{"ambient_kelvin" => 255.0, "climate_zones" => []}}

    data =
      Path.expand(
        "../../../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
        __DIR__
      )
      |> File.read!()
      |> Jason.decode!()

    catalog =
      MmoContracts.Items.compile_catalog(
        MmoContracts.Items.default_raw_items(),
        Map.new(data["materials"], &{&1["material_id"], &1}),
        MapSet.new(data["tags"], & &1["id"]),
        MapSet.new(["sword"])
      )

    mods =
      MmoContracts.Equipment.derive_sheet(catalog, %{
        head: {8, [{"lining", 19}]},
        chest: {9, [{"plate", 24}]},
        hands: {10, [{"lining", 19}]},
        legs: {11, [{"plate", 24}]},
        feet: {12, [{"sole", 19}]},
        accessory: {13, [{"core", 11}]},
        main_hand: {1, [{"head", 11}]}
      })
      |> MmoContracts.Equipment.mods()

    {:reply, :ok, dressed} = Player.handle_call({:set_equipment_mods, mods}, nil, st)
    assert [{11, speed, _} | _] = dressed.movement_scales
    assert speed == mods.move_speed_factor and speed < 1.0
    assert mods.contact_heat_factor < 0.5
    {:noreply, bare} = Player.handle_info(:body_tick, st)
    {:noreply, warm} = Player.handle_info(:body_tick, dressed)
    assert st.body.skin_k - warm.body.skin_k < (st.body.skin_k - bare.body.skin_k) * 0.6

    assert Enum.reduce(1..90, {st.body, dressed.body}, fn _, {b, d} ->
             inputs = %{air_k: 255.0, q_j: 0.0}
             {b, _} = Body.Repair.tick(b, 1.0, inputs, 1.0)

             {d, _} =
               Body.Repair.tick(
                 d,
                 1.0,
                 Map.put(inputs, :clothing_m2_k_per_w, mods.clothing_m2_k_per_w),
                 1.0
               )

             {b, d}
           end)
           |> then(fn {b, d} -> d.core_k > b.core_k end)

    {_, a} =
      Body.Repair.tick(
        st.body,
        1.0,
        %{q_j: 0.0, air_k: 255.0, clothing_m2_k_per_w: mods.clothing_m2_k_per_w},
        1.0
      )

    stored =
      Enum.sum_by(Body.nodes(), fn {k, c, _, _, _} ->
        c * (Map.fetch!(warm.body, k) - Map.fetch!(st.body, k))
      end)

    assert_in_delta stored, a.stored_j, 1.0e-7

    for part <- [:head, :torso, :legs] do
      hit = %{
        key: {1, 1},
        bypass_harm: true,
        actor: %{cid: 10, identity: st.identity, life_generation: 1},
        target: %{life_generation: st.life_generation, identity: st.identity, id: st.id},
        q_j: 0.0,
        mechanical: %{energy_j: 4000.0, part: part}
      }

      tool = %{
        key: MmoContracts.Action.key(st.identity, 2),
        actor: %{cid: 10, identity: st.identity, life_generation: 1},
        target: hit.target,
        bypass_harm: true,
        part: part,
        request_id: 2,
        impact: %{energy_j: 4000.0, contact_kind: :blunt, impulse_ns: 0.0}
      }

      for hit <- [hit, tool] do
        depth = fn state ->
          {:reply, {:ok, _}, next} = Player.handle_call({:receive_effect, hit}, nil, state)
          next.body.traumas[part].depth
        end

        assert depth.(dressed) < depth.(st)
      end
    end

    for {q, wet} <- [{100.0, 0.0}, {100.0, 0.5}, {-100.0, 0.0}] do
      step = %{q_j: q, tissue_j: q, immersed: wet, max_contact_k: nil, sole_k: nil, seq: 1}
      {:noreply, next} = Player.handle_info({:body_heat, step}, dressed)
      assert next.body_heat.q_j == q
      assert next.body_heat.tissue_j == q
      assert next.body_exchange_j == q
    end
  end

  test "真实 World 热域与 Player 多段等账，隔热降低热端流入", ctx do
    world = start_supervised!({World, world_opts(ctx.root, ctx.catalog, ctx.env)})
    :ok = TestSupport.activate_simulation(world, {{-2, 0, -2}, {9, 4, 9}})
    {:ok, _} = World.apply_edit(world, :operator, {3, 0, 3}, 11)

    :ok =
      World.thermal_experiment(
        world,
        heat_fixture(ctx.root, {3, 0, 3}, 10_000_000.0, 5_000_000.0)
      )

    send(world, :thermal_commit)

    {:ok, _} =
      World.material_supply(world, 20, "gloves", %{
        19 => 8 * @micro,
        11 => 8 * @micro,
        24 => 8 * @micro
      })

    slots = [{"lining", 19}]
    {:ok, _} = World.craft_item(world, actor(20), %{item_id: 10, slots: slots})
    {:ok, sheet} = World.equip_item(world, 20, :hands, 10, slots)
    st = Map.put(healthy_player(ctx.body_store), :authority_ref, self())

    {_, powers} =
      Enum.reduce(
        [1.0, sheet.contact_heat_factor, sheet.contact_heat_factor, 1.0],
        {st, []},
        fn factor, {st, acc} ->
          mods = %{st.equipment_mods | contact_heat_factor: factor}

          {:reply, :ok, st} =
            Player.handle_call({:set_equipment_mods, mods}, nil, Map.delete(st, :authority_ref))

          {:noreply, st} = Player.handle_info(:body_tick, Map.put(st, :authority_ref, self()))
          assert_receive {:body_contact, 20, _, contact}
          send(world, {:body_contact, 20, self(), contact})
          send(world, :thermal_commit)
          assert_receive {:body_heat, first}, 5000
          ref = make_ref()
          World.body_detach(world, 20, self(), ref)
          heats = drain(ref, [first])

          state =
            Enum.reduce(heats, st, fn h, s ->
              {:noreply, next} = Player.handle_info({:body_heat, h}, s)

              assert_in_delta next.body.tissue_k +
                                next.body_heat.tissue_j / Body.tissue_capacity_j_per_k(),
                              h.tissue_k,
                              1.0e-7

              next
            end)

          ledger = TestSupport.observe(world, [20], {{-1, -1, -1}, {1, 1, 1}}).thermal
          assert ledger.body_exchange_j == state.body_exchange_j

          {body, a} =
            Body.Repair.tick(state.body, 1.0, Map.merge(state.body_heat, %{air_k: 293.15}), 1.0)

          stored =
            Enum.sum_by(Body.nodes(), fn {k, c, _, _, _} ->
              c * (Map.fetch!(body, k) - Map.fetch!(state.body, k))
            end) + Body.tissue_capacity_j_per_k() * (body.tissue_k - state.body.tissue_k)

          assert_in_delta stored, a.stored_j, 1.0e-7
          # 归一到该段温差与时长，允许热源和组织块温度随模拟演进。
          g =
            Enum.sum_by(heats, & &1.q_j) /
              Enum.sum_by(heats, &(&1.dt_s * (&1.sole_k - &1.tissue_k)))

          {state, [g | acc]}
        end
      )

    [bare, h1, h2, bare2] = powers
    assert min(bare, bare2) > 1.5 * max(h1, h2)
  end

  defp drain(ref, acc) do
    receive do
      {:body_detached, ^ref} -> Enum.reverse(acc)
      {:body_heat, h} -> drain(ref, [h | acc])
    after
      5000 -> flunk("未收到摘离确认")
    end
  end
end
