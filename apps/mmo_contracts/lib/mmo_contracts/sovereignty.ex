defmodule MmoContracts.Sovereignty do
  @moduledoc """
  全局系统功能（Sov-3）：宏观国家主权 32 m 行政分区与建地政策（`LandPolicy`）纯契约（SSOT）。

  依据：
  - `docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md` §5
  - `../Voxim/Docs/Factions.md` §5.1–5.2（固定 32 m × 32 m 行政网格，对齐 2×2 chunk）

  本模块无进程、无数据库，供 `DataService.Sovereignty`、`WorldServer.Sovereignty` 与
  `VoxelRegion.World.Claims` 共同消费，确保主权建地政策只定义一次（DRY）。
  """

  alias MmoContracts.OrgPermissions

  @cell_size_m 32
  @security_tiers [:city, :high_sec, :low_sec, :warzone, :null_sec]
  @security_tier_strings Map.new(@security_tiers, fn t -> {Atom.to_string(t), t} end)

  @type security_tier :: :city | :high_sec | :low_sec | :warzone | :null_sec
  @type holder_kind :: :character | :guild

  @doc "全服统一归属空间单位边长（32 m，对齐 2×2 chunk；行政主权与个人/公会地块共用唯一真值）。"
  @spec cell_size_m() :: 32
  def cell_size_m, do: @cell_size_m

  @doc "与 `cell_size_m/0` 同义：返回全服统一地块归属单位边长（32 m）。"
  @spec unit_size_m() :: 32
  def unit_size_m, do: @cell_size_m

  @doc "单个标准归属单位面积（32 × 32 = 1024 m²）。"
  @spec unit_area_m2() :: 1024
  def unit_area_m2, do: @cell_size_m * @cell_size_m

  @doc "单个 32 m 归属单位 `{ux, uz}` 对应的闭区间宏格矩形 `{min_xz, max_xz}`。"
  @spec unit_bounds({integer(), integer()}) :: {{integer(), integer()}, {integer(), integer()}}
  def unit_bounds({ux, uz}) when is_integer(ux) and is_integer(uz) do
    {{ux * @cell_size_m, uz * @cell_size_m},
     {ux * @cell_size_m + @cell_size_m - 1, uz * @cell_size_m + @cell_size_m - 1}}
  end

  @doc "校验闭区间宏格矩形 `{min_xz, max_xz}` 是否严格对齐全服 32 m 归属单位网格。"
  @spec unit_aligned_rect?({integer(), integer()}, {integer(), integer()}) :: boolean()
  def unit_aligned_rect?({x0, z0}, {x1, z1})
      when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) and
             x0 <= x1 and z0 <= z1 do
    Integer.mod(x0, @cell_size_m) == 0 and
      Integer.mod(z0, @cell_size_m) == 0 and
      Integer.mod(x1 + 1, @cell_size_m) == 0 and
      Integer.mod(z1 + 1, @cell_size_m) == 0
  end

  def unit_aligned_rect?(_, _), do: false

  @doc "将任意闭区间宏格矩形对齐扩整到覆盖其全部 32 m 归属单位的规范边界。"
  @spec snap_rect_to_units({integer(), integer()}, {integer(), integer()}) ::
          {{integer(), integer()}, {integer(), integer()}}
  def snap_rect_to_units({x0, z0}, {x1, z1})
      when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) and
             x0 <= x1 and z0 <= z1 do
    {ux0, uz0} = cell_of(x0, z0)
    {ux1, uz1} = cell_of(x1, z1)

    {{ux0 * @cell_size_m, uz0 * @cell_size_m},
     {ux1 * @cell_size_m + @cell_size_m - 1, uz1 * @cell_size_m + @cell_size_m - 1}}
  end

  @doc """
  计算一组 32 m 归属单位拼接后的纯外轮廓边集合（单位格顶点坐标对，自动消除内部共享接缝）。
  用于验证 L 形、T 形、带飞地空洞等非方形拼接领地的外边界完整性。
  """
  @spec exterior_edges([{integer(), integer()}]) :: [
          {{integer(), integer()}, {integer(), integer()}}
        ]
  def exterior_edges(units) when is_list(units) do
    set = MapSet.new(units)

    Enum.flat_map(set, fn {ux, uz} ->
      edges = []

      edges =
        if MapSet.member?(set, {ux, uz - 1}), do: edges, else: [{{ux, uz}, {ux + 1, uz}} | edges]

      edges =
        if MapSet.member?(set, {ux, uz + 1}),
          do: edges,
          else: [{{ux, uz + 1}, {ux + 1, uz + 1}} | edges]

      edges =
        if MapSet.member?(set, {ux - 1, uz}), do: edges, else: [{{ux, uz}, {ux, uz + 1}} | edges]

      if MapSet.member?(set, {ux + 1, uz}),
        do: edges,
        else: [{{ux + 1, uz}, {ux + 1, uz + 1}} | edges]
    end)
    |> Enum.sort()
  end

  @doc "规范安全等级列表。"
  @spec security_tiers() :: [security_tier()]
  def security_tiers, do: @security_tiers

  @doc "校验并规范化安全等级（接受原子或字符串）。"
  @spec normalize_security_tier(atom() | String.t()) ::
          {:ok, security_tier()} | {:error, :invalid_security_tier}
  def normalize_security_tier(tier) when tier in @security_tiers, do: {:ok, tier}

  def normalize_security_tier(tier) when is_binary(tier) do
    case Map.fetch(@security_tier_strings, tier) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, :invalid_security_tier}
    end
  end

  def normalize_security_tier(_), do: {:error, :invalid_security_tier}

  @doc "宏格 XZ 坐标换算到 32 m 行政网格坐标（严格使用 `Integer.floor_div/2` 处理负坐标）。"
  @spec cell_of(integer(), integer()) :: {integer(), integer()}
  def cell_of(x, z) when is_integer(x) and is_integer(z),
    do: {Integer.floor_div(x, @cell_size_m), Integer.floor_div(z, @cell_size_m)}

  @doc "计算闭区间宏格矩形 `{min_xz, max_xz}` 覆盖的全部 32 m 行政网格坐标列表（有序去重）。"
  @spec cells_in_rect({integer(), integer()}, {integer(), integer()}) :: [{integer(), integer()}]
  def cells_in_rect({x0, z0}, {x1, z1})
      when is_integer(x0) and is_integer(z0) and is_integer(x1) and is_integer(z1) and
             x0 <= x1 and z0 <= z1 do
    {zx0, zz0} = cell_of(x0, z0)
    {zx1, zz1} = cell_of(x1, z1)
    for zx <- zx0..zx1, zz <- zz0..zz1, do: {zx, zz}
  end

  @doc "未划区坐标的默认无主零安分区视图。"
  @spec unclaimed_zone() :: map()
  def unclaimed_zone do
    %{
      zone_id: nil,
      name: "无主荒野",
      sovereign_id: nil,
      security_tier: :null_sec,
      tax_bps: 0,
      land_policy: default_land_policy(:null_sec, nil)
    }
  end

  @doc "按安全等级与主权政体推导默认建地政策（`LandPolicy`）。"
  @spec default_land_policy(security_tier(), pos_integer() | nil) :: map()
  def default_land_policy(:city, _sovereign_id) do
    %{
      free_claim: false,
      approval_mode: :government_or_city_plan,
      allowed_claimants: :none,
      allow_guild_claim: false,
      forbidden_radius_m: 0,
      required_guild_id: nil
    }
  end

  def default_land_policy(:warzone, _sovereign_id) do
    %{
      free_claim: false,
      approval_mode: :warzone_prohibited,
      allowed_claimants: :none,
      allow_guild_claim: false,
      forbidden_radius_m: 0,
      required_guild_id: nil
    }
  end

  def default_land_policy(tier, _sovereign_id) when tier in [:high_sec, :low_sec] do
    %{
      free_claim: true,
      approval_mode: :free,
      allowed_claimants: :any,
      allow_guild_claim: true,
      forbidden_radius_m: 0,
      required_guild_id: nil
    }
  end

  def default_land_policy(:null_sec, nil) do
    %{
      free_claim: true,
      approval_mode: :free,
      allowed_claimants: :any,
      allow_guild_claim: true,
      forbidden_radius_m: 0,
      required_guild_id: nil
    }
  end

  def default_land_policy(:null_sec, sovereign_id)
      when is_integer(sovereign_id) and sovereign_id > 0 do
    %{
      free_claim: true,
      approval_mode: :sovereign_policy,
      allowed_claimants: :alliance_only,
      allow_guild_claim: true,
      forbidden_radius_m: 0,
      required_guild_id: nil
    }
  end

  @doc "将持久化的自定义 `land_policy` 覆盖合并到默认建地政策中（兼容字符串与原子键）。"
  @spec merge_land_policy(security_tier(), pos_integer() | nil, map()) :: map()
  def merge_land_policy(security_tier, sovereign_id, overrides) when is_map(overrides) do
    base = default_land_policy(security_tier, sovereign_id)

    Enum.reduce(overrides, base, fn {k, v}, acc ->
      case normalize_policy_entry(k, v) do
        {:ok, key, val} -> Map.put(acc, key, val)
        :ignore -> acc
      end
    end)
  end

  @doc """
  裁决一次圈地意图是否符合主权建地政策：
  - `zones_for_rect`：矩形覆盖的去重分区列表（空列表按无主零安处理）；
  - `actor`：角色上下文（`cid`, `guild_id`, `nation_id`, `guild_permissions`）；
  - `rect`：`{min_xz, max_xz}`；
  - `holder_kind`：`:character`（个人认领）或 `:guild`（公会圈地）。
  """
  @spec evaluate_claim(
          [map()],
          map(),
          {{integer(), integer()}, {integer(), integer()}},
          holder_kind()
        ) ::
          :ok
          | {:error,
             :claim_crosses_sovereignty_boundary
             | :claim_policy_denied
             | :claim_forbidden_zone
             | :guild_membership_required
             | :sovereign_membership_required
             | :guild_claim_permission_required}
  def evaluate_claim(zones_for_rect, actor, rect, holder_kind \\ :character)
      when is_list(zones_for_rect) and is_map(actor) and holder_kind in [:character, :guild] do
    evaluate_land(zones_for_rect, actor, rect, holder_kind, :claim)
  end

  @doc "重摆沿用全部分区限制，已有公会地块的建造权限由寄存库持有人校验。"
  def evaluate_restore(zones, actor, rect, holder_kind) do
    evaluate_land(zones, actor, rect, holder_kind, :restore)
  end

  defp evaluate_land(zones_for_rect, actor, {min_xz, max_xz}, holder_kind, operation) do
    zones = if zones_for_rect == [], do: [unclaimed_zone()], else: zones_for_rect

    sovereigns = zones |> Enum.map(&Map.get(&1, :sovereign_id)) |> Enum.uniq()
    tiers = zones |> Enum.map(&Map.get(&1, :security_tier, :null_sec)) |> Enum.uniq()

    cond do
      length(sovereigns) > 1 or length(tiers) > 1 ->
        {:error, :claim_crosses_sovereignty_boundary}

      true ->
        Enum.reduce_while(zones, :ok, fn zone, :ok ->
          case check_single_zone(zone, actor, min_xz, max_xz, holder_kind, operation) do
            :ok -> {:cont, :ok}
            {:error, _} = err -> {:halt, err}
          end
        end)
    end
  end

  @doc "闭区间矩形 `[x0..x1] × [z0..z1]` 与圆心在原点、半径 `r` 的禁认领圆盘精确相交判定。"
  @spec rect_intersects_disk?({integer(), integer()}, {integer(), integer()}, non_neg_integer()) ::
          boolean()
  def rect_intersects_disk?({x0, z0}, {x1, z1}, r) when is_integer(r) and r > 0 do
    nx =
      cond do
        x1 < 0 -> x1
        x0 > 0 -> x0
        true -> 0
      end

    nz =
      cond do
        z1 < 0 -> z1
        z0 > 0 -> z0
        true -> 0
      end

    nx * nx + nz * nz <= r * r
  end

  def rect_intersects_disk?(_min, _max, _r), do: false

  defp check_single_zone(zone, actor, min_xz, max_xz, holder_kind, operation) do
    tier = Map.get(zone, :security_tier, :null_sec)
    sovereign_id = Map.get(zone, :sovereign_id)
    policy = merge_land_policy(tier, sovereign_id, Map.get(zone, :land_policy, %{}))
    req_guild = Map.get(policy, :required_guild_id)
    forbid_r = Map.get(policy, :forbidden_radius_m, 0)
    actor_guild = Map.get(actor, :guild_id)
    actor_nation = Map.get(actor, :nation_id)
    actor_perms = Map.get(actor, :guild_permissions, [])

    cond do
      policy.free_claim != true ->
        {:error, :claim_policy_denied}

      is_integer(req_guild) and req_guild > 0 and actor_guild != req_guild ->
        {:error, :guild_membership_required}

      policy.allowed_claimants == :alliance_only and is_integer(sovereign_id) and
          actor_nation != sovereign_id ->
        {:error, :sovereign_membership_required}

      is_integer(forbid_r) and forbid_r > 0 and rect_intersects_disk?(min_xz, max_xz, forbid_r) ->
        {:error, :claim_forbidden_zone}

      holder_kind == :guild and policy.allow_guild_claim != true ->
        {:error, :claim_policy_denied}

      operation == :claim and holder_kind == :guild and
          (not is_integer(actor_guild) or actor_guild <= 0 or
             not OrgPermissions.has?(actor_perms, :claim_guild_plot)) ->
        {:error, :guild_claim_permission_required}

      true ->
        :ok
    end
  end

  defp normalize_policy_entry(k, v) when k in [:free_claim, "free_claim"] and is_boolean(v),
    do: {:ok, :free_claim, v}

  defp normalize_policy_entry(k, v)
       when k in [:allow_guild_claim, "allow_guild_claim"] and is_boolean(v),
       do: {:ok, :allow_guild_claim, v}

  defp normalize_policy_entry(k, v)
       when k in [:forbidden_radius_m, "forbidden_radius_m"] and is_integer(v) and v >= 0,
       do: {:ok, :forbidden_radius_m, v}

  defp normalize_policy_entry(k, v)
       when k in [:required_guild_id, "required_guild_id"] and (is_nil(v) or is_integer(v)),
       do: {:ok, :required_guild_id, v}

  defp normalize_policy_entry(k, v) when k in [:allowed_claimants, "allowed_claimants"] do
    case v do
      a when a in [:none, :any, :alliance_only, :friendly_and_above, :public_with_rent] ->
        {:ok, :allowed_claimants, a}

      "none" ->
        {:ok, :allowed_claimants, :none}

      "any" ->
        {:ok, :allowed_claimants, :any}

      "alliance_only" ->
        {:ok, :allowed_claimants, :alliance_only}

      "friendly_and_above" ->
        {:ok, :allowed_claimants, :friendly_and_above}

      "public_with_rent" ->
        {:ok, :allowed_claimants, :public_with_rent}

      _ ->
        :ignore
    end
  end

  defp normalize_policy_entry(_, _), do: :ignore
end
