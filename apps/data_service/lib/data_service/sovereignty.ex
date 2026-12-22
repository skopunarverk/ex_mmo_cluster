defmodule DataService.Sovereignty do
  @moduledoc """
  全局系统功能（Sov-3）：宏观国家主权 32 m 行政分区的 PostgreSQL 唯一持久真值。

  设计边界：
  - 所有分区与网格均按 `world_id` 严格隔离（主世界 `"qinglan"` 与浮空岛 `"galaxia"` 互不干扰）；
  - 分区属性与格子映射分离存储：改分区归属国、税率或建地政策只需更新 `sovereignty_zones` 一行；
  - `WorldServer.Sovereignty` 启动时调用 `load_world/1` 构建内存 O(1) 查表索引，变更同步落库后刷新内存。

  创世重放采用 PostgreSQL 的 [冲突更新](https://www.postgresql.org/docs/current/sql-insert.html)
  保留已有主权。单区几何替换在[分区行锁](https://www.postgresql.org/docs/current/explicit-locking.html)
  下删除差集并分批写入，按 [DELETE RETURNING](https://www.postgresql.org/docs/current/sql-delete.html)
  只通知实际移除的键。创世按区提交属性与完整几何，使用同一个
  [Ecto 事务](https://hexdocs.pm/ecto/Ecto.Repo.html#c:transaction/2)，不含其他区或创世阶段。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  require Logger

  alias DataService.Repo
  alias DataService.Schema.Org
  alias Ecto.Adapters.SQL
  alias MmoContracts.Sovereignty, as: Contract

  @doc "创建或更新指定世界的行政分区属性（校验主权政体为 `nation`/`alliance` 或 `nil`）。"
  @spec upsert_zone(map()) :: {:ok, map()} | {:error, term()}
  def upsert_zone(attrs) when is_map(attrs), do: write_zone(attrs, :upsert_zone)

  @doc "创世仅首次设置主权，重放时更新规划属性并返回数据库实际归属。"
  @spec seed_zone(map()) :: {:ok, map()} | {:error, term()}
  def seed_zone(attrs) when is_map(attrs), do: write_zone(attrs, :seed_zone)

  @doc "同事务种入分区属性和完整几何，保留运行期主权，提交后返回实际行与格差集。"
  @spec seed_zone_with_cells(map(), [{integer(), integer()}]) ::
          {:ok, %{zone: map(), count: non_neg_integer(), removed: [{integer(), integer()}]}}
          | {:error, {:seed_zone | :replace_zone_cells, term()}}
  def seed_zone_with_cells(attrs, cells) when is_map(attrs) and is_list(cells) do
    unique = Enum.uniq(cells)

    Repo.transaction(fn ->
      case seed_zone(attrs) do
        {:ok, zone} ->
          # 种入语句已持有该分区行锁，直接在本事务内替换几何。
          changes = apply_cells(zone.world_id, zone.zone_id, unique, :replace_zone_cells)
          Map.put(changes, :zone, zone)

        {:error, reason} ->
          Repo.rollback({:seed_zone, reason})
      end
    end)
  rescue
    e in [Postgrex.Error, DBConnection.EncodeError, DBConnection.ConnectionError] ->
      {:error, reason} =
        storage_error(:seed_zone_with_cells, attrs[:world_id], attrs[:zone_id], e)

      {:error, {:replace_zone_cells, reason}}
  end

  defp write_zone(attrs, operation) do
    world_id = Map.get(attrs, :world_id)
    zone_id = Map.get(attrs, :zone_id)
    name = Map.get(attrs, :name)
    sovereign_id = Map.get(attrs, :sovereign_id)
    tax_bps = Map.get(attrs, :tax_bps, 0)
    raw_policy = Map.get(attrs, :land_policy, %{})

    with true <- (is_binary(world_id) and byte_size(world_id) > 0) || {:error, :invalid_world_id},
         true <-
           (is_integer(zone_id) and zone_id >= 1 and zone_id <= 65_535) ||
             {:error, :invalid_zone_id},
         true <- (is_binary(name) and byte_size(name) > 0) || {:error, :invalid_zone_name},
         true <-
           (is_integer(tax_bps) and tax_bps >= 0 and tax_bps <= 2_000) || {:error, :invalid_bps},
         true <- is_map(raw_policy) || {:error, :invalid_land_policy},
         {:ok, tier} <-
           Contract.normalize_security_tier(Map.get(attrs, :security_tier, :null_sec)),
         :ok <- validate_sovereign(sovereign_id) do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
      tier_str = Atom.to_string(tier)

      # 冲突时只有显式定义可变更归属。RETURNING 使 ETS 与该语句实际写入的行一致。
      ownership =
        if operation == :upsert_zone, do: "sovereign_id = EXCLUDED.sovereign_id,", else: ""

      %{rows: [[saved_name, owner, saved_tier, tax, policy]]} =
        SQL.query!(
          Repo,
          """
          INSERT INTO sovereignty_zones
            (world_id, zone_id, name, sovereign_id, security_tier, tax_bps, land_policy, inserted_at, updated_at)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $8)
          ON CONFLICT (world_id, zone_id) DO UPDATE
            SET name = EXCLUDED.name,
                #{ownership}
                security_tier = EXCLUDED.security_tier,
                tax_bps = EXCLUDED.tax_bps,
                land_policy = EXCLUDED.land_policy,
                updated_at = EXCLUDED.updated_at
          RETURNING name, sovereign_id, security_tier, tax_bps, land_policy
          """,
          [world_id, zone_id, name, sovereign_id, tier_str, tax_bps, raw_policy, now]
        )

      {:ok, saved_tier} = Contract.normalize_security_tier(saved_tier)
      {:ok, format_zone(world_id, zone_id, saved_name, owner, saved_tier, tax, policy)}
    end
  rescue
    e in [
      Postgrex.Error,
      DBConnection.EncodeError,
      DBConnection.ConnectionError,
      Jason.EncodeError,
      Protocol.UndefinedError
    ] ->
      storage_error(operation, attrs[:world_id], attrs[:zone_id], e)
  end

  @doc "批量将 32 m 网格坐标列表划归指定世界的 `zone_id`（同事务幂等覆盖）。"
  @spec assign_cells(String.t(), pos_integer(), [{integer(), integer()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def assign_cells(world_id, zone_id, cells)
      when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 and is_list(cells) do
    with {:ok, %{count: count}} <- write_cells(world_id, zone_id, cells, :assign_cells) do
      {:ok, count}
    end
  end

  @doc "同事务替换一个分区的全部单元，返回目标格数和实际删除的键，供提交后同步索引。"
  @spec replace_zone_cells(String.t(), pos_integer(), [{integer(), integer()}]) ::
          {:ok, %{count: non_neg_integer(), removed: [{integer(), integer()}]}} | {:error, term()}
  def replace_zone_cells(world_id, zone_id, cells)
      when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 and is_list(cells),
      do: write_cells(world_id, zone_id, cells, :replace_zone_cells)

  defp write_cells(_, _, [], :assign_cells), do: {:ok, %{count: 0}}

  defp write_cells(world_id, zone_id, cells, operation) do
    unique = Enum.uniq(cells)

    Repo.transaction(fn ->
      # 以分区行串行化同区的增量与替换，空集合替换也必须清掉旧格。
      lock =
        SQL.query!(
          Repo,
          """
          SELECT 1 FROM sovereignty_zones WHERE world_id = $1 AND zone_id = $2 FOR UPDATE
          """,
          [world_id, zone_id]
        )

      if lock.num_rows == 0, do: Repo.rollback(:zone_not_found)

      apply_cells(world_id, zone_id, unique, operation)
    end)
  rescue
    # 在事务外接收异常，确保之前的删除与已成功批次一并回滚。
    e in [Postgrex.Error, DBConnection.EncodeError, DBConnection.ConnectionError] ->
      storage_error(operation, world_id, zone_id, e)
  end

  defp apply_cells(world_id, zone_id, unique, operation) do
    removed =
      if operation == :replace_zone_cells,
        do: delete_stale_cells(world_id, zone_id, unique),
        else: []

    # PostgreSQL 多数组 unnest 按位配对，unzip 保证等长；全局去重保持跨批计数。
    # https://www.postgresql.org/docs/current/functions-array.html
    # https://www.postgresql.org/docs/current/sql-insert.html
    unique
    |> Stream.chunk_every(5_000)
    |> Enum.each(fn batch ->
      {xs, zs} = Enum.unzip(batch)

      SQL.query!(
        Repo,
        """
        INSERT INTO sovereignty_zone_cells (world_id, zone_id, zx, zz)
        SELECT $1, $2, zx, zz FROM UNNEST($3::int[], $4::int[]) AS cells(zx, zz)
        ON CONFLICT (world_id, zx, zz) DO UPDATE SET zone_id = EXCLUDED.zone_id
        """,
        [world_id, zone_id, xs, zs]
      )
    end)

    %{count: length(unique), removed: removed}
  end

  defp delete_stale_cells(world_id, zone_id, cells) do
    {xs, zs} = Enum.unzip(cells)
    # 对完整目标集合求差，不能逐批删，否则会误删其他批次保留的键。
    # https://www.postgresql.org/docs/current/sql-delete.html
    result =
      SQL.query!(
        Repo,
        """
        DELETE FROM sovereignty_zone_cells AS old
        WHERE old.world_id = $1 AND old.zone_id = $2
          AND NOT EXISTS (
            SELECT FROM UNNEST($3::int[], $4::int[]) AS target(zx, zz)
            WHERE target.zx = old.zx AND target.zz = old.zz
          )
        RETURNING old.zx, old.zz
        """,
        [world_id, zone_id, xs, zs]
      )

    Enum.map(result.rows, fn [x, z] -> {x, z} end)
  end

  defp storage_error(operation, world_id, zone_id, error) do
    reason = {:storage_error, error.__struct__, Exception.message(error)}

    Logger.error(
      "sovereignty_write_failed operation=#{operation} world_id=#{inspect(world_id)} zone_id=#{inspect(zone_id)} reason=#{inspect(reason)}"
    )

    {:error, reason}
  end

  @doc "将闭区间宏格矩形 `{min_xz, max_xz}` 覆盖的全部 32 m 格划归指定分区。"
  @spec assign_rect(String.t(), pos_integer(), {{integer(), integer()}, {integer(), integer()}}) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def assign_rect(world_id, zone_id, {min_xz, max_xz}) do
    assign_cells(world_id, zone_id, Contract.cells_in_rect(min_xz, max_xz))
  end

  @doc "原子切换指定分区的主权政体并记录 `sovereignty_zone_changed` 结构化日志。"
  @spec transfer_zone_sovereign(String.t(), pos_integer(), pos_integer() | nil, String.t()) ::
          {:ok, map()} | {:error, term()}
  def transfer_zone_sovereign(world_id, zone_id, new_sovereign_id, reason \\ "transfer")
      when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 and is_binary(reason) do
    with :ok <- validate_sovereign(new_sovereign_id),
         %{} = existing <- fetch_zone(world_id, zone_id) || {:error, :zone_not_found} do
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      Ecto.Adapters.SQL.query!(
        Repo,
        """
        UPDATE sovereignty_zones
        SET sovereign_id = $1, updated_at = $2
        WHERE world_id = $3 AND zone_id = $4
        """,
        [new_sovereign_id, now, world_id, zone_id]
      )

      updated =
        format_zone(
          world_id,
          zone_id,
          existing.name,
          new_sovereign_id,
          existing.security_tier,
          existing.tax_bps,
          existing.raw_land_policy
        )

      Logger.info(
        "sovereignty_zone_changed world_id=#{world_id} zone_id=#{zone_id} prev_sovereign=#{inspect(existing.sovereign_id)} new_sovereign=#{inspect(new_sovereign_id)} security_tier=#{existing.security_tier} reason=#{reason}"
      )

      {:ok, updated}
    end
  rescue
    e in [Postgrex.Error, DBConnection.EncodeError, DBConnection.ConnectionError] ->
      storage_error(:transfer_zone_sovereign, world_id, zone_id, e)
  end

  @doc "按 `world_id` 一次性加载全部行政分区与 32 m 网格映射（供冷启动重建内存 O(1) 索引）。"
  @spec load_world(String.t()) :: %{
          zones: %{optional(pos_integer()) => map()},
          cells: %{{integer(), integer()} => pos_integer()}
        }
  def load_world(world_id) when is_binary(world_id) do
    zones =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT zone_id, name, sovereign_id, security_tier, tax_bps, land_policy
        FROM sovereignty_zones
        WHERE world_id = $1
        ORDER BY zone_id ASC
        """,
        [world_id]
      ).rows
      |> Map.new(fn [zone_id, name, sovereign_id, tier_str, tax_bps, raw_policy] ->
        {:ok, tier} = Contract.normalize_security_tier(tier_str)

        {zone_id,
         format_zone(world_id, zone_id, name, sovereign_id, tier, tax_bps, raw_policy || %{})}
      end)

    cells =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        SELECT zx, zz, zone_id
        FROM sovereignty_zone_cells
        WHERE world_id = $1
        """,
        [world_id]
      ).rows
      |> Map.new(fn [zx, zz, zone_id] -> {{zx, zz}, zone_id} end)

    %{zones: zones, cells: cells}
  end

  @doc "查询指定世界与分区占用的全部 32 m 行政格，返回闭区间宏格矩形列表 `[{{x0, z0}, {x1, z1}}]`（供 Sov-5 冻结区域匹配）。"
  @spec zone_boxes(String.t(), pos_integer()) :: [
          {{integer(), integer()}, {integer(), integer()}}
        ]
  def zone_boxes(world_id, zone_id)
      when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 do
    size = Contract.cell_size_m()

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      SELECT zx, zz
      FROM sovereignty_zone_cells
      WHERE world_id = $1 AND zone_id = $2
      ORDER BY zx ASC, zz ASC
      """,
      [world_id, zone_id]
    ).rows
    |> Enum.map(fn [zx, zz] ->
      {{zx * size, zz * size}, {zx * size + size - 1, zz * size + size - 1}}
    end)
  end

  defp fetch_zone(world_id, zone_id) do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT name, sovereign_id, security_tier, tax_bps, land_policy
           FROM sovereignty_zones
           WHERE world_id = $1 AND zone_id = $2
           """,
           [world_id, zone_id]
         ).rows do
      [[name, sovereign_id, tier_str, tax_bps, raw_policy]] ->
        {:ok, tier} = Contract.normalize_security_tier(tier_str)
        format_zone(world_id, zone_id, name, sovereign_id, tier, tax_bps, raw_policy || %{})

      [] ->
        nil
    end
  end

  defp validate_sovereign(nil), do: :ok

  defp validate_sovereign(org_id) when is_integer(org_id) and org_id > 0 do
    case Repo.get(Org, org_id) do
      %Org{kind: kind} when kind in ["nation", "alliance"] -> :ok
      _ -> {:error, :sovereign_not_found}
    end
  end

  defp validate_sovereign(_), do: {:error, :sovereign_not_found}

  defp format_zone(world_id, zone_id, name, sovereign_id, tier, tax_bps, raw_policy) do
    %{
      world_id: world_id,
      zone_id: zone_id,
      name: name,
      sovereign_id: sovereign_id,
      security_tier: tier,
      tax_bps: tax_bps,
      raw_land_policy: raw_policy,
      land_policy: Contract.merge_land_policy(tier, sovereign_id, raw_policy)
    }
  end
end
