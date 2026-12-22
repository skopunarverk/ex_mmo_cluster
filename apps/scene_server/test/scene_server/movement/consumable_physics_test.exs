Code.require_file("body_case.exs", __DIR__)

defmodule SceneServer.Movement.ConsumablePhysicsTest do
  use SceneServer.Movement.BodyCase, async: true
  alias MmoContracts.{Consumables, Items, Session}
  alias SceneServer.Body.Snapshot

  defp spec(id),
    do:
      Items.default_catalog()
      |> Enum.at(id - 1)
      |> Map.fetch!("consumable")
      |> Consumables.compile!()

  defp apply_item(s, key, spec) do
    {:reply, {:ok, _}, next} =
      Player.handle_call({:apply_consumable, s.identity, key, spec}, nil, s)

    next
  end

  defp tick(s) do
    {:noreply, next} = Player.handle_info(:body_tick, s)
    next
  end

  test "促愈有实际消耗，收据去重，冷却、到期、死亡与离线恢复", ctx do
    st = healthy_player(ctx.body_store)
    st = %{st | body: Body.mechanical_impact(st.body, %{part: :torso, energy_j: 2500.0})}
    salve = %{spec(14) | duration_s: 2.0}
    used = apply_item(st, 10, salve)

    assert {:reply, {:error, :cooldown}, _} =
             Player.handle_call({:can_use_consumable, st.identity, "herbal_heal"}, nil, used)

    eta = fn s ->
      {:reply, {:ok, %{body: report}}, _} = Player.handle_call({:hit_context, s.id}, nil, s)

      {_, _, _, left} =
        Enum.find(report.injuries, fn {tag, _, _, _} ->
          String.starts_with?(tag, "trauma.mechanical")
        end)

      left
    end

    assert_in_delta eta.(used) * 2, eta.(st), 1.0e-8
    fast = tick(used)
    slow = tick(st)
    assert fast.body.traumas.torso.heal > slow.body.traumas.torso.heal
    assert fast.body.protein_g < slow.body.protein_g
    assert fast.body.reserve_j < slow.body.reserve_j
    assert apply_item(fast, 10, salve).active_buffs == fast.active_buffs
    assert {:body, 5, _} = :erlang.binary_to_term(Snapshot.encode(fast))
    saved = Snapshot.take(fast)
    assert Snapshot.decode!(Snapshot.encode(fast)) == saved
    corrupted = put_in(saved, [:active_buffs, "herbal_heal", :remaining_s], 10.0)
    assert_raise ArgumentError, fn -> Snapshot.decode!(Snapshot.encode(corrupted)) end
    old = Map.drop(saved, [:active_buffs, :consumable_cooldowns, :body_repair])
    assert Snapshot.decode!(:erlang.term_to_binary({:body, 3, old})) == old

    assert {:reliable, _, :control, %Session.ActiveEffectsState{effects: [%{remaining_s: 1.0}]}} =
             receive_effects()

    expired = tick(fast)
    assert expired.active_buffs == %{}
    assert eta.(expired) > eta.(fast) * 1.9
    assert expired.consumable_cooldowns["herbal_heal"] == 28.0
    assert {:reliable, _, :control, %Session.ActiveEffectsState{effects: []}} = receive_effects()
    revived = tick(%{fast | body: %{fast.body | status: :dead}})
    assert revived.active_buffs == %{} and revived.consumable_cooldowns == %{}
    assert {:reliable, _, :control, %Session.ActiveEffectsState{effects: []}} = receive_effects()
  end

  defp receive_effects do
    assert_receive {:reliable, _, :control, %Session.ActiveEffectsState{request_id: 0}} = message
    message
  end

  test "热汤营养和热账、宁神清恍惚、耐火和分部位护甲", ctx do
    st = healthy_player(ctx.body_store)
    st = %{st | body: %{st.body | protein_g: 10.0, reserve_j: 0.0, daze_s: 15.0}}
    fed = apply_item(st, 1, spec(15))
    assert fed.body.protein_g == 28.0 and fed.body.reserve_j > 0
    assert apply_item(fed, 1, spec(15)).body == fed.body

    Enum.reduce(1..5, fed, fn _, s ->
      next = tick(s)

      {_, a} =
        Body.Repair.tick(
          s.body,
          1.0,
          %{q_j: 0.0, air_k: 293.15, clothing_m2_k_per_w: 2.2 * 0.155},
          1.0
        )

      assert_in_delta Body.heat_content_j(next.body) - Body.heat_content_j(s.body),
                      a.stored_j,
                      1.0e-6

      next
    end)

    warm = tick(fed)
    assert warm.body.skin_k > tick(st).body.skin_k

    {_, account} =
      Body.Repair.tick(
        fed.body,
        1.0,
        %{q_j: 0.0, air_k: 293.15, clothing_m2_k_per_w: 2.2 * 0.155},
        1.0
      )

    assert_in_delta Body.heat_content_j(warm.body) - Body.heat_content_j(fed.body),
                    account.stored_j,
                    1.0e-6

    clear = apply_item(warm, 2, spec(17))
    assert clear.body.daze_s == 0.0
    protected = apply_item(Map.put(clear, :authority_ref, self()), 3, spec(16))
    assert_receive {:body_contact, 20, _, %{contact_heat_factor: 0.75}}
    assert_receive {:body_coherence, 20, _, 1.0, _, _}

    hit = %{
      key: {1, 1},
      bypass_harm: true,
      actor: %{cid: 10, identity: st.identity, life_generation: 1},
      target: %{life_generation: st.life_generation, identity: st.identity, id: st.id},
      q_j: 0.0,
      mechanical: %{part: :torso, energy_j: 4000.0}
    }

    depth = fn s ->
      {:reply, {:ok, _}, next} = Player.handle_call({:receive_effect, hit}, nil, s)
      next.body.traumas.torso.depth
    end

    assert depth.(protected) < depth.(clear)
  end

  test "预检在死亡、未就绪、移交期和容量上限明确拒绝", ctx do
    s = healthy_player(ctx.body_store)
    active = for i <- 1..16, into: %{}, do: {Integer.to_string(i), spec(14)}

    for {state, error} <- [
          {%{s | ready: false}, :invalid_state},
          {%{s | transfer: :requested}, :transfer_in_progress},
          {%{s | body: %{s.body | status: :dead}}, :dead},
          {%{s | active_buffs: active}, :too_many_effects}
        ] do
      assert {:reply, {:error, ^error}, ^state} =
               Player.handle_call({:can_use_consumable, s.identity, spec(14)}, nil, state)
    end

    instant = %{spec(17) | duration_s: 0.0, clear_weakness: true}
    st = %{s | body: %{s.body | weak_s: 5.0}}
    next = apply_item(st, 1, instant)
    assert next.body.weak_s == 0.0 and next.active_buffs == %{}
    assert next.consumable_cooldowns["clarity_tonic"] == 20.0
  end

  test "预留中的移交等待原收据；重放不再吸收，预留不进入目标", ctx do
    s = healthy_player(ctx.body_store)
    from = {self(), make_ref()}
    broth = spec(15)

    {:reply, {:ok, token}, held} =
      Player.handle_call({:reserve_consumable, s.identity, 12, broth}, from, s)

    {:reply, {:error, :consumable_pending}, ^held} =
      Player.handle_call({:reserve_consumable, s.identity, 13, broth}, from, held)

    {:noreply, waiting} =
      Player.handle_call({:seal, s.identity}, from, %{held | transfer: :requested})

    receipt = %{reservation: token, seq: 24, consumable: broth}
    {:reply, :ok, done} = Player.handle_call({:commit_consumable, token, receipt}, from, waiting)
    assert done.consumable_reservation == nil

    assert {:reply, :ok, ^done} =
             Player.handle_call({:commit_consumable, token, receipt}, from, done)

    assert {:reply, {:error, :stale_reservation}, ^done} =
             Player.handle_call({:commit_consumable, token, %{receipt | seq: 25}}, from, done)

    assert_receive {:resume_consumable_seal, ^from} = resume
    {:noreply, _} = Player.handle_info(resume, done)
    tag = elem(from, 1)
    assert_receive {^tag, {:ok, cut}}
    assert cut.active_buffs["warm_broth"].remaining_s == 300.0
    refute Map.has_key?(cut, :consumable_reservation)
    assert cut.body.fat_reserve_j == s.body.fat_reserve_j + 1_200_000.0
  end

  test "跨 Scene 封存和导入原样携带定时效果", ctx do
    source = apply_item(healthy_player(ctx.body_store), 1, spec(15))
    ref = make_ref()

    {:noreply, _} =
      Player.handle_call({:seal, source.identity}, {self(), ref}, %{source | transfer: :requested})

    assert_receive {^ref, {:ok, cut}}

    {:ok, target} =
      Player.init(Keyword.merge(opts(ctx.body_store), import: cut, tail: [], tick: 10))

    assert target.active_buffs == source.active_buffs
    assert target.consumable_cooldowns == source.consumable_cooldowns
  end
end
