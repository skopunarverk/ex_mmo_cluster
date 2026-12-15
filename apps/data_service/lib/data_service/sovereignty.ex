defmodule DataService.Sovereignty do
  @moduledoc """
  全局系统功能（Sov-3）：宏观国家主权 32 m 行政分区的 PostgreSQL 唯一持久真值。

  设计边界：
  - 所有分区与网格均按 `world_id` 严格隔离（主世界 `"qinglan"` 与浮空岛 `"galaxia"` 互不干扰）；
  - 分区属性与格子映射分离存储：改分区归属国、税率或建地政策只需更新 `sovereignty_zones` 一行；
  - `WorldServer.Sovereignty` 启动时调用 `load_world/1` 构建内存 O(1) 查表索引，变更同步落库后刷新内存。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  require Logger

  alias DataService.Repo
  alias DataService.Schema.Org
  alias MmoContracts.Sovereignty, as: Contract

  @doc "创建或更新指定世界的行政分区属性（校验主权政体为 `nation`/`alliance` 或 `nil`）。"
  @spec upsert_zone(map()) :: {:ok, map()} | {:error, term()}
  def upsert_zone(attrs) when is_map(attrs) do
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

      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO sovereignty_zones
          (world_id, zone_id, name, sovereign_id, security_tier, tax_bps, land_policy, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $8)
        ON CONFLICT (world_id, zone_id) DO UPDATE
          SET name = EXCLUDED.name,
              sovereign_id = EXCLUDED.sovereign_id,
              security_tier = EXCLUDED.security_tier,
              tax_bps = EXCLUDED.tax_bps,
              land_policy = EXCLUDED.land_policy,
              updated_at = EXCLUDED.updated_at
        """,
        [world_id, zone_id, name, sovereign_id, tier_str, tax_bps, raw_policy, now]
      )

      {:ok, format_zone(world_id, zone_id, name, sovereign_id, tier, tax_bps, raw_policy)}
    else
      {:error, _} = err -> err
    end
  end

  @doc "创世时在同一事务中写入分区元数据并替换其格集合。"
  def seed_zone_with_cells(attrs, cells) do
    Repo.transaction(fn ->
      case upsert_zone(attrs) do
        {:ok, zone} ->
          case replace_zone_cells(zone.world_id, zone.zone_id, cells) do
            {:ok, _} -> zone
            {:error, reason} -> Repo.rollback({:cells, reason})
          end

        {:error, reason} ->
          Repo.rollback({:zone, reason})
      end
    end)
  end

  @doc "替换指定分区全部格，空集合用于移除已合并分区的覆盖。"
  def replace_zone_cells(world_id, zone_id, cells) do
    Repo.transaction(fn ->
      if is_nil(fetch_zone(world_id, zone_id)), do: Repo.rollback(:zone_not_found)

      Ecto.Adapters.SQL.query!(
        Repo,
        "DELETE FROM sovereignty_zone_cells WHERE world_id = $1 AND zone_id = $2",
        [world_id, zone_id]
      )

      {:ok, count} = assign_cells(world_id, zone_id, cells)
      count
    end)
  end

  @doc "批量将 32 m 网格坐标列表划归指定世界的 `zone_id`（同事务幂等覆盖）。"
  @spec assign_cells(String.t(), pos_integer(), [{integer(), integer()}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def assign_cells(world_id, zone_id, cells)
      when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 and is_list(cells) do
    uniq_cells = Enum.uniq(cells)

    if uniq_cells == [] do
      {:ok, 0}
    else
      case fetch_zone(world_id, zone_id) do
        nil ->
          {:error, :zone_not_found}

        _zone ->
          Repo.transaction(fn ->
            Enum.each(uniq_cells, fn {zx, zz} ->
              Ecto.Adapters.SQL.query!(
                Repo,
                """
                INSERT INTO sovereignty_zone_cells (world_id, zx, zz, zone_id)
                VALUES ($1, $2, $3, $4)
                ON CONFLICT (world_id, zx, zz) DO UPDATE SET zone_id = EXCLUDED.zone_id
                """,
                [world_id, zx, zz, zone_id]
              )
            end)

            length(uniq_cells)
          end)
      end
    end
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
  @spec zone_boxes(String.t(), pos_integer()) :: [{{integer(), integer()}, {integer(), integer()}}]
  def zone_boxes(world_id, zone_id) when is_binary(world_id) and is_integer(zone_id) and zone_id > 0 do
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
