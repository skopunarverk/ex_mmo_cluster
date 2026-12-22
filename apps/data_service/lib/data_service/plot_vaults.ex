defmodule DataService.PlotVaults do
  @moduledoc """
  全局系统功能（Sov-5）：主权变更心血保护的 PostgreSQL 唯一持久真值。

  管理两张正交表：
  - `plot_grace_records`：记录进入 `:frozen_grace` 的保护区及其宽限期截止时间，支持停服冷重启后按时自动打包释放；
  - `plot_vaults`：保存通过 `VoxelRegion.ParcelCodec` 编码的紧凑 `VXPL` 地块包二进制与 SHA-256 指纹，保证“先入库、后清场”零心血丢失。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.Repo

  @status_atoms %{
    "frozen" => :frozen,
    "renewed" => :renewed,
    "evacuated" => :evacuated,
    "auto_vaulted" => :auto_vaulted
  }

  @vault_status_atoms %{
    "stored" => :stored,
    "restored" => :restored
  }

  @doc "幂等登记一条进入冻结宽限期的保护区记录。"
  @spec record_frozen_plot(map()) :: {:ok, map()} | {:error, term()}
  def record_frozen_plot(attrs) when is_map(attrs) do
    {seq, ord} = attrs.region_id
    {holder_kind, holder_id} = encode_holder(attrs.holder)
    {min_x, min_z} = attrs.min
    {max_x, max_z} = attrs.max
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    [[id]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO plot_grace_records
          (world_id, zone_id, region_seq, region_ord, holder_kind, holder_id,
           min_x, min_z, max_x, max_z, grace_expires_at, reason, status,
           inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, 'frozen', $13, $13)
        ON CONFLICT (world_id, region_seq, region_ord) DO UPDATE
          SET grace_expires_at = EXCLUDED.grace_expires_at,
              reason = EXCLUDED.reason,
              status = 'frozen',
              updated_at = EXCLUDED.updated_at
        RETURNING id
        """,
        [
          attrs.world_id,
          Map.get(attrs, :zone_id),
          seq,
          ord,
          holder_kind,
          holder_id,
          min_x,
          min_z,
          max_x,
          max_z,
          attrs.grace_expires_at,
          to_string(attrs.reason),
          now
        ]
      ).rows

    {:ok, get_grace_record(id)}
  end

  @doc "按 ID 读取冻结宽限记录；不存在返回 nil。"
  @spec get_grace_record(pos_integer()) :: map() | nil
  def get_grace_record(id) when is_integer(id) and id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT id, world_id, zone_id, region_seq, region_ord, holder_kind, holder_id,
                  min_x, min_z, max_x, max_z, grace_expires_at, reason, status, vault_id
           FROM plot_grace_records
           WHERE id = $1
           """,
           [id]
         ).rows do
      [row] -> decode_grace_row(row)
      [] -> nil
    end
  end

  @doc "列出指定世界当前仍处于冻结宽限期的全部记录（供 CLI / UI 观测）。"
  @spec list_frozen_records(String.t()) :: [map()]
  def list_frozen_records(world_id) when is_binary(world_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, world_id, zone_id, region_seq, region_ord, holder_kind, holder_id,
             min_x, min_z, max_x, max_z, grace_expires_at, reason, status, vault_id
      FROM plot_grace_records
      WHERE world_id = $1 AND status = 'frozen'
      ORDER BY id ASC
      """,
      [world_id]
    ).rows
    |> Enum.map(&decode_grace_row/1)
  end

  @doc "列出全服已超过宽限截止时间且仍为 `frozen` 的记录（供到期自动封存扫描）。"
  @spec list_expired_frozen_records(DateTime.t()) :: [map()]
  def list_expired_frozen_records(%DateTime{} = now_utc) do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT id, world_id, zone_id, region_seq, region_ord, holder_kind, holder_id,
             min_x, min_z, max_x, max_z, grace_expires_at, reason, status, vault_id
      FROM plot_grace_records
      WHERE status = 'frozen' AND grace_expires_at <= $1
      ORDER BY grace_expires_at ASC, id ASC
      """,
      [now_utc]
    ).rows
    |> Enum.map(&decode_grace_row/1)
  end

  @doc "将冻结宽限记录标记为已解冻续租 / 原主撤离 / 到期自动封存。"
  @spec mark_grace_resolved(
          pos_integer(),
          :renewed | :evacuated | :auto_vaulted,
          pos_integer() | nil
        ) ::
          :ok
  def mark_grace_resolved(id, status, vault_id \\ nil)
      when is_integer(id) and id > 0 and status in [:renewed, :evacuated, :auto_vaulted] do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      UPDATE plot_grace_records
      SET status = $1, vault_id = $2, updated_at = $3
      WHERE id = $4
      """,
      [Atom.to_string(status), vault_id, now, id]
    )

    :ok
  end

  @doc "幂等落盘一份 `VXPL` 地块安全寄存包（同 `world_id + region_key` 重入返回既有记录，绝不覆盖丢失）。"
  @spec store_vault(map()) :: {:ok, map()} | {:error, term()}
  def store_vault(attrs) when is_map(attrs) do
    {seq, ord} = attrs.region_id
    region_key = "#{seq}:#{ord}"
    {holder_kind, holder_id} = encode_holder(attrs.holder)
    {{x0, y0, z0}, {x1, y1, z1}} = attrs.box
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    [[id]] =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO plot_vaults
          (world_id, zone_id, region_key, holder_kind, holder_id,
           min_x, min_z, max_x, max_z, min_y, max_y,
           reason, fingerprint, vxpl_bytes, byte_size, status,
           inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, 'stored', $16, $16)
        ON CONFLICT (world_id, region_key) DO UPDATE
          SET updated_at = plot_vaults.updated_at
        RETURNING id
        """,
        [
          attrs.world_id,
          Map.get(attrs, :zone_id),
          region_key,
          holder_kind,
          holder_id,
          x0,
          z0,
          x1 - 1,
          z1 - 1,
          y0,
          y1,
          to_string(attrs.reason),
          attrs.fingerprint,
          attrs.vxpl_bytes,
          byte_size(attrs.vxpl_bytes),
          now
        ]
      ).rows

    {:ok, get_vault(id)}
  end

  # 与 decode_vault_row 共用固定列序，条件更新直接返回已提交的行。
  @vault_columns """
  id, world_id, zone_id, region_key, holder_kind, holder_id,
  min_x, min_z, max_x, max_z, min_y, max_y,
  reason, fingerprint, vxpl_bytes, byte_size, status, restored_at
  """

  @doc "按 ID 读取 `VXPL` 地块安全寄存包。"
  @spec get_vault(pos_integer()) :: map() | nil
  def get_vault(id) when is_integer(id) and id > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT #{@vault_columns}
           FROM plot_vaults
           WHERE id = $1
           """,
           [id]
         ).rows do
      [row] -> decode_vault_row(row)
      [] -> nil
    end
  end

  @doc "仅消费尚在库的建筑包，重复取出不改写首次取出时间。"
  @spec mark_vault_restored(pos_integer(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def mark_vault_restored(id, now_utc \\ DateTime.utc_now()) do
    case Repo.query(
           """
           UPDATE plot_vaults
           SET status = 'restored', restored_at = $2, updated_at = $2
           WHERE id = $1 AND status = 'stored'
           RETURNING #{@vault_columns}
           """,
           [id, now_utc]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, decode_vault_row(row)}

      {:ok, %{rows: []}} ->
        case Repo.query("SELECT 1 FROM plot_vaults WHERE id = $1", [id]) do
          {:ok, %{rows: []}} -> {:error, :vault_not_found}
          {:ok, _} -> {:error, :vault_already_restored}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "列出指定持有者尚未取出的地块包。"
  @spec list_vaults({:character, pos_integer()} | {:guild, pos_integer()}) :: [map()]
  def list_vaults(holder) do
    {holder_kind, holder_id} = encode_holder(holder)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT #{@vault_columns}
      FROM plot_vaults
      WHERE holder_kind = $1 AND holder_id = $2 AND status = 'stored'
      ORDER BY id ASC
      """,
      [holder_kind, holder_id]
    ).rows
    |> Enum.map(&decode_vault_row/1)
  end

  defp encode_holder({:character, id}) when is_integer(id) and id > 0, do: {"character", id}
  defp encode_holder({:guild, id}) when is_integer(id) and id > 0, do: {"guild", id}

  defp decode_holder("character", id), do: {:character, id}
  defp decode_holder("guild", id), do: {:guild, id}

  defp decode_grace_row([
         id,
         world_id,
         zone_id,
         seq,
         ord,
         holder_kind,
         holder_id,
         min_x,
         min_z,
         max_x,
         max_z,
         grace_expires_at,
         reason,
         status,
         vault_id
       ]) do
    %{
      id: id,
      world_id: world_id,
      zone_id: zone_id,
      region_id: {seq, ord},
      holder: decode_holder(holder_kind, holder_id),
      min: {min_x, min_z},
      max: {max_x, max_z},
      grace_expires_at: to_utc_datetime(grace_expires_at),
      reason: reason,
      status: Map.fetch!(@status_atoms, status),
      vault_id: vault_id
    }
  end

  defp decode_vault_row([
         id,
         world_id,
         zone_id,
         region_key,
         holder_kind,
         holder_id,
         min_x,
         min_z,
         max_x,
         max_z,
         min_y,
         max_y,
         reason,
         fingerprint,
         vxpl_bytes,
         byte_size,
         status,
         restored_at
       ]) do
    %{
      id: id,
      world_id: world_id,
      zone_id: zone_id,
      region_key: region_key,
      holder: decode_holder(holder_kind, holder_id),
      min: {min_x, min_z},
      max: {max_x, max_z},
      box: {{min_x, min_y, min_z}, {max_x + 1, max_y, max_z + 1}},
      reason: reason,
      fingerprint: fingerprint,
      vxpl_bytes: vxpl_bytes,
      byte_size: byte_size,
      status: Map.fetch!(@vault_status_atoms, status),
      restored_at: to_utc_datetime(restored_at)
    }
  end

  defp to_utc_datetime(nil), do: nil
  defp to_utc_datetime(%DateTime{} = dt), do: dt
  defp to_utc_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")
end
