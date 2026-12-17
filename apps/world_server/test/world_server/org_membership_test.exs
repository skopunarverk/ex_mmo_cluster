defmodule WorldServer.OrgMembershipTest do
  @moduledoc "治理动作后的联盟、国籍及容量边界；独占临时库，使用真实离线查询。"
  use ExUnit.Case, async: false
  alias DataService.{Repo, Orgs, Schema.Character, Schema.Org}
  alias WorldServer.Org.Wire

  setup do
    MmoTest.Database.start!()
    [server: start_supervised!({WorldServer.Session, []})]
  end

  defp player(id), do: Repo.insert!(%Character{id: id, account: id, name: "归属#{id}"})

  defp act(ctx, cid, action, params \\ %{}),
    do: Wire.execute_action(cid, action, params, session_server: ctx.server)

  test "末会退出清空执政，新公会加入空盟即执政", ctx do
    for cid <- [5011, 5012], do: player(cid)
    {:ok, _} = act(ctx, 5011, 1, %{text_param: "秋叶"})
    {:ok, %{target_id: g}} = act(ctx, 5012, 1, %{text_param: "冬雪"})
    {:ok, %{target_id: a}} = act(ctx, 5011, 2, %{text_param: "空盟"})
    {:ok, _} = act(ctx, 5011, 4)
    assert is_nil(Repo.get!(Org, a).executor_guild_id)
    {:ok, _} = act(ctx, 5012, 3, %{target_id: a})
    assert Repo.get!(Org, a).executor_guild_id == g
    assert {:ok, %{is_alliance_executor: 1, alliance_id: ^a}} = Wire.query_snapshot(5012)
  end

  test "主动退会与被踢后，重登档案和视图仅保留系统国家", ctx do
    for cid <- 5021..5023, do: player(cid)
    {:ok, _} = act(ctx, 5021, 1, %{text_param: "金石"})
    {:ok, n} = Orgs.ensure_nation("锦国")

    for kind <- [:alliance, :nation] do
      if kind == :alliance do
        {:ok, _} = act(ctx, 5021, 2, %{text_param: "金石之盟"})
      else
        {:ok, _} = act(ctx, 5021, 3, %{target_id: n.id})
      end

      for cid <- [5022, 5023], do: assert({:ok, _} = act(ctx, 5021, 5, %{target_id: cid}))
      {:ok, _} = act(ctx, 5022, 7)
      {:ok, _} = act(ctx, 5021, 6, %{target_id: 5023})

      for cid <- [5022, 5023] do
        expected = if kind == :nation, do: n.id
        profile = Repo.get!(Character, cid) |> Orgs.profile()
        assert profile.guild == nil and profile.guild_permissions == []
        assert get_in(profile, [:nation, :id]) == expected
        assert {:ok, %{guild_id: 0, alliance_id: top}} = Wire.query_snapshot(cid)
        assert top == (expected || 0)
      end

      {:ok, _} = act(ctx, 5021, 4)
    end
  end

  test "第64人可选，第65人被拒，释放名额可再入", ctx do
    for cid <- 5101..5165, do: player(cid)
    {:ok, %{target_id: g}} = act(ctx, 5101, 1, %{text_param: "满员"})
    for cid <- 5102..5163, do: assert({:ok, _} = Orgs.join(cid, g))
    {:ok, _} = act(ctx, 5101, 5, %{target_id: 5164})
    {:ok, view} = Wire.query_snapshot(5101)
    assert length(view.members) == 64 and List.last(view.members).cid == 5164
    assert {:error, :guild_member_limit_reached} = act(ctx, 5101, 5, %{text_param: "归属5165"})
    assert Orgs.profile_by_cid(5165).guild == nil
    {:ok, _} = act(ctx, 5164, 7)
    assert {:ok, _} = act(ctx, 5101, 5, %{target_id: 5165})
  end
end
