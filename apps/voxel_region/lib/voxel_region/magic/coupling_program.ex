defmodule VoxelRegion.Magic.CouplingProgram do
  @moduledoc """
  玩家装配离线试验的单组 IR v2。试验目录只在内存中派生，既有的目录文件、
  预设与保留编号不变。使用正式的表面锚、无惯性质量球形拟态和运转储能。

  质段两种机械响应各自携带作用半径，组合时共用一个半径。试验的单元数、
  精度与姿态分别沿用目录接触层和速率耦合的基准值。报价只覆盖结构建构与注能，
  调用方负责支付报价和按实际质量分布另算建场功、留存、吞吐与承载。
  """

  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}

  # 离线 IR 的 65、66 属于这个不可变基线的扩展空间，不能随线上新目录滚动解释。
  @base_digest "596cab4c4a7e174bb35c71e3f8e2dc612ca0283e11ef1ac1b81353c95aeaeb06"
  @mass 65
  @damping 66
  @bias 32_768
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }
  @options [radius_m: nil, q_j_kg: 0, b_per_s: 0, size_mm: 250, energy_j: 100_000]

  @doc "试验 IR 对应的已发布基线文件，独立于当前生产目录选择。"
  @spec base_path() :: Path.t()
  def base_path, do: Path.join(Path.dirname(Catalog.published_path()), "#{@base_digest}.json")

  @doc "核对发布字节摘要，追加试验符号，交给正式目录入口校验并解码。"
  @spec catalog() :: Catalog.t()
  def catalog do
    bytes = File.read!(base_path())

    unless Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == @base_digest,
      do: raise(ArgumentError, "发布魔法目录的字节与摘要不符")

    %{"version" => 6, "symbols" => symbols} = json = Jason.decode!(bytes)
    radius = slot("radius_cm_raw", 1, 65_535)

    mass =
      response(symbols, "cpl.contact", @mass, "cpl.mass_coupling", [
        radius,
        slot("q_floor_raw", 0, 65_535),
        slot("q_milli_raw", 0, 999)
      ])

    damping =
      response(symbols, "cpl.rate", @damping, "cpl.radial_damping", [
        radius,
        slot("b_centi_raw", 1, 10_000)
      ])

    Catalog.decode(Jason.encode!(%{json | "symbols" => symbols ++ [mass, damping]}))
  end

  defp slot(name, min, max) do
    %{"name" => name, "class" => "lin16", "unit" => "raw", "min" => min, "max" => max}
  end

  defp response(symbols, template, index, id, params) do
    symbols
    |> Enum.find(&(&1["id"] == template))
    |> Map.take(~w(phase units precision pose))
    |> Map.merge(%{
      "index" => index,
      "id" => id,
      "section" => "quality",
      "property_class" => "mechanical",
      "max_per_group" => 1,
      "requires_all" => ["anchor:form#surface"],
      "params" => params
    })
  end

  @doc """
  将 SI 参数编成可建构的试验 IR。必填 `radius_m`，范围 0.01..655.35 m，分度 0.01 m。
  `q_j_kg` 默认 0，范围 −32768..32767.999 J/kg，分度 0.001。
  `b_per_s` 默认 0，范围 0..100 /s，分度 0.01。
  `size_mm` 是拟态球半径（默认 250 mm），`energy_j` 是运转储能（默认 100000 J）。
  所有数值必须可精确编码。两项响应全关时保留零强度吸斥符号作为对照。
  """
  @spec compile(Catalog.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def compile(%Catalog{} = catalog, opts) do
    with {:ok, bytes} <- encode_mechanical(opts),
         {:ok, _, _, _} <- checked(catalog, bytes),
         do: {:ok, bytes}
  end

  @doc "从参数直接建立独立机械驱动，编码后只解码和报价一次。"
  def mechanical(catalog, opts, id) do
    with {:ok, bytes} <- encode_mechanical(opts), do: build(catalog, bytes, id)
  end

  defp encode_mechanical(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, args} <- Keyword.validate(opts, @options),
         {:ok, r} <- fixed(args, :radius_m, 100, 1..65_535),
         {:ok, q} <- fixed(args, :q_j_kg, 1000, -32_768_000..32_767_999),
         {:ok, b} <- fixed(args, :b_per_s, 100, 0..10_000),
         {:ok, size} <- fixed(args, :size_mm, 1, 0..65_535),
         {:ok, energy} <- dec(args[:energy_j], 0) do
      quality = encode_quality(r, q, b)

      {:ok, encode(size, quality, energy)}
    else
      false -> {:error, :invalid_options}
      {:error, _} = error -> error
    end
  end

  @doc "用正式发光符号 16 构造独立的表面发光驱动，功率与装载均按十进槽校验。"
  def glow(catalog, power_w, energy_j, id) do
    with {:ok, power} <- encode_power(power_w),
         {:ok, energy} <- dec(energy_j, 0),
         bytes = encode(250, <<1, 16::16, power::binary>>, energy),
         {:ok, group, nil, quote} <- checked(catalog, bytes, :glow) do
      drive = Structure.new(id, group, quote, 0)

      if power_w <= drive.phi_cap_w,
        do: {:ok, %{unit: nil, drive: drive, quote: quote}},
        else: {:error, :throughput}
    end
  end

  defp encode_power(w) do
    case dec(w, 0) do
      {:ok, _} = ok -> ok
      _ -> {:error, {:invalid_parameter, :glow_w}}
    end
  end

  defp encode(size, quality, energy) do
    # 〈附〉指向表面（无前组引用），〈形〉为球，无质量槽值，〈蓄〉后不附动作与规则。

    <<2, 1, 1, 8::16, 0xFF, 0, 1, 2::16, 0, size::16, 0::48, quality::binary, 1, 27::16,
      energy::binary, 0, 0>>
  end

  defp fixed(args, key, scale, first..last//1) do
    value = args[key]

    if is_number(value) and value >= first / scale and value <= last / scale and
         round(value * scale) / scale == value do
      {:ok, round(value * scale)}
    else
      {:error, {:invalid_parameter, key}}
    end
  end

  # IR v2 的 dec 用最小十进指数，尾数不超过 12 位。禁止把不可表示的储能截断。
  defp dec(j, e) when is_integer(j) and j in 1..4095, do: {:ok, <<e::4, j::12>>}

  defp dec(j, e) when is_integer(j) and j > 4095 and rem(j, 10) == 0 and e < 15,
    do: dec(div(j, 10), e + 1)

  defp dec(_, _), do: {:error, {:invalid_parameter, :energy_j}}

  defp encode_quality(r, 0, b) when b > 0, do: <<1, @damping::16, r::16, b::16>>

  defp encode_quality(r, q, b) do
    # q 以向下取整的整数部和非负千分部保存。−0.001 = −1 + 999/1000。
    whole = Integer.floor_div(q, 1000) + @bias
    mass = <<@mass::16, r::16, whole::16, Integer.mod(q, 1000)::16>>
    if b == 0, do: <<1, mass::binary>>, else: <<2, mass::binary, @damping::16, r::16, b::16>>
  end

  @doc """
  从收到的 IR 重新解码、校验组合和报价，构造出生拍为 0 的结构值。
  使用距施法点 3 m、293.15 K 的试验环境，按目录施法者满额能力判定上限。
  返回的 `quote.total_mj` 须由装配入口按实际余额结算。
  """
  @spec build(Catalog.t(), binary(), Structure.id()) ::
          {:ok, %{unit: map(), drive: Structure.t(), quote: map()}} | {:error, term()}
  def build(%Catalog{} = catalog, bytes, {seq, n} = id)
      when is_binary(bytes) and is_integer(seq) and seq >= 0 and is_integer(n) and n >= 0 do
    with {:ok, group, unit, quote} <- checked(catalog, bytes) do
      {:ok, %{unit: unit, drive: Structure.new(id, group, quote, 0), quote: quote}}
    end
  end

  def build(_, _, _), do: {:error, :invalid_input}

  defp checked(catalog, bytes, kind \\ :mechanical) do
    with {:ok, %Program{kind: :structure, groups: [group]} = program} <-
           Program.decode_ir(bytes, catalog),
         {:ok, unit} <- unit(kind, group),
         quote = Cost.quote_structure(program, catalog, @site),
         [] <- quote.rejects,
         nil <-
           Cost.staged_failure(
             quote,
             round(catalog.caster.capacity_j * 1000),
             catalog.caster.resolution_omega
           ) do
      {:ok, group, unit, quote}
    else
      {:error, _} = error -> error
      {:ok, _} -> {:error, :unsupported_program}
      [_ | _] = rejects -> {:error, {:quote_rejected, rejects}}
      {_, _, cause} -> {:error, {:caster_limit, cause}}
    end
  end

  # 正式 IR 可包含其他形态、触发或运动指令。此试验只接纳能完整执行的组合。
  defp unit(:glow, %Program.Group{quality: [%{id: "cpl.glow"}]}), do: {:ok, nil}

  defp unit(:mechanical, %Program.Group{
         form_anchor: %{id: "anchor.surface"},
         ref_anchors: [],
         shape: [%{id: "form.semblance", params: %{"shape" => "sphere", "mass_g" => nil}}],
         quality: quality,
         motion: [],
         rules: []
       }),
       do: responses(quality)

  defp unit(_, _), do: {:error, :unsupported_program}

  defp responses([%{id: "cpl.mass_coupling", params: m}]), do: response_unit(m, nil)
  defp responses([%{id: "cpl.radial_damping", params: b}]), do: response_unit(nil, b)

  defp responses([%{id: "cpl.mass_coupling", params: m}, %{id: "cpl.radial_damping", params: b}]) do
    if m["radius_cm_raw"] == b["radius_cm_raw"],
      do: response_unit(m, b),
      else: {:error, :radius_mismatch}
  end

  defp responses(_), do: {:error, :unsupported_program}

  defp response_unit(m, b) do
    q = if m, do: (m["q_floor_raw"] - @bias) * 1000 + m["q_milli_raw"], else: 0

    {:ok,
     %{
       radius_m: (m || b)["radius_cm_raw"] / 100,
       q_j_kg: q / 1000,
       b_per_s: if(b, do: b["b_centi_raw"] / 100, else: 0.0)
     }}
  end
end
