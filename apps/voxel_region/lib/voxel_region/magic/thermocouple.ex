defmodule VoxelRegion.Magic.Thermocouple do
  @moduledoc """
  热电偶的纯蓝图构造器。铜探针朝 −X，热电石在其背后，+Z 探针面显示温区。
  读数、比较与调色均由目录 IR 表达，挂点只保存目录身份和原始字节。
  """
  alias VoxelRegion.Magic.CouplingProgram

  @defaults [
    min_k: 1358,
    max_k: 1500,
    below_rgb12: 0xF22,
    in_range_rgb12: 0x2E4,
    above_rgb12: 0xFA1,
    power_w: 10,
    energy_j: 20_000,
    size_mm: 108
  ]

  @doc """
  编译 IR v2，返回 `{:ok, bytes}` 或明确错误。闭区间 `min_k..max_k` 以 0.1 K 为步长。
  三色依次为 `below_rgb12`、`in_range_rgb12` 和 `above_rgb12`，零为默认暖光。
  可指定 `power_w`、`energy_j` 和球形拟态半径 `size_mm`。
  """
  def indicator_ir(catalog, opts \\ []) do
    with {:ok, source} <- compile(catalog, opts), do: {:ok, source.bytes}
  end

  @doc "按与 indicator_ir/2 相同的参数构造可直接交给 Prefab.encode/1 的双微格固定件。"
  def definition(catalog, opts \\ []) do
    with {:ok, source} <- compile(catalog, opts) do
      tip = {0, 0, 0}
      host = {1, 0, 0}
      part = %{id: "probe", role: :fixed, cells: [micro: tip, micro: host]}

      mount = %{
        id: "indicator",
        part: part.id,
        cell: {:micro, tip},
        face: 6,
        program: {:indicator, source.w, source.j},
        source: Map.take(source, [:digest, :bytes])
      }

      {:ok,
       %{
         cells: [{tip, 24}, {host, 43}],
         children: [],
         mechanism: %{parts: [part], mounts: [mount]}
       }}
    end
  end

  @doc "采用炼铜闭区间 1358..1500 K 和红、绿、琥珀三色的默认蓝图。"
  def copper_smelt_probe(catalog), do: definition(catalog)

  defp compile(catalog, opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, args} <- Keyword.validate(opts, @defaults),
         %{
           min_k: lo,
           max_k: hi,
           below_rgb12: red,
           in_range_rgb12: green,
           above_rgb12: amber,
           power_w: w,
           energy_j: j,
           size_mm: size
         } = Map.new(args),
         true <- is_number(lo) and is_number(hi) and 0 <= lo and lo <= hi and hi <= 6553.5,
         a = round(lo * 10),
         b = round(hi * 10),
         true <-
           a / 10 == lo and b / 10 == hi and size in 1..65535 and
             Enum.all?([red, green, amber], &(&1 in 0..4095)),
         rules = rules(a, b, red, green, amber),
         {:ok, bytes} <- CouplingProgram.indicator_bytes(size, w, j, rules),
         {:ok, _} <- CouplingProgram.authored_indicator(catalog, bytes, w, j) do
      {:ok, %{digest: catalog.digest, bytes: bytes, w: w, j: j}}
    else
      false -> {:error, :invalid_options}
      {:error, _} = error -> error
    end
  end

  defp rules(a, b, red, green, amber) do
    # IR v2 按操作码升序编码同一信号的 gt(1)、lt(2)。量程端点无需越界比较。覆盖全量程时以两条互斥条件表达恒真。
    inside = if(a > 0, do: [{1, a - 1}], else: []) ++ if b < 65535, do: [{2, b + 1}], else: []

    ranges =
      if inside == [],
        do: [{[{2, 1}], green}, {[{1, 0}], green}],
        else: [{[{2, a}], red}, {inside, green}, {[{1, b}], amber}]

    encoded =
      for {{reads, color}, priority} <- Enum.with_index(ranges), into: <<>> do
        conditions = for {op, value} <- reads, into: <<>>, do: <<63::16, 16, op, value::16, 255>>
        <<priority, length(reads), conditions::binary, 1, 64::16, 12, color::16, 0>>
      end

    <<length(ranges), encoded::binary>>
  end
end
