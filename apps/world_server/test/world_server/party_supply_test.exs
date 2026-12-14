defmodule WorldServer.PartySupplyTest do
  @moduledoc "真实队伍服务与 Player 供能回调接缝。隔离持久化与聊天投递，热拍扣款由 P2-C World 覆盖。"
  use ExUnit.Case, async: true
  alias SceneServer.Movement.Player
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
  alias VoxelRegion.World.Supply
  alias WorldServer.Party

  test "权威队籍随入队、退队与解散改变，一级密钥只允许同队供能" do
    party =
      start_supervised!(
        {Party,
         persist: false, lookup_owners_fn: fn _ -> %{} end, character_lookup_fn: fn _ -> %{} end}
      )

    {:ok, team} = Party.create(party, 101, "续能队", [])

    state = fn cid ->
      %{
        id: cid,
        identity: :session,
        ready: true,
        transfer: nil,
        failure: nil,
        body: %{status: :alive},
        life_generation: 1,
        state: %{position: {1.0, 2.0, 3.0}},
        config: %{profile: %{half_height: 0.9}, combat_scope: {{0, 0, 0}, {8, 8, 8}}},
        party_source: {Party, party}
      }
    end

    read = fn cid -> Player.handle_call({Supply, :session}, {self(), make_ref()}, state.(cid)) end

    pose = fn cid ->
      assert {:reply, {:ok, actor}, _} = read.(cid)
      actor
    end

    catalog = Catalog.load(Catalog.published_path())
    # 将发布护盾的二级密钥切换为一级。
    bytes = Enum.find(catalog.presets, &(&1.id == "keyed_shield")).program

    {:ok, program} =
      Program.diagnose_ir(:binary.replace(bytes, <<22::16, 2>>, <<22::16, 1>>), catalog)

    [group] = program.groups

    quote =
      Cost.quote_structure(program, catalog, %{
        ambient_k: 300.0,
        formation_distance_m: 1.5,
        emissivity: 0.9,
        exchange_w_per_m2_k: 10.0
      })

    s = Structure.new({7, 0}, group, quote, 0)
    owner = Map.put(pose.(101), :player, self())
    entry = Supply.bind(%{structure: s, body: %{caster: owner.cid}}, owner, group)

    world = %{
      thermal: %{structures: %{s.id => entry}},
      magic: catalog,
      server_clock: {MmoContracts.ServerTime, nil}
    }

    authorize = fn -> Supply.authorize(world, s.id, pose.(102), %{"length_m" => 6}, owner.eye) end

    assert {:error, :party_required} = authorize.()
    assert {:ok, _} = Party.join(party, team.id, 102)
    assert :ok = authorize.()
    assert :ok = Party.leave(party, 102)
    assert {:error, :party_required} = authorize.()
    assert {:ok, _} = Party.join(party, team.id, 102)
    assert :ok = Party.disband(party, 101)
    assert {:error, :party_required} = authorize.()

    :ok = stop_supervised(Party)
    assert {:reply, {:error, :party_unavailable}, _} = read.(102)
  end
end
