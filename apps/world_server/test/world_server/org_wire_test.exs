defmodule WorldServer.OrgWireTest do
  use ExUnit.Case, async: false
  alias DataService.{Economy, Orgs, Repo}
  alias DataService.Schema.Character
  alias WorldServer.Org.Wire
  alias WorldServer.GuildWars

  defp act(cid, action, params \\ %{}) do
    Wire.execute_action(cid, action, params,
      lookup_players_fn: fn ids ->
        {:ok, Map.new(ids, &{&1, %{player: self(), pid: self(), identity: &1}})}
      end,
      refresh_fn: fn _, profile ->
        send(self(), {:refresh, profile})
        :ok
      end
    )
  end

  test "组织治理、职位转移、跨会联盟、战争和税率" do
    MmoTest.Database.start!()

    for i <- 901..904,
        do: Repo.insert!(%Character{id: i, name: "组织成员#{i}", account: i, kind: "player"})

    Repo.insert!(%Character{id: 905, name: "组织路人", kind: "npc"})
    assert {:error, :invalid_org_name} = act(901, 1, %{text_param: "  "})
    assert {:error, :invalid_org_name} = act(901, 1, %{text_param: String.duplicate("a", 49)})
    assert {:ok, %{target_id: g}} = act(901, 1, %{text_param: " 春山 "})
    assert_receive {:refresh, %{guild: %{id: ^g}}}

    assert {:ok,
            %{
              guild_name: "春山",
              my_permissions_mask: 1023,
              roles: [leader, officer, builder, member]
            }} = Wire.query_snapshot(901)

    assert {:error, :org_name_taken} = act(904, 1, %{text_param: "春山"})
    assert {:ok, %{target_id: h}} = act(904, 1, %{text_param: "夜雨"})
    assert {:error, :character_not_found} = act(901, 5, %{target_id: 905})
    assert {:error, :already_in_guild} = act(901, 5, %{target_id: 904})
    assert {:error, :cannot_kick_self} = act(901, 6, %{target_id: 901})

    assert {:error, :invalid_permission_mask} =
             act(901, 9, %{target_id: builder.role_id, value: 1024})

    assert {:ok, %{target_id: 902}} = act(901, 5, %{text_param: "组织成员902"})
    assert {:ok, _} = act(901, 5, %{target_id: 903})
    assert {:error, _} = act(902, 6, %{target_id: 903})
    assert {:error, _} = act(902, 9, %{target_id: builder.role_id, value: 1})
    assert {:ok, _} = act(901, 8, %{target_id: 903, secondary_id: builder.role_id})
    assert {:ok, _} = act(901, 9, %{target_id: builder.role_id, value: 1})
    assert_receive {:refresh, %{name: "组织成员903", guild_permissions: [:invite_member]}}

    assert {:error, :cannot_modify_leader_role} =
             act(901, 9, %{target_id: leader.role_id, value: 1})

    assert {:ok, _} = act(901, 8, %{target_id: 902, secondary_id: officer.role_id})

    assert {:error, :cannot_grant_unheld_permission} =
             act(902, 9, %{target_id: builder.role_id, value: 512})

    assert {:error, :insufficient_role_rank} = act(902, 6, %{target_id: 901})

    assert {:error, :cannot_modify_leader_role} =
             act(902, 9, %{target_id: leader.role_id, value: 0})

    assert {:error, :insufficient_role_rank} =
             act(902, 8, %{target_id: 903, secondary_id: leader.role_id})

    assert {:error, :leader_must_transfer_before_leaving} = act(901, 7)
    assert {:error, _} = act(901, 8, %{target_id: 901, secondary_id: member.role_id})
    assert {:ok, _} = act(901, 8, %{target_id: 902, secondary_id: leader.role_id})
    assert {:ok, _} = act(901, 7)
    assert {:ok, %{guild_id: 0, my_permissions_mask: 0}} = Wire.query_snapshot(901)
    assert {:ok, _} = act(902, 6, %{target_id: 903})
    assert_receive {:refresh, %{name: "组织成员903", guild: nil}}
    assert {:error, :org_name_taken} = act(902, 2, %{text_param: "夜雨"})
    assert {:ok, %{target_id: a}} = act(902, 2, %{text_param: "春雨联盟"})
    assert {:ok, %{alliance_id: ^a, is_alliance_executor: 1}} = Wire.query_snapshot(902)
    assert {:error, :already_in_alliance} = act(902, 2, %{text_param: "新盟"})
    assert {:ok, _} = act(904, 3, %{target_id: a})
    assert {:error, :executor_has_other_guilds} = act(902, 4)
    assert {:error, _} = act(904, 10, %{target_id: g, secondary_id: a, value: 1})
    assert {:ok, _} = act(902, 10, %{target_id: h, secondary_id: a, value: 1})
    assert {:ok, %{standings: [%{target_org_id: ^h, relation: 1}]}} = Wire.query_snapshot(904)
    assert {:ok, _} = act(904, 4)
    assert {:ok, _} = act(902, 4)

    {:ok, nation} = Orgs.ensure_nation("晴川国")
    assert {:ok, _} = act(902, 3, %{target_id: nation.id})
    assert {:ok, %{alliance_kind: 1, is_alliance_executor: 0}} = Wire.query_snapshot(902)
    assert {:error, :already_in_alliance} = act(902, 2, %{text_param: "新盟"})
    assert {:ok, _} = act(902, 4)

    for n <- [0, 2000] do
      assert {:ok, _} = act(902, 11, %{value: n})
      assert {:ok, %{guild_tax_bps: ^n}} = Wire.query_snapshot(902)
      assert_receive {:mmo_org_changed, 902}
    end

    assert {:error, :invalid_bps} = act(902, 11, %{value: 2001})
    assert {:error, :cannot_set_self_standing} = act(902, 10, %{target_id: g, value: 1})

    for n <- 1..4 do
      assert {:ok, _} = act(902, 10, %{target_id: h, value: n})

      assert {:ok, %{standings: [%{target_org_id: ^h, relation: ^n, locked: 0}]}} =
               Wire.query_snapshot(902)
    end

    {:ok, _} =
      Economy.post("p3:war", "test_seed", [{{:system, :faucet}, -10000}, {{:org, g}, 10000}], %{})

    pid = start_supervised!({GuildWars, name: nil, auto_tick_ms: :disabled})
    actor = %{cid: 902, guild_id: g, guild_permissions: Orgs.member_permissions(902, g)}

    {:ok, war} =
      GuildWars.declare_war(
        pid,
        actor,
        %{
          defender_org_id: h,
          war_hq_world_id: "qinglan",
          war_hq_anchor: {70, 4, 10},
          weekly_fee: 10000
        },
        now_utc: ~U[2026-12-14 00:00:00Z]
      )

    :ok = GuildWars.tick(pid, war.starts_at)
    assert {:error, :standing_locked_by_war} = act(902, 10, %{target_id: h, value: 3})
    assert {:ok, %{standings: [%{relation: 4, locked: 1}]}} = Wire.query_snapshot(902)
  end
end
