defmodule DataService.GuildWars do
  @moduledoc """
  全局系统功能（Sov-6）：公会 / 联盟正式宣战记录的 PostgreSQL 唯一持久真值。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.Repo

  @state_atoms %{
    "announced" => :announced,
    "active" => :active,
    "ended" => :ended
  }

  @reason_atoms %{
    "upkeep_expired" => :upkeep_expired,
    "war_hq_destroyed" => :war_hq_destroyed,
    "surrendered" => :surrendered,
    "retracted" => :retracted,
    "ineligible" => :ineligible
  }

  @doc "持久化一场新的正式宣战记录；若同对组织已有未结束战争返回 `{:error, :war_already_open}`。"
  @spec insert_war(map()) :: {:ok, map()} | {:error, term()}
  def insert_war(war) when is_map(war) do
    {hx, hy, hz} = war.war_hq_anchor
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    try do
      [[id]] =
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          INSERT INTO guild_wars
            (attacker_org_id, defender_org_id, state, war_hq_world_id, war_hq_x, war_hq_y, war_hq_z,
             weekly_fee, announced_at, starts_at, expires_at, ended_at, end_reason, cooldown_until,
             inserted_at, updated_at)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $15)
          RETURNING id
          """,
          [
            war.attacker_org_id,
            war.defender_org_id,
            Atom.to_string(war.state),
            war.war_hq_world_id,
            hx,
            hy,
            hz,
            war.weekly_fee,
            war.announced_at,
            war.starts_at,
            war.expires_at,
            war.ended_at,
            encode_reason(war.end_reason),
            war.cooldown_until,
            now
          ]
        ).rows

      {:ok, Map.put(war, :id, id)}
    rescue
      e in Postgrex.Error ->
        if e.postgres[:constraint] == "guild_wars_open_pair_unique_idx" do
          {:error, :war_already_open}
        else
          {:error, e.postgres[:code] || :db_error}
        end
    end
  end

  @doc "写回更新后的战争状态与截止时间。"
  @spec update_war(map()) :: {:ok, map()}
  def update_war(%{id: id} = war) when is_integer(id) and id > 0 do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      UPDATE guild_wars
      SET state = $1,
          expires_at = $2,
          ended_at = $3,
          end_reason = $4,
          cooldown_until = $5,
          updated_at = $6
      WHERE id = $7
      """,
      [
        Atom.to_string(war.state),
        war.expires_at,
        war.ended_at,
        encode_reason(war.end_reason),
        war.cooldown_until,
        now,
        id
      ]
    )

    {:ok, war}
  end

  @doc "与首次插入共用事务，绑定 World 实际落体序号。"
  def bind_placement(record, seq) do
    %{num_rows: 1} =
      Repo.query!("UPDATE guild_wars SET placed_seq = $1 WHERE id = $2", [seq, record.id])

    {:ok, Map.put(record, :placed_seq, seq)}
  end

  @doc "按 ID 读取宣战记录。"
  @spec get_war(pos_integer()) :: map() | nil
  def get_war(id) when is_integer(id) and id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT id, attacker_org_id, defender_org_id, state, war_hq_world_id,
                  war_hq_x, war_hq_y, war_hq_z, weekly_fee, announced_at, starts_at,
                  expires_at, ended_at, end_reason, cooldown_until, placed_seq
           FROM guild_wars
           WHERE id = $1
           """,
           [id]
         ).rows do
      [row] -> decode_row(row)
      [] -> nil
    end
  end

  @doc "列出全服尚未结束（`announced` / `active`）的全部战争。"
  @spec list_open_wars() :: [map()]
  def list_open_wars, do: list_wars(nil)

  @doc "读取进行中及仍在冷却期的战争，冷却状态由截止时间派生，不写入第二份状态。"
  def list_visible_wars(%DateTime{} = now), do: list_wars(now)

  defp list_wars(now) do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, attacker_org_id, defender_org_id, state, war_hq_world_id,
             war_hq_x, war_hq_y, war_hq_z, weekly_fee, announced_at, starts_at,
             expires_at, ended_at, end_reason, cooldown_until, placed_seq
      FROM guild_wars
      WHERE state IN ('announced', 'active') OR (state = 'ended' AND cooldown_until > $1)
      ORDER BY (state = 'ended'), id ASC
      """,
      [now]
    ).rows
    |> Enum.map(fn row ->
      case decode_row(row) do
        %{state: :ended} = war -> %{war | state: :cooldown}
        war -> war
      end
    end)
  end

  @doc "检查两个组织之间是否存在正在生效（`active`）的正式宣战（无向匹配）。"
  @spec active_between?(pos_integer(), pos_integer()) :: boolean()
  def active_between?(org_a, org_b)
      when is_integer(org_a) and org_a > 0 and is_integer(org_b) and org_b > 0 do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT 1
      FROM guild_wars
      WHERE state = 'active'
        AND ((attacker_org_id = $1 AND defender_org_id = $2)
          OR (attacker_org_id = $2 AND defender_org_id = $1))
      LIMIT 1
      """,
      [org_a, org_b]
    ).rows != []
  end

  def active_between?(_, _), do: false

  @doc "检查 `attacker_org_id` 对 `defender_org_id` 在 `now_utc` 是否仍处于停战防重宣冷却期。"
  @spec in_cooldown?(pos_integer(), pos_integer(), DateTime.t()) :: boolean()
  def in_cooldown?(attacker_id, defender_id, %DateTime{} = now_utc) do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT 1
      FROM guild_wars
      WHERE attacker_org_id = $1
        AND defender_org_id = $2
        AND state = 'ended'
        AND cooldown_until > $3
      LIMIT 1
      """,
      [attacker_id, defender_id, now_utc]
    ).rows != []
  end

  defp encode_reason(nil), do: nil
  defp encode_reason(r) when is_atom(r), do: Atom.to_string(r)

  defp decode_reason(nil), do: nil
  defp decode_reason(str), do: Map.fetch!(@reason_atoms, str)

  defp decode_row([
         id,
         attacker_id,
         defender_id,
         state_str,
         world_id,
         hx,
         hy,
         hz,
         weekly_fee,
         announced_at,
         starts_at,
         expires_at,
         ended_at,
         end_reason,
         cooldown_until,
         placed_seq
       ]) do
    %{
      id: id,
      placed_seq: placed_seq,
      attacker_org_id: attacker_id,
      defender_org_id: defender_id,
      state: Map.fetch!(@state_atoms, state_str),
      war_hq_world_id: world_id,
      war_hq_anchor: {hx, hy, hz},
      weekly_fee: weekly_fee,
      announced_at: to_utc_datetime(announced_at),
      starts_at: to_utc_datetime(starts_at),
      expires_at: to_utc_datetime(expires_at),
      ended_at: to_utc_datetime(ended_at),
      end_reason: decode_reason(end_reason),
      cooldown_until: to_utc_datetime(cooldown_until)
    }
  end

  defp to_utc_datetime(nil), do: nil
  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
end
