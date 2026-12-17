defmodule MmoContracts.OrgWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{OrgPermissions, Session}
  alias Session.Codec
  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @action %Session.OrgAction{
    identity: @id,
    request_id: 5,
    action: 10,
    target_id: 2,
    secondary_id: 0,
    value: 1,
    text_param: ""
  }
  @view %Session.OrgView{
    identity: @id,
    request_id: 5,
    guild_id: 1,
    guild_name: "公会",
    guild_tax_bps: 1,
    guild_treasury: 2,
    alliance_id: 3,
    alliance_name: "盟",
    alliance_kind: 2,
    alliance_treasury: 3,
    is_alliance_executor: 1,
    my_role_id: 5,
    my_role_name: "会长",
    my_permissions_mask: 1023,
    members: [
      %Session.OrgMemberEntry{
        cid: 4,
        name: "甲",
        role_id: 5,
        role_name: "会长",
        priority: 0,
        is_leader: 1
      }
    ],
    roles: [
      %Session.OrgRoleEntry{
        role_id: 5,
        system_key: "leader",
        name: "会长",
        priority: 0,
        is_default: 0,
        permissions_mask: 1023
      }
    ],
    standings: [
      %Session.OrgStandingEntry{
        target_org_id: 2,
        target_name: "乙",
        target_kind: 3,
        relation: 1,
        locked: 0
      }
    ],
    known_orgs: [%Session.OrgDirectoryEntry{org_id: 2, name: "乙", kind: 3, sovereign_id: 0}]
  }

  test "十位权限冻结，拒绝越界" do
    for {p, bit} <-
          Enum.with_index(
            ~w(invite_member kick_member manage_roles set_diplomacy declare_war manage_treasury set_tax build_on_guild_plot claim_guild_plot manage_sov_hub)a
          ) do
      mask = 2 ** bit
      assert OrgPermissions.to_mask([p, p]) == mask
      assert OrgPermissions.from_mask(mask) == {:ok, [p]}
    end

    for m <- [-1, 1024],
        do: assert(OrgPermissions.from_mask(m) == {:error, :invalid_permission_mask})
  end

  test "完整帧往返" do
    for {msg, k} <-
          Enum.with_index(
            [
              %Session.OrgQuery{identity: @id, request_id: 5},
              @view,
              @action,
              %Session.OrgResult{
                identity: @id,
                request_id: 5,
                ok: 0,
                action: 0,
                reason: "missing",
                target_id: 0,
                balance: 0
              }
            ],
            63
          ) do
      assert {:ok, <<255, 1::16, 1, ^k, _::binary>> = b} = Codec.encode(msg)
      assert {:ok, ^msg} = Codec.decode(b)
    end
  end

  test "拒绝非法动作、关系、字符串和超限列表" do
    {:ok, <<head::binary-size(41), _, tail::binary>>} = Codec.encode(@action)

    for code <- [0, 12] do
      assert {:error, _} = Codec.decode(<<head::binary, code, tail::binary>>)
      assert {:error, _} = Codec.encode(%{@action | action: code})
    end

    # 保持信封长度自洽，确保实际由解码器拒绝非法关系及超长文本。
    <<ids::binary-size(16), _::64, 0::16>> = tail
    assert {:error, _} = Codec.decode(<<head::binary, 10, ids::binary, 5::64, 0::16>>)
    <<prefix::binary-size(5), size::32, body::binary>> = head
    text = String.duplicate("a", 65)

    assert {:error, _} =
             Codec.decode(
               <<prefix::binary, size + 65::32, body::binary, 10, ids::binary, 1::64, 65::16,
                 text::binary>>
             )

    for msg <- [
          %{@action | value: 5},
          %{@action | text_param: String.duplicate("a", 65)},
          %{@view | standings: [%{hd(@view.standings) | relation: 0}]}
        ] do
      assert {:error, _} = Codec.encode(msg)
    end

    for {key, n} <- [members: 64, roles: 16, standings: 64, known_orgs: 64] do
      assert {:error, _} =
               Codec.encode(
                 struct!(@view, [{key, List.duplicate(hd(Map.fetch!(@view, key)), n + 1)}])
               )
    end
  end
end
