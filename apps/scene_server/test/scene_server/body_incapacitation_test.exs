defmodule SceneServer.BodyIncapacitationTest do
  @moduledoc "验证即时失能边界（L < 0.10）：面板同为 10 的 0.099 与 0.101 判定严格分离，失能时拦截攻击与施法并立即取消读条。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Session, Voxel}
  alias SceneServer.Body
  alias SceneServer.Movement.{CollisionUpdates, Player, Replication}

  defp body_with_lethal_level(level) do
    # 单一躯干机械外伤：circulation = 1 - depth = level，nervous = 1.0 → lethal_level == level。
    Body.trauma(Body.new(), :torso, %{depth: 1.0 - level, protein_g: 10.0, heal_s: 300.0})
  end

  test "Body.incapacitated?/1 严格按浮点 lethal_level < 0.10 判定，不混淆同为 10 的整数显示值与死亡态" do
    below = body_with_lethal_level(0.099)
    above = body_with_lethal_level(0.101)
    dead = %{below | status: :dead}

    assert Body.life(below) == 10
    assert Body.life(above) == 10
    assert Body.incapacitated?(below)
    refute Body.incapacitated?(above)
    refute Body.incapacitated?(dead)
  end

  describe "Player 失能拦截与读条打断" do
    setup do
      store = start_supervised!(MmoTest.BodyStore)
      replication = start_supervised!({Replication, [sink: MmoContracts.Session.Outbound]})

      profile =
        File.read!(Path.expand("../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__))
        |> Jason.decode!()
        |> Map.fetch!("profile")
        |> Map.put("fixed_hz", 60)

      raw = %{
        "schema" => "voxim-m1-demo-v1",
        "profile" => profile,
        "l0_min" => [0, 0, 0],
        "l0_max_exclusive" => [1, 1, 1],
        "travel_min_m" => [2, 2, 2],
        "travel_max_exclusive_m" => [14, 14, 14],
        "test_combat_bounds_m" => [[2, 2, 2], [14, 14, 14]],
        "spawn_probes_m" => [[4, 10, 4]],
        "spawn_min_y_m" => 3
      }

      cid = System.unique_integer([:positive, :monotonic]) + 710_000
      path = Path.join(System.tmp_dir!(), "incap-#{cid}.json")
      File.write!(path, Jason.encode!(raw))
      on_exit(fn -> File.rm!(path) end)
      config = SceneServer.Movement.Scene.load_config!(path)

      cells =
        for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 3, do: 1, else: 0)>>

      snapshot =
        %Voxel.CanonicalSnapshot{
          content_version: 732,
          transaction_seq: 0,
          l0_min: {0, 0, 0},
          l0_max_exclusive: {1, 1, 1},
          regions: [{{0, 0, 0}, <<>>}],
          chunks: [
            %Voxel.ChunkOccupancy{
              coord: {0, 0, 0},
              n: 16,
              scale_m: 1.0,
              origin_m: {0.0, 0.0, 0.0},
              cells: cells
            }
          ]
        }
        |> Map.put(:property_context, %{
          hp_enabled: false,
          digest: :binary.copy(<<0>>, 32),
          thermal_enabled: true,
          ambient_kelvin: 293.15
        })

      %{cid: cid, store: store, replication: replication, config: config, snapshot: snapshot}
    end

    defp start_player(ctx, epoch, body) do
      identity = %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

      updates =
        CollisionUpdates.new(SceneServer.Native.VoximMovement)
        |> CollisionUpdates.initialize(ctx.snapshot)

      now = System.monotonic_time(:microsecond)

      opts = [
        id: ctx.cid,
        epoch: epoch,
        kind: 0,
        scene: self(),
        gate: self(),
        replication: ctx.replication,
        identity: identity,
        config: ctx.config,
        probe: {4.0, 10.0, 4.0},
        updates: updates,
        content_version: ctx.snapshot.content_version,
        authority_ref: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: MmoContracts.Session.Outbound,
        clock: {SceneServer.Movement.Clock, nil},
        mono_origin: now,
        time_mono_origin: now,
        time_origin: System.system_time(:microsecond),
        body_store: {MmoTest.BodyStore, [store: ctx.store]}
      ]

      pid = start_supervised!(Supervisor.child_spec({Player, opts}, id: :"incap_#{epoch}"))
      send(pid, {:anchor, 0, updates, ctx.snapshot.content_version, ctx.snapshot})
      assert_receive {:mmo_reliable, ^identity, 1, %Session.SessionStart{}}, 2000
      Player.ready(pid, identity, 0, 1)
      Player.observe(pid)
      :sys.replace_state(pid, fn s -> %{s | body: body} end)
      {pid, identity}
    end

    test "L=0.099 时拒绝工具攻击与施法（返回 :incapacitated），L=0.101 仍允许；重创跌破 0.10 立即取消在途施法", ctx do
      tool_req = %{client_intent_seq: 1, request_id: 1, action: 1}
      spell_req = %{client_intent_seq: 1, request_id: 1, action: 1}
      ingress = %{caster_recipient: {self(), :caster}}

      {low_pid, low_id} = start_player(ctx, 1, body_with_lethal_level(0.099))
      assert {:error, :incapacitated} = Player.authorize_tool(low_pid, low_id, tool_req, %{})
      assert {:error, :incapacitated} = Player.tool_context(low_pid, low_id)
      :ok = Player.cast_spell(low_pid, low_id, spell_req, ingress, {self(), :low_spell})
      assert_receive {:low_spell, {:error, :incapacitated}}, 2000

      {ok_pid, ok_id} = start_player(ctx, 2, body_with_lethal_level(0.101))
      assert {:ok, _actor} = Player.authorize_tool(ok_pid, ok_id, tool_req, %{})
      assert {:ok, _actor} = Player.tool_context(ok_pid, ok_id)

      # 正在准备施法的角色受击跌破 L < 0.10：保留 :alive 救援窗口，但立即取消施法。
      :ok = Player.cast_spell(ok_pid, ok_id, spell_req, ingress, {self(), :ok_spell})
      assert_receive {:player_spell_request, _ref, _reply_to, {:prepare_cast, key, _, _, _}}, 2000

      {:ok, target} = Player.hit_context(ok_pid)

      hit = %{
        target: target,
        key: {ok_id, 99},
        request_id: 99,
        part: :torso,
        impact: %{energy_j: 4000.0, impulse_ns: 0.0, contact_kind: :blunt},
        actor: %{
          cid: 99,
          life_generation: 1,
          position: target.position,
          identity: %{session_epoch: 1}
        }
      }

      assert {:ok, _receipt} = Player.receive_effect(ok_pid, hit)
      assert_receive {:cancel_cast, ^key, :incapacitated, 0}, 2000
      assert_receive {:ok_spell, {:error, :incapacitated}}, 2000

      state = :sys.get_state(ok_pid)
      assert state.body.status == :alive
      assert Body.incapacitated?(state.body)
    end
  end
end
