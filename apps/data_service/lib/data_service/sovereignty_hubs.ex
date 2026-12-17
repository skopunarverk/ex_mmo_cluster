defmodule DataService.SovereigntyHubs do
  @moduledoc """
  全局系统功能（Sov-4）：零安实体主权核心（`sovereignty_hubs`）PostgreSQL 持久真值。

  保证同一 `world_id + zone_id` 同一时刻至多存在一座未失效核心（由部分唯一索引强约束），
  所有状态推进、燃料扣减与停服重启自愈均从本表读回。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.Repo

  @state_atoms %{
    "anchoring" => :anchoring,
    "active" => :active,
    "low_fuel" => :low_fuel,
    "contested" => :contested,
    "transferring" => :transferring,
    "expired" => :expired
  }

  @doc "插入一座新的零安主权核心；若该分区已有未失效核心返回 `{:error, :zone_already_has_hub}`。"
  @spec insert_hub(map()) :: {:ok, map()} | {:error, term()}
  def insert_hub(hub) when is_map(hub) do
    {ax, ay, az} = hub.anchor
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    try do
      [[id]] =
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          INSERT INTO sovereignty_hubs
            (world_id, zone_id, alliance_id, anchor_x, anchor_y, anchor_z, state,
             fuel_units, base_hourly_fuel, fuel_updated_at, next_transition_at,
             vulnerability_window, pending_window, window_effective_at, contest_attacker_id,
             inserted_at, updated_at, fuel_remainder)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $16, $17)
          RETURNING id
          """,
          [
            hub.world_id,
            hub.zone_id,
            hub.alliance_id,
            ax,
            ay,
            az,
            Atom.to_string(hub.state),
            hub.fuel_units,
            hub.base_hourly_fuel,
            hub.fuel_updated_at,
            hub.next_transition_at,
            encode_window(hub.vulnerability_window),
            encode_window(hub.pending_window),
            hub.window_effective_at,
            hub.contest_attacker_id,
            now,
            hub.fuel_remainder
          ]
        ).rows

      {:ok, Map.put(hub, :id, id)}
    rescue
      e in Postgrex.Error ->
        if e.postgres[:constraint] == "sovereignty_hubs_active_zone_unique_idx" do
          {:error, :zone_already_has_hub}
        else
          {:error, e.postgres[:code] || :db_error}
        end
    end
  end

  @doc "将推进或动作更新后的主权核心状态写回 PostgreSQL。"
  @spec update_hub(map()) :: {:ok, map()} | {:error, term()}
  def update_hub(%{id: id} = hub) when is_integer(id) and id > 0 do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      UPDATE sovereignty_hubs
      SET state = $1,
          fuel_units = $2,
          fuel_updated_at = $3,
          next_transition_at = $4,
          vulnerability_window = $5,
          pending_window = $6,
          window_effective_at = $7,
          contest_attacker_id = $8,
          updated_at = $9,
          fuel_remainder = $11
      WHERE id = $10
      """,
      [
        Atom.to_string(hub.state),
        hub.fuel_units,
        hub.fuel_updated_at,
        hub.next_transition_at,
        encode_window(hub.vulnerability_window),
        encode_window(hub.pending_window),
        hub.window_effective_at,
        hub.contest_attacker_id,
        now,
        id,
        hub.fuel_remainder
      ]
    )

    {:ok, hub}
  end

  @doc "与首次插入共用事务，绑定 World 实际落体序号。"
  def bind_placement(record, seq) do
    %{num_rows: 1} =
      Repo.query!("UPDATE sovereignty_hubs SET placed_seq = $1 WHERE id = $2", [seq, record.id])

    {:ok, Map.put(record, :placed_seq, seq)}
  end

  @doc "按 ID 读取主权核心；不存在返回 nil。"
  @spec get_hub(pos_integer()) :: map() | nil
  def get_hub(id) when is_integer(id) and id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT id, world_id, zone_id, alliance_id, anchor_x, anchor_y, anchor_z, state,
                  fuel_units, base_hourly_fuel, fuel_updated_at, next_transition_at,
                  vulnerability_window, pending_window, window_effective_at, contest_attacker_id, placed_seq, fuel_remainder, freeze_through_seq
           FROM sovereignty_hubs
           WHERE id = $1
           """,
           [id]
         ).rows do
      [row] -> decode_row(row)
      [] -> nil
    end
  end

  @doc "列出全服全部未失效的主权核心（供定时推进器与冷启动自愈扫描）。"
  @spec list_active_hubs() :: [map()]
  def list_active_hubs do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, world_id, zone_id, alliance_id, anchor_x, anchor_y, anchor_z, state,
             fuel_units, base_hourly_fuel, fuel_updated_at, next_transition_at,
             vulnerability_window, pending_window, window_effective_at, contest_attacker_id, placed_seq, fuel_remainder, freeze_through_seq
      FROM sovereignty_hubs
      WHERE state <> 'expired'
      ORDER BY id ASC
      """,
      []
    ).rows
    |> Enum.map(&decode_row/1)
  end

  @doc "按 `world_id` 列出全部未失效主权核心（供 CLI 观测）。"
  @spec list_world_hubs(String.t()) :: [map()]
  def list_world_hubs(world_id) when is_binary(world_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, world_id, zone_id, alliance_id, anchor_x, anchor_y, anchor_z, state,
             fuel_units, base_hourly_fuel, fuel_updated_at, next_transition_at,
             vulnerability_window, pending_window, window_effective_at, contest_attacker_id, placed_seq, fuel_remainder, freeze_through_seq
      FROM sovereignty_hubs
      WHERE world_id = $1 AND state <> 'expired'
      ORDER BY zone_id ASC, id ASC
      """,
      [world_id]
    ).rows
    |> Enum.map(&decode_row/1)
  end

  @doc "核心失效、行政区撤权与后续冻结标记必须同成同败。"
  def destroy_and_revoke(hub) do
    Repo.transact(fn ->
      with {:ok, _} <- update_hub(hub),
           {:ok, zone} <-
             DataService.Sovereignty.transfer_zone_sovereign(
               hub.world_id,
               hub.zone_id,
               nil,
               "core_destroyed"
             ) do
        %{num_rows: 1} =
          Repo.query!(
            "UPDATE sovereignty_hubs SET freeze_pending = true, freeze_through_seq = $2 WHERE id = $1",
            [hub.id, Map.get(hub, :freeze_through_seq)]
          )

        {:ok, zone}
      end
    end)
  end

  @doc "列出未完成冻结的已毁核心；燃料时间戳在摧毁时固定为事发时间。"
  def pending_freezes do
    Repo.query!("SELECT id FROM sovereignty_hubs WHERE freeze_pending ORDER BY id").rows
    |> Enum.map(fn [id] -> get_hub(id) end)
  end

  @doc "World 冻结与宽限记录都完成后，幂等确认失守处理。"
  def complete_freeze(id) do
    Repo.query!("UPDATE sovereignty_hubs SET freeze_pending = false WHERE id = $1", [id])
    :ok
  end

  defp encode_window(nil), do: nil

  defp encode_window(%{start_hour_utc: s, duration_hours: d}),
    do: %{"start_hour_utc" => s, "duration_hours" => d}

  defp decode_window(nil), do: nil

  defp decode_window(%{"start_hour_utc" => s, "duration_hours" => d}),
    do: %{start_hour_utc: s, duration_hours: d}

  defp decode_row([
         id,
         world_id,
         zone_id,
         alliance_id,
         ax,
         ay,
         az,
         state_str,
         fuel_units,
         base_hourly_fuel,
         fuel_updated_at,
         next_transition_at,
         vuln_window,
         pending_window,
         window_effective_at,
         contest_attacker_id,
         placed_seq,
         fuel_remainder,
         freeze_through_seq
       ]) do
    %{
      id: id,
      placed_seq: placed_seq,
      fuel_remainder: fuel_remainder,
      freeze_through_seq: freeze_through_seq,
      world_id: world_id,
      zone_id: zone_id,
      alliance_id: alliance_id,
      anchor: {ax, ay, az},
      state: Map.fetch!(@state_atoms, state_str),
      fuel_units: fuel_units,
      base_hourly_fuel: base_hourly_fuel,
      fuel_updated_at: to_utc_datetime(fuel_updated_at),
      next_transition_at: to_utc_datetime(next_transition_at),
      vulnerability_window: decode_window(vuln_window),
      pending_window: decode_window(pending_window),
      window_effective_at: to_utc_datetime(window_effective_at),
      contest_attacker_id: contest_attacker_id
    }
  end

  defp to_utc_datetime(nil), do: nil
  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
end
