defmodule VoxelRegion.ShardBounds do
  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：`512 m`（`L3 = 8×8 L0`）对齐的完整三维空间分片边界唯一事实源（SSOT）。

  架构铁律 11 保障：
  - 分片按水平 `(rx, rz)` 的 `L3`（8 个 L0 region = 512 m）整数倍划分，**Y 轴永不截断**（完整 XYZ 柱域）；
  - 因 `2^0..2^3 ∈ {1, 2, 4, 8}` 均整除 8，`L0..L3` 永不跨越分片边界，每片 `WorldShard` 同步自持 100% `L0..L3`；
  - 仅 `L4`（16 L0）与 `L5`（32 L0）跨越分片，由独立异步 `VoxelRegion.CoarseAggregator` 独占聚合。
  """

  import Bitwise
  alias VoxelRegion.Spatial

  @l3_span 8

  @enforce_keys [:shard_id]
  defstruct shard_id: "default",
            shard_code: 0,
            rx_min: :neg_inf,
            rx_max: :pos_inf,
            rz_min: :neg_inf,
            rz_max: :pos_inf

  @type bound :: integer() | :neg_inf | :pos_inf
  @type t :: %__MODULE__{
          shard_id: String.t(),
          shard_code: non_neg_integer(),
          rx_min: bound(),
          rx_max: bound(),
          rz_min: bound(),
          rz_max: bound()
        }

  @doc "返回 L3 对齐的 L0 region 步长（8 × 64 m = 512 m）。"
  @spec l3_region_span() :: pos_integer()
  def l3_region_span, do: @l3_span

  @doc """
  校验并构造 `L3`（512 m）对齐的完整 XYZ 分片边界；任一有限边界未按 8 对齐或空区间均显式拒绝。
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, atom()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(%{} = attrs) do
    shard_id = Map.get(attrs, :shard_id, "default")
    shard_code = Map.get(attrs, :shard_code, 0)
    rx_min = Map.get(attrs, :rx_min, :neg_inf)
    rx_max = Map.get(attrs, :rx_max, :pos_inf)
    rz_min = Map.get(attrs, :rz_min, :neg_inf)
    rz_max = Map.get(attrs, :rz_max, :pos_inf)

    cond do
      not (is_binary(shard_id) and byte_size(shard_id) > 0) ->
        {:error, :invalid_shard_id}

      not (is_integer(shard_code) and shard_code >= 0 and shard_code <= 0xFFFFFFFF) ->
        {:error, :invalid_shard_code}

      not valid_axis?(rx_min, rx_max) or not valid_axis?(rz_min, rz_max) ->
        {:error, :unaligned_shard_bounds}

      true ->
        {:ok,
         %__MODULE__{
           shard_id: shard_id,
           shard_code: shard_code,
           rx_min: rx_min,
           rx_max: rx_max,
           rz_min: rz_min,
           rz_max: rz_max
         }}
    end
  end

  @doc "与 `new/1` 相同，非法时抛出 `ArgumentError`。"
  @spec new!(map() | keyword()) :: t()
  def new!(attrs) do
    case new(attrs) do
      {:ok, bounds} -> bounds
      {:error, reason} -> raise ArgumentError, "invalid shard bounds: #{inspect(reason)}"
    end
  end

  @doc "判断 L0 region `{rx, ry, rz}` 是否归属本分片（Y 轴全覆盖）。"
  @spec owns_l0_region?(t() | nil, {integer(), integer(), integer()}) :: boolean()
  def owns_l0_region?(nil, _region), do: true

  def owns_l0_region?(%__MODULE__{rx_min: rxmin, rx_max: rxmax, rz_min: rzmin, rz_max: rzmax}, {rx, _ry, rz}) do
    ge?(rx, rxmin) and lt?(rx, rxmax) and ge?(rz, rzmin) and lt?(rz, rzmax)
  end

  @doc "判断 L0 宏格 `{x, y, z}` 是否归属本分片（Y 轴全覆盖）。"
  @spec owns_cell?(t() | nil, {integer(), integer(), integer()}) :: boolean()
  def owns_cell?(nil, _cell), do: true
  def owns_cell?(%__MODULE__{} = bounds, cell), do: owns_l0_region?(bounds, Spatial.region_of(cell))

  @doc "判断 `level ∈ 0..3` 的 region 是否归属本分片（因 8 对齐，子域绝不跨片）。"
  @spec owns_level_region?(t() | nil, 0..3, {integer(), integer(), integer()}) :: boolean()
  def owns_level_region?(nil, level, _region) when level in 0..3, do: true

  def owns_level_region?(%__MODULE__{} = bounds, level, {rx, ry, rz}) when level in 0..3 do
    owns_l0_region?(bounds, {rx <<< level, ry <<< level, rz <<< level})
  end

  @doc "判断指定 L0 region 是否落在邻片 1-region（64 m）Halo 环带内。"
  @spec in_halo?(t() | nil, {integer(), integer(), integer()}) :: boolean()
  def in_halo?(nil, _region), do: false

  def in_halo?(%__MODULE__{rx_min: rxmin, rx_max: rxmax, rz_min: rzmin, rz_max: rzmax} = bounds, {rx, _ry, rz} = region) do
    not owns_l0_region?(bounds, region) and
      ge?(rx, dec(rxmin)) and lt?(rx, inc(rxmax)) and
      ge?(rz, dec(rzmin)) and lt?(rz, inc(rzmax))
  end

  @doc "判断指定 L0 region 是否为本片最外圈 1 层边界区域（需向相邻分片发布 Halo）。"
  @spec on_inner_border?(t() | nil, {integer(), integer(), integer()}) :: boolean()
  def on_inner_border?(nil, _region), do: false

  def on_inner_border?(%__MODULE__{rx_min: rxmin, rx_max: rxmax, rz_min: rzmin, rz_max: rzmax} = bounds, {rx, _ry, rz} = region) do
    owns_l0_region?(bounds, region) and
      ((is_integer(rxmin) and rx == rxmin) or
         (is_integer(rxmax) and rx == rxmax - 1) or
         (is_integer(rzmin) and rz == rzmin) or
         (is_integer(rzmax) and rz == rzmax - 1))
  end

  @doc "转为传给 `DataService.Voxel.PageStore` 的纯 Map 边界选项（零反向依赖）。"
  @spec to_store_bounds(t() | nil) :: map() | nil
  def to_store_bounds(nil), do: nil

  def to_store_bounds(%__MODULE__{} = b),
    do: %{rx_min: b.rx_min, rx_max: b.rx_max, rz_min: b.rz_min, rz_max: b.rz_max}

  @doc "完整 XYZ 坐标在本片最近的宏格，确定单格邻环归属。"
  def nearest_cell(b, {x, y, z}),
    do: {clamp_cell(x, b.rx_min, b.rx_max), y, clamp_cell(z, b.rz_min, b.rz_max)}

  defp clamp_cell(x, lo, hi) do
    n = Spatial.region_size()

    cond do
      is_integer(lo) and x < lo * n -> lo * n
      is_integer(hi) and x >= hi * n -> hi * n - 1
      true -> x
    end
  end

  @doc "闭球走廊完全位于本片内部时无需枚举边界格。"
  def contains_sweep?(b, {x, y, z}, {u, _, w}, r) do
    owns_cell?(b, {ceil(min(x, u) - r) - 1, floor(y), ceil(min(z, w) - r) - 1}) and
      owns_cell?(b, {floor(max(x, u) + r), floor(y), floor(max(z, w) + r)})
  end

  @doc "将飞行弦段裁至首个出口。半开边界按运动方向取越缝入口格。"
  def cut(nil, segments), do: {segments, nil}

  def cut(bounds, segments) do
    {prefix, tail} =
      Enum.split_while(segments, fn {_, _, _, b} ->
        owns_cell?(bounds, VoxelRegion.Magic.Semblance.macro(b))
      end)

    case tail do
      [] ->
        {prefix, nil}

      [{t0, t1, a, b} | _] ->
        planes = [{0, bounds.rx_min, bounds.rx_max}, {2, bounds.rz_min, bounds.rz_max}]

        exits =
          for {i, lo, hi} <- planes,
              x = elem(a, i),
              y = elem(b, i),
              {bound, dir} <- [{lo, -1}, {hi, 1}],
              is_integer(bound),
              face = bound * Spatial.region_size(),
              (dir == 1 and y >= face and y > x) or (dir == -1 and y < face and y < x),
              do: {max(0.0, (face - x) / (y - x)), i, face, dir}

        {f, _, _, _} = Enum.min(exits)
        t = t0 + (t1 - t0) * f
        alias VoxelRegion.MechanismVector, as: V
        p = V.add(a, V.scale(V.sub(b, a), f))

        {point, cell} =
          Enum.reduce(exits, {p, VoxelRegion.Magic.Semblance.macro(p)}, fn
            {^f, i, face, dir}, {p, cell} ->
              {put_elem(p, i, face), put_elem(cell, i, if(dir < 0, do: face - 1, else: face))}

            _, acc ->
              acc
          end)

        {prefix ++ [{t0, t, a, point}], {t, cell}}
    end
  end

  defp valid_axis?(lo, hi) do
    lo_ok = lo == :neg_inf or (is_integer(lo) and rem(lo, @l3_span) == 0)
    hi_ok = hi == :pos_inf or (is_integer(hi) and rem(hi, @l3_span) == 0)
    order_ok = not (is_integer(lo) and is_integer(hi)) or lo < hi
    lo_ok and hi_ok and order_ok
  end

  defp ge?(_v, :neg_inf), do: true
  defp ge?(v, bound), do: v >= bound

  defp lt?(_v, :pos_inf), do: true
  defp lt?(v, bound), do: v < bound

  defp dec(:neg_inf), do: :neg_inf
  defp dec(v), do: v - 1

  defp inc(:pos_inf), do: :pos_inf
  defp inc(v), do: v + 1
end
