defmodule VoxelRegion.Magic.CouplingProgram do
  @moduledoc """
  玩家装配挂点的单组 IR v2。机械响应使用当前正式发布目录。
  机械和原生发光驱动使用表面锚、无质量球形拟态和储能。
  玩家术式使用冻结的生产目录，允许手锚和表面锚。热板需要有质量的球形拟态。

  质段两种机械响应各自携带作用半径，组合时共用一个半径。响应的单元数、
  精度与姿态分别沿用目录接触层和速率耦合的基准值。报价只覆盖结构建构与注能，
  调用方负责支付报价和按实际质量分布另算建场功、留存、吞吐与承载。
  """

  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}

  # 旧版兼容性测试使用的历史目录，不参与挂点编译。
  @base_digest "596cab4c4a7e174bb35c71e3f8e2dc612ca0283e11ef1ac1b81353c95aeaeb06"
  # VXPD v7–v9 原始术式按冻结的生产目录读回。更新当前目录时旧蓝图仍可解码。
  @authored_digests [
    Base.decode16!(Catalog.published_digest(), case: :lower),
    Base.decode16!("e893728a193582eb1a1073d516c34fb54e289452b264b29d47e6c85a9e9aa486",
      case: :lower
    ),
    Base.decode16!("f49caac7adb263d0cdf90870707dcb8799b25b03ecc2e0cf439ea357f79ae5e4",
      case: :lower
    ),
    Base.decode16!("5d170f2b6bb43c36d1f7514fc39cef419943e91551b3e446dd2fe0b1a8797605",
      case: :lower
    ),
    Base.decode16!("17277807664736b9af6837b1a7b5c9dded80b696b9c340a6ec55b571a2ac510a",
      case: :lower
    ),
    Base.decode16!("c93b455e88d5006496a49fb21f7da1c0b8ed8006e17a4b348d819bdf3280954b",
      case: :lower
    ),
    Base.decode16!("7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8",
      case: :lower
    ),
    Base.decode16!("000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2",
      case: :lower
    ),
    Base.decode16!("8d1d4310478f8aa8af0d92412a90285a903ba7438e4fc8be545ca9016cd9a5be",
      case: :lower
    )
  ]
  @mass 66
  @damping 67
  @bias 32_768
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }
  @options [radius_m: nil, q_j_kg: 0, b_per_s: 0, size_mm: 250, energy_j: 100_000]

  @doc "未包含机械响应的历史发布目录。"
  @spec base_path() :: Path.t()
  def base_path, do: Path.join(Path.dirname(Catalog.published_path()), "#{@base_digest}.json")

  @doc "按 v7–v9 定义中冻结的生产目录摘要读回原始语义。"
  def authored_catalog(digest) when digest in @authored_digests do
    file = Base.encode16(digest, case: :lower) <> ".json"
    catalog = Catalog.load(Path.join(Path.dirname(Catalog.published_path()), file))
    if catalog.digest != digest, do: raise(ArgumentError, "挂点术式目录的字节与摘要不符")
    {:ok, catalog}
  end

  def authored_catalog(_), do: {:error, :unsupported_catalog}

  @doc "加载与 World 共用的正式发布目录。"
  @spec catalog() :: Catalog.t()
  def catalog, do: Catalog.load(Catalog.published_path())

  @doc """
  将 SI 参数编成可建构的挂点 IR。必填 `radius_m`，范围 0.01..655.35 m，分度 0.01 m。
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
         {:ok, energy} <- positive_dec(args[:energy_j], :energy_j) do
      quality = encode_quality(r, q, b)

      {:ok, encode(size, quality, energy)}
    else
      false -> {:error, :invalid_options}
      {:error, _} = error -> error
    end
  end

  @doc "用正式发光符号 16 构造独立的表面发光驱动，功率与装载均按十进槽校验。"
  def glow(catalog, power_w, energy_j, id) do
    with {:ok, power} <- positive_dec(power_w, :glow_w),
         {:ok, energy} <- positive_dec(energy_j, :energy_j),
         bytes = encode(250, <<1, 16::16, power::binary>>, energy),
         {:ok, %{groups: [group]}, nil, quote} <- checked(catalog, bytes, :glow) do
      drive = Structure.new(id, group, quote, 0)

      if power_w <= drive.phi_cap_w,
        do: {:ok, %{unit: nil, drive: drive, quote: quote}},
        else: {:error, :throughput}
    end
  end

  @doc "按原 IR 验签与报价。保留源组供每次安装建构，功率及储能字段只作一致性检查。"
  def authored_glow(%Catalog{digest: digest} = catalog, bytes, w, j)
      when digest in @authored_digests do
    with {:ok, %{groups: [group]}, target_w, quote} <- checked(catalog, bytes, {:authored, w, j}) do
      # 初始功率受报价的容量检查约束。响应的目标也须在吞吐内，避免运行时裁剪。
      if target_w <= quote.phi_cap_w,
        do: {:ok, %{digest: catalog.digest, bytes: bytes, group: group, quote: quote}},
        else: {:error, :throughput}
    end
  end

  @doc "按冻结目录校验贴面指示术式，逐条检查主响应与备用响应的调光吞吐。"
  def authored_indicator(%Catalog{digest: digest} = catalog, bytes, w, j)
      when digest in @authored_digests and is_binary(bytes) and w in 0..0xFFFFFFFF and
             j in 1..0xFFFFFFFF do
    with {:ok, %{groups: [group]} = program, peak, quote} <-
           checked(catalog, bytes, {:indicator, w, j}) do
      if peak <= quote.phi_cap_w,
        do: {:ok, %{digest: digest, bytes: bytes, program: program, group: group, quote: quote}},
        else: {:error, :throughput}
    end
  end

  def authored_indicator(_, _, _, _), do: {:error, :unsupported_program}

  @doc "按贴面灯的发布约束复核存档中可执行的能力及主备响应。熄灯仍保留发光能力。"
  def valid_indicator?(%Structure{glow_capable: true} = s) do
    s.c_th_j_per_k == nil and s.e_th_mj == 0 and not s.cold_port and s.kinetic_mj == 0 and
      s.contact_layer == nil and s.rate_mods == %{} and s.activity == nil and
      s.anima_enabled == nil and s.absorber == nil and s.harvest_enabled == nil and
      s.receive_enabled == nil and s.appearance == nil and s.hinge == nil and
      s.vent == nil and s.fold == nil and
      match?({:ok, peak} when peak <= s.phi_cap_w, indicator_peak(s.rules, s.glow_w))
  end

  def valid_indicator?(_), do: false

  defp indicator_peak(rules, w) when length(rules) <= 4 do
    # 固定件只执行调光。备用响应与主响应受同一白名单和峰值吞吐约束。
    rules
    |> Enum.flat_map(&(&1.responses ++ List.wrap(&1.backup_response)))
    |> Enum.reduce_while({:ok, w}, fn
      %{id: "resp.adjust", params: %{"knob_id" => "glow.color"}}, acc ->
        {:cont, acc}

      %{id: "resp.adjust", params: %{"knob_id" => "glow.power", "value_raw" => target}},
      {:ok, peak} ->
        {:cont, {:ok, max(peak, target)}}

      _, _ ->
        {:halt, {:error, :unsupported_program}}
    end)
  end

  defp indicator_peak(_, _), do: {:error, :unsupported_program}

  @doc "编译温区灯的无质量球形拟态，复用挂点功率和装载的精确十进编码。"
  def indicator_bytes(size, w, j, rules) do
    with {:ok, power} <- positive_dec(w, :glow_w),
         {:ok, energy} <- positive_dec(j, :energy_j) do
      {:ok, encode(size, <<1, 16::16, power::binary>>, energy, rules)}
    end
  end

  @doc "按原程序核对热板装载与建构报价。准入使用完整程序，挂点不接受冷源或零显热。"
  def authored_thermal(%Catalog{digest: digest} = catalog, bytes, j)
      when digest in @authored_digests do
    with {:ok, %{groups: [group]} = program, nil, quote} <- checked(catalog, bytes, {:thermal, j}) do
      if quote.e_th0_mj > 0 do
        {:ok,
         %{digest: catalog.digest, bytes: bytes, program: program, group: group, quote: quote}}
      else
        {:error, :unsupported_program}
      end
    end
  end

  defp positive_dec(value, key) do
    case Program.encode_dec(value) do
      {:ok, _} = ok when value > 0 -> ok
      _ -> {:error, {:invalid_parameter, key}}
    end
  end

  defp encode(size, quality, energy, rules \\ <<0>>) do
    # 〈附〉指向表面（无前组引用），〈形〉为球，无质量槽值，〈蓄〉后无运动指令，规则按传入顺序排列。

    <<2, 1, 1, 8::16, 0xFF, 0, 1, 2::16, 0, size::16, 0::48, quality::binary, 1, 27::16,
      energy::binary, 0, rules::binary>>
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

  defp encode_quality(r, 0, b) when b > 0, do: <<1, @damping::16, r::16, b::16>>

  defp encode_quality(r, q, b) do
    # q 以向下取整的整数部和非负千分部保存。−0.001 = −1 + 999/1000。
    whole = Integer.floor_div(q, 1000) + @bias
    mass = <<@mass::16, r::16, whole::16, Integer.mod(q, 1000)::16>>
    if b == 0, do: <<1, mass::binary>>, else: <<2, mass::binary, @damping::16, r::16, b::16>>
  end

  @doc """
  从收到的 IR 重新解码、校验组合和报价，构造出生拍为 0 的结构值。
  使用距施法点 3 m、293.15 K 的报价环境，按目录施法者满额能力判定上限。
  返回的 `quote.total_mj` 须由装配入口按实际余额结算。
  """
  @spec build(Catalog.t(), binary(), Structure.id()) ::
          {:ok, %{unit: map(), drive: Structure.t(), quote: map()}} | {:error, term()}
  def build(%Catalog{} = catalog, bytes, {seq, n} = id)
      when is_binary(bytes) and is_integer(seq) and seq >= 0 and is_integer(n) and n >= 0 do
    with {:ok, %{groups: [group]}, unit, quote} <- checked(catalog, bytes) do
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
             trunc(catalog.caster.capacity_j * 1000),
             catalog.caster.resolution_omega
           ) do
      {:ok, program, unit, quote}
    else
      {:error, _} = error -> error
      {:ok, _} -> {:error, :unsupported_program}
      [_ | _] = rejects -> {:error, {:quote_rejected, rejects}}
      {_, _, cause} -> {:error, {:caster_limit, cause}}
    end
  end

  # 正式 IR 可包含其他形态、触发或运动指令。每类挂点只接纳能完整执行的组合。
  defp unit(:glow, %Program.Group{quality: [%{id: "cpl.glow"}]}), do: {:ok, nil}

  defp unit({:authored, w, j}, %Program.Group{
         form_anchor: %{id: anchor},
         ref_anchors: [],
         shape: [%{id: "form.semblance", params: %{"shape" => "sphere", "mass_g" => nil}}],
         quality: [%{id: "cpl.glow", params: %{"power_w" => w}}],
         energy: [%{id: "energy.load", params: %{"energy_mj" => energy}}],
         motion: [],
         rules: rules
       })
       when anchor in ["anchor.hand", "anchor.surface"] and energy == j * 1000 do
    case rules do
      [] ->
        {:ok, 0}

      [
        %Program.Rule{
          backup: :none,
          readings: [%{id: "cond.timer", params: %{"from" => nil}}],
          responses: [
            %{id: "resp.adjust", params: %{"knob_id" => "glow.power", "value_raw" => target}}
          ]
        }
      ] ->
        {:ok, target}

      _ ->
        {:error, :unsupported_program}
    end
  end

  defp unit({:indicator, w, j}, %Program.Group{
         form_anchor: %{id: anchor},
         ref_anchors: [],
         motion: [],
         shape: [%{id: "form.semblance", params: %{"shape" => shape, "mass_g" => nil}}],
         quality: [%{id: "cpl.glow", params: %{"power_w" => w}}],
         energy: [%{id: "energy.load", params: %{"energy_mj" => energy}}],
         rules: rules
       })
       when anchor in ["anchor.hand", "anchor.surface"] and shape in ["sphere", "plate"] and
              energy == j * 1000,
       do: indicator_peak(rules, w)

  defp unit({:thermal, j}, %Program.Group{
         form_anchor: %{id: anchor},
         ref_anchors: [],
         shape: [%{id: "form.semblance", params: %{"shape" => "sphere", "mass_g" => mass}}],
         quality: [%{id: "cpl.thermal"}],
         energy: [%{id: "energy.load", params: %{"energy_mj" => energy}}],
         motion: [],
         rules: []
       })
       when anchor in ["anchor.hand", "anchor.surface"] and is_integer(mass) and mass > 0 and
              energy == j * 1000,
       do: {:ok, nil}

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
