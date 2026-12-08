//! 5 km 级浮空群岛地形生成（Galaxia 方案 A）：
//! - 中央主城巨岛（直径 ~2.3 km、平坦主城高台 + 外围阶地 + 深 520 m 倒锥钟乳玄武岩底）；
//! - 外圈 9 座错落卫星浮岛（直径 500–800 m、高度差 -70..+85 m，供玩家领地与浮空港口使用，
//!   主岛与卫星岛之间留出 250–500 m 采光云隙，彻底消除 5 km 实心铁饼压顶感）；
//! - 6 座悬空岩礁/浮空尖塔点缀其间，强化地面仰望与岛崖俯瞰的纵深层次。
//!
//! 坐标系为浮空岛局部 canonical Y-up（原点为群岛水平中心，`surface_y` 为主岛基准高度）。
//! 所有区间分类（`classify_region`）与八叉树评估（`Evaluator::evaluate`）共用同一保守上下界，
//! 保证 `classify_region == Some(m)` 时 `generate_body` 逐格产出均匀材质 `m`。

use crate::{
    noise::{noise2, smooth},
    skin::{self, Value, EXTENT, OWNED},
};

/// 浮空岛八项生成配置（顺序固定，参与 `content_version` 计算）。
#[derive(Clone, Copy, Debug)]
pub struct Config {
    /// 随机种子。
    pub seed: i64,
    /// 整个浮空群岛领地外接半径（米）；Galaxia = 2500（总跨度 5 km）。
    pub radius_m: i32,
    /// 中央主城平缓高台半径（米）；如 560（直径 ~1.1 km）。
    pub citadel_radius_m: i32,
    /// 主岛局部基准地表标高（米，默认 0）。
    pub surface_y: i32,
    /// 主岛底部倒锥最大下探深度（米，如 520）。
    pub max_depth_m: i32,
    /// 外围玩家领地丘陵振幅（米，如 42.0）。
    pub top_amplitude: f64,
    /// 底部倒锥钟乳岩脊起伏（米，如 120.0）。
    pub bottom_roughness: f64,
    /// 平缓地表土层深度（米，如 4）。
    pub soil_depth: i32,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            seed: 20261207,
            radius_m: 2500,
            citadel_radius_m: 560,
            surface_y: 0,
            max_depth_m: 520,
            top_amplitude: 42.0,
            bottom_roughness: 120.0,
            soil_depth: 4,
        }
    }
}

/// 主岛相对总领地半径的比例（0.46 × 2500 = 1150 m → 主岛直径 ~2.3 km）。
const MAIN_RADIUS_RATIO: f64 = 0.46;
/// 海岸线最大径向自然扰动比例（±11%，打破规则圆盘、形成半岛与海湾悬崖）。
const EDGE_JITTER: f64 = 0.11;
/// 主城台地相对基准面的温和抬升（米）。
const CITADEL_PLATEAU_BOOST: f64 = 18.0;
const SLOPE_STEP: i32 = 4;

// 现行 `voxim_materials.json` 材质 ID
const MAT_AIR: u16 = 0;
const MAT_GRASS: u16 = 1;
const MAT_GRAVEL: u16 = 6;
const MAT_SOIL: u16 = 7;
const MAT_LIMESTONE: u16 = 11;
const MAT_GRANITE: u16 = 12;
const MAT_BASALT: u16 = 13;

/// 卫星浮岛与悬空岩礁的归一化蓝图（全部按 `radius_m` / `max_depth_m` 等比缩放，
/// 确保大尺寸 5 km Galaxia 与小尺寸单测都具有一致且严守外接圆的群岛结构）。
#[derive(Clone, Copy)]
struct SatelliteSpec {
    /// 相对原点的方位角（度，0° = +X，90° = +Z，-90° = -Z 南向主视角方向）。
    angle_deg: f64,
    /// 中心距 / `radius_m`。
    dist_ratio: f64,
    /// 自身半径 / `radius_m`。
    radius_ratio: f64,
    /// 顶面基准高度偏移 / `max_depth_m`（正高负低，营造错落立体空岛群）。
    y_offset_ratio: f64,
    /// 倒锥下探深度 / `max_depth_m`。
    depth_ratio: f64,
    /// 是否为陡峭悬空岩礁（true 时顶面小、岩底尖锐，强化奇观层次）。
    is_spire: bool,
}

const SATELLITES: &[SatelliteSpec] = &[
    // 9 座可建领地/浮空港口的卫星浮岛（直径 500–800 m，分布于 0.72–0.84 R 环带，与主岛隔开 250–500 m 天空缝隙）
    // 南向门户垫脚岛（-88°，略低 -68 m，天然承接大陆南侧跨空大桥上岛）
    SatelliteSpec { angle_deg: -88.0,  dist_ratio: 0.82, radius_ratio: 0.105, y_offset_ratio: -0.13, depth_ratio: 0.44, is_spire: false },
    // 西南浮空港口岛（主相机近景左侧，大岛）
    SatelliteSpec { angle_deg: -116.0, dist_ratio: 0.74, radius_ratio: 0.155, y_offset_ratio: -0.06, depth_ratio: 0.56, is_spire: false },
    // 东南高台浮岛（主相机近景右侧，偏高形成错落天际线）
    SatelliteSpec { angle_deg: -60.0,  dist_ratio: 0.76, radius_ratio: 0.145, y_offset_ratio:  0.09, depth_ratio: 0.52, is_spire: false },
    // 东侧空中圣塔领地岛（高耸）
    SatelliteSpec { angle_deg: -14.0,  dist_ratio: 0.74, radius_ratio: 0.150, y_offset_ratio:  0.14, depth_ratio: 0.55, is_spire: false },
    // 东北花园领地岛
    SatelliteSpec { angle_deg:  34.0,  dist_ratio: 0.78, radius_ratio: 0.135, y_offset_ratio:  0.04, depth_ratio: 0.46, is_spire: false },
    // 北侧公会船坞大岛
    SatelliteSpec { angle_deg:  82.0,  dist_ratio: 0.74, radius_ratio: 0.160, y_offset_ratio: -0.05, depth_ratio: 0.54, is_spire: false },
    // 西北高原浮岛
    SatelliteSpec { angle_deg: 130.0,  dist_ratio: 0.77, radius_ratio: 0.140, y_offset_ratio:  0.11, depth_ratio: 0.50, is_spire: false },
    // 西侧外港大岛
    SatelliteSpec { angle_deg: 172.0,  dist_ratio: 0.72, radius_ratio: 0.150, y_offset_ratio: -0.09, depth_ratio: 0.52, is_spire: false },
    // 西南外缘哨塔岛
    SatelliteSpec { angle_deg: -148.0, dist_ratio: 0.80, radius_ratio: 0.115, y_offset_ratio:  0.06, depth_ratio: 0.45, is_spire: false },
    // 6 座悬空岩礁 / 浮空石笋（错落分布在主岛与卫星岛之间的云隙中，强化景深与奇观剪影）
    SatelliteSpec { angle_deg: -102.0, dist_ratio: 0.60, radius_ratio: 0.042, y_offset_ratio: -0.22, depth_ratio: 0.36, is_spire: true },
    SatelliteSpec { angle_deg: -74.0,  dist_ratio: 0.62, radius_ratio: 0.038, y_offset_ratio: -0.15, depth_ratio: 0.34, is_spire: true },
    SatelliteSpec { angle_deg: -36.0,  dist_ratio: 0.61, radius_ratio: 0.045, y_offset_ratio:  0.13, depth_ratio: 0.38, is_spire: true },
    SatelliteSpec { angle_deg:  58.0,  dist_ratio: 0.60, radius_ratio: 0.040, y_offset_ratio: -0.18, depth_ratio: 0.35, is_spire: true },
    SatelliteSpec { angle_deg: 150.0,  dist_ratio: 0.61, radius_ratio: 0.044, y_offset_ratio:  0.08, depth_ratio: 0.36, is_spire: true },
    SatelliteSpec { angle_deg: -132.0, dist_ratio: 0.62, radius_ratio: 0.036, y_offset_ratio: -0.25, depth_ratio: 0.32, is_spire: true },
];

#[inline]
fn smoothstep(edge0: f64, edge1: f64, x: f64) -> f64 {
    if edge1 <= edge0 {
        return if x >= edge1 { 1.0 } else { 0.0 };
    }
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    smooth(t)
}

#[inline]
fn fbm2(x: f64, z: f64, seed: u32, octaves: &[(f64, f64)]) -> f64 {
    let mut sum = 0.0;
    let mut weight = 0.0;
    for (i, &(wavelength, amp)) in octaves.iter().enumerate() {
        let s = seed.wrapping_add((i as u32).wrapping_mul(1013));
        sum += noise2(x / wavelength, z / wavelength, s) * amp;
        weight += amp;
    }
    if weight > 0.0 {
        sum / weight
    } else {
        0.5
    }
}

#[inline]
fn ridged2(x: f64, z: f64, seed: u32, octaves: &[(f64, f64)]) -> f64 {
    let mut sum = 0.0;
    let mut weight = 0.0;
    for (i, &(wavelength, amp)) in octaves.iter().enumerate() {
        let s = seed.wrapping_add((i as u32).wrapping_mul(1619));
        let n = 1.0 - (2.0 * noise2(x / wavelength, z / wavelength, s) - 1.0).abs();
        sum += n * n * amp;
        weight += amp;
    }
    if weight > 0.0 {
        sum / weight
    } else {
        0.0
    }
}

/// 整个群岛的最大可能水平外接半径（含边缘噪声上界与坡度采样余量）。
/// 所有卫星浮岛均满足 `dist_ratio + radius_ratio * (1 + EDGE_JITTER) < 0.96`，因此此界严格保守。
#[inline]
fn outer_bound_radius(c: &Config) -> f64 {
    (c.radius_m as f64) * 1.02 + (SLOPE_STEP as f64) + 2.0
}

/// 判断水平矩形 `[min_x, max_x] × [min_z, max_z]` 是否完全在群岛水平外接圆之外。
fn rect_outside_island(min_x: i32, max_x: i32, min_z: i32, max_z: i32, c: &Config) -> bool {
    let nearest_x = if max_x < 0 {
        max_x as f64
    } else if min_x > 0 {
        min_x as f64
    } else {
        0.0
    };
    let nearest_z = if max_z < 0 {
        max_z as f64
    } else if min_z > 0 {
        min_z as f64
    } else {
        0.0
    };
    let r = outer_bound_radius(c);
    nearest_x * nearest_x + nearest_z * nearest_z > r * r
}

#[derive(Clone, Copy)]
struct Column {
    present: bool,
    bottom: i32,
    top: i32,
    steep: bool,
}

impl Column {
    const EMPTY: Self = Self {
        present: false,
        bottom: i32::MAX,
        top: i32::MIN,
        steep: false,
    };
}

/// 采样中央主城巨岛（直径 ~2.3 km，厚重倒锥山体）。
fn sample_main_body(xf: f64, zf: f64, c: &Config) -> Option<(i32, i32)> {
    let main_r = (c.radius_m as f64) * MAIN_RADIUS_RATIO;
    let max_r = main_r * (1.0 + EDGE_JITTER);
    let dist_sq = xf * xf + zf * zf;
    if dist_sq > max_r * max_r {
        return None;
    }

    let seed = c.seed as u32;
    let dist = dist_sq.sqrt();
    let edge_scale = (main_r * 0.42).max(32.0);
    let edge_noise = fbm2(
        xf,
        zf,
        seed.wrapping_add(17),
        &[(edge_scale, 1.0), (edge_scale * 0.45, 0.5), (edge_scale * 0.2, 0.25)],
    ) * 2.0
        - 1.0;

    let rho = (dist / main_r) + EDGE_JITTER * edge_noise;
    if rho >= 1.0 {
        return None;
    }
    let rho_clamped = rho.max(0.0);

    // 1. 顶面高程：中央主城台地平缓高耸，外围阶地丘陵起伏，边缘收成陡峭悬崖。
    let citadel_ratio = ((c.citadel_radius_m as f64) / main_r).clamp(0.0, 0.85);
    let citadel_blend = if citadel_ratio > 0.0 {
        smoothstep(citadel_ratio * 0.82, citadel_ratio * 1.15, rho_clamped)
    } else {
        1.0
    };
    let rim_falloff = 1.0 - smoothstep(0.84, 1.0, rho_clamped);

    let hill_base = fbm2(
        xf,
        zf,
        seed.wrapping_add(101),
        &[(384.0, 1.0), (160.0, 0.55), (64.0, 0.25)],
    );
    let ridge = ridged2(xf, zf, seed.wrapping_add(211), &[(288.0, 1.0), (112.0, 0.45)]);
    let outer_relief = ((hill_base - 0.5) * 1.25 + (ridge - 0.35) * 0.7) * c.top_amplitude;
    let citadel_micro =
        (fbm2(xf, zf, seed.wrapping_add(307), &[(128.0, 1.0), (48.0, 0.4)]) - 0.5) * 3.0;
    let citadel_height =
        CITADEL_PLATEAU_BOOST * (1.0 - citadel_blend) + citadel_micro * (1.0 - citadel_blend);
    let top_f = (c.surface_y as f64) + citadel_height + outer_relief * citadel_blend * rim_falloff
        - 10.0 * (1.0 - rim_falloff);
    let top = (top_f + 0.5).floor() as i32;

    // 2. 底部倒锥高程：深厚浮空山体锥芯 + 强烈倒悬钟乳岩脊（厚重立体，不再像扁飞碟）。
    let core = (1.0 - rho_clamped * rho_clamped).max(0.0).powf(0.88);
    let central_spire = (1.0 - (rho_clamped * 1.65).min(1.0)).powf(1.6) * 0.22;
    let stalactite = ridged2(
        xf,
        zf,
        seed.wrapping_add(419),
        &[(220.0, 1.0), (96.0, 0.6), (40.0, 0.3)],
    );
    let detail = fbm2(xf, zf, seed.wrapping_add(523), &[(96.0, 1.0), (36.0, 0.45)]);
    let raw_depth = (c.max_depth_m as f64) * (core + central_spire)
        + c.bottom_roughness * core * (stalactite.powf(1.25) - 0.22 + (detail - 0.5) * 0.35);
    let min_thickness = (10.0 * core).max(4.0);
    let bottom = (top as f64 - min_thickness)
        .min((c.surface_y as f64) - raw_depth)
        .floor() as i32;

    if bottom > top {
        None
    } else {
        Some((bottom, top))
    }
}

/// 采样单座卫星浮岛或悬空岩礁。
fn sample_satellite_body(
    xf: f64,
    zf: f64,
    idx: usize,
    spec: &SatelliteSpec,
    c: &Config,
) -> Option<(i32, i32)> {
    let domain_r = c.radius_m as f64;
    let rad = spec.angle_deg.to_radians();
    let cx = rad.cos() * spec.dist_ratio * domain_r;
    let cz = rad.sin() * spec.dist_ratio * domain_r;
    let sat_r = (spec.radius_ratio * domain_r).max(12.0);
    let max_r = sat_r * (1.0 + EDGE_JITTER);

    let dx = xf - cx;
    let dz = zf - cz;
    let dist_sq = dx * dx + dz * dz;
    if dist_sq > max_r * max_r {
        return None;
    }

    let seed = (c.seed as u32).wrapping_add(((idx + 1) as u32).wrapping_mul(7919));
    let dist = dist_sq.sqrt();
    let edge_scale = (sat_r * 0.55).max(16.0);
    let edge_noise = fbm2(
        dx,
        dz,
        seed.wrapping_add(31),
        &[(edge_scale, 1.0), (edge_scale * 0.45, 0.5)],
    ) * 2.0
        - 1.0;

    let rho = (dist / sat_r) + EDGE_JITTER * edge_noise;
    if rho >= 1.0 {
        return None;
    }
    let rho_clamped = rho.max(0.0);

    let base_y = (c.surface_y as f64) + spec.y_offset_ratio * (c.max_depth_m as f64);
    let rim_falloff = 1.0 - smoothstep(0.78, 1.0, rho_clamped);
    let relief_scale = if spec.is_spire { 0.45 } else { 0.58 };
    let hill = fbm2(
        dx,
        dz,
        seed.wrapping_add(137),
        &[((sat_r * 0.65).max(24.0), 1.0), ((sat_r * 0.28).max(12.0), 0.45)],
    );
    let top_f = if spec.is_spire {
        // 悬空岩礁：中间微尖、周边陡落，像天空碎岩山峰
        base_y + (1.0 - rho_clamped).powf(0.75) * (c.top_amplitude * 0.85)
            + (hill - 0.5) * c.top_amplitude * relief_scale
    } else {
        // 玩家领地卫星浮岛：中部平缓宜建、边缘温和收 cliff
        base_y + (hill - 0.5) * c.top_amplitude * relief_scale * rim_falloff
            - 6.0 * (1.0 - rim_falloff)
    };
    let top = (top_f + 0.5).floor() as i32;

    let core_exp = if spec.is_spire { 1.15 } else { 0.85 };
    let core = (1.0 - rho_clamped * rho_clamped).max(0.0).powf(core_exp);
    let stalactite = ridged2(
        dx,
        dz,
        seed.wrapping_add(443),
        &[((sat_r * 0.5).max(20.0), 1.0), ((sat_r * 0.22).max(10.0), 0.5)],
    );
    let sat_depth = (c.max_depth_m as f64) * spec.depth_ratio;
    let raw_depth = sat_depth * core
        + (c.bottom_roughness * spec.depth_ratio) * core * (stalactite.powf(1.2) - 0.2);
    let min_thickness = (6.0 * core).max(3.0);
    let bottom = (top as f64 - min_thickness)
        .min(base_y - raw_depth)
        .floor() as i32;

    if bottom > top {
        None
    } else {
        Some((bottom, top))
    }
}

/// 仅计算单列 `(bottom, top)`，供坡度评估与列构建共用（DRY）。
fn sample_heights(x: i32, z: i32, c: &Config) -> Option<(i32, i32)> {
    let xf = x as f64;
    let zf = z as f64;
    let outer = outer_bound_radius(c);
    if xf * xf + zf * zf > outer * outer {
        return None;
    }

    let mut acc = sample_main_body(xf, zf, c);
    for (idx, spec) in SATELLITES.iter().enumerate() {
        if let Some((b, t)) = sample_satellite_body(xf, zf, idx, spec, c) {
            acc = match acc {
                None => Some((b, t)),
                Some((ab, at)) => Some((ab.min(b), at.max(t))),
            };
        }
    }
    acc
}

fn sample_column(x: i32, z: i32, c: &Config) -> Column {
    let Some((bottom, top)) = sample_heights(x, z, c) else {
        return Column::EMPTY;
    };
    let mut max_diff = 0;
    for (dx, dz) in [(-SLOPE_STEP, 0), (SLOPE_STEP, 0), (0, -SLOPE_STEP), (0, SLOPE_STEP)] {
        match sample_heights(x + dx, z + dz, c) {
            Some((_, nh)) => max_diff = max_diff.max((nh - top).abs()),
            None => max_diff = max_diff.max(10),
        }
    }
    Column {
        present: true,
        bottom,
        top,
        steep: max_diff >= 4,
    }
}

/// 深度岩带界线（相对 `surface_y`）。
#[inline]
fn rock_bands(c: &Config) -> (i32, i32) {
    let granite_y = c.surface_y - (c.max_depth_m / 3).max(16);
    let basalt_y = c.surface_y - ((2 * c.max_depth_m) / 3).max(32);
    (granite_y, basalt_y)
}

#[inline]
fn rock_at_y(y: i32, c: &Config) -> u16 {
    let (granite_y, basalt_y) = rock_bands(c);
    if y < basalt_y {
        MAT_BASALT
    } else if y < granite_y {
        MAT_GRANITE
    } else {
        MAT_LIMESTONE
    }
}

/// 区间 `[min_y, max_y]` 完整落入单一岩带时返回其材质，否则 0。
#[inline]
fn uniform_rock_band(min_y: i32, max_y: i32, c: &Config) -> u16 {
    let (granite_y, basalt_y) = rock_bands(c);
    if max_y < basalt_y {
        MAT_BASALT
    } else if min_y >= basalt_y && max_y < granite_y {
        MAT_GRANITE
    } else if min_y >= granite_y {
        MAT_LIMESTONE
    } else {
        0
    }
}

#[inline]
fn classify_cell(y: i32, col: Column, c: &Config) -> u16 {
    if !col.present || y > col.top || y < col.bottom {
        return MAT_AIR;
    }
    if y == col.top {
        if col.steep {
            MAT_GRAVEL
        } else {
            MAT_GRASS
        }
    } else if !col.steep && y >= col.top - c.soil_depth {
        MAT_SOIL
    } else {
        rock_at_y(y, c)
    }
}

#[derive(Clone, Copy)]
struct Node {
    all_present: bool,
    any_present: bool,
    min_bottom: i32,
    max_bottom: i32,
    min_top: i32,
    max_top: i32,
}

impl Node {
    fn leaf(col: Column) -> Self {
        if col.present {
            Self {
                all_present: true,
                any_present: true,
                min_bottom: col.bottom,
                max_bottom: col.bottom,
                min_top: col.top,
                max_top: col.top,
            }
        } else {
            Self {
                all_present: false,
                any_present: false,
                min_bottom: i32::MAX,
                max_bottom: i32::MIN,
                min_top: i32::MAX,
                max_top: i32::MIN,
            }
        }
    }

    fn combine(a: Self, b: Self) -> Self {
        Self {
            all_present: a.all_present && b.all_present,
            any_present: a.any_present || b.any_present,
            min_bottom: a.min_bottom.min(b.min_bottom),
            max_bottom: a.max_bottom.max(b.max_bottom),
            min_top: a.min_top.min(b.min_top),
            max_top: a.max_top.max(b.max_top),
        }
    }
}

struct Columns {
    origin: [i32; 3],
    span: usize,
    cols: Vec<Column>,
    pyramid: Vec<Vec<Node>>,
}

impl Columns {
    fn new(origin: [i32; 3], span: usize, level: i32, c: &Config) -> Self {
        let mut cols = Vec::with_capacity(span * span);
        let mut nodes = Vec::with_capacity(span * span);
        for z in 0..span {
            for x in 0..span {
                let col = sample_column(origin[0] + x as i32, origin[2] + z as i32, c);
                nodes.push(Node::leaf(col));
                cols.push(col);
            }
        }
        let mut pyramid = vec![nodes];
        for l in 1..=level {
            let fine = span >> (l - 1);
            let res = span >> l;
            let prev = &pyramid[(l - 1) as usize];
            let mut next = Vec::with_capacity(res * res);
            for z in 0..res {
                for x in 0..res {
                    let i = 2 * x + fine * 2 * z;
                    next.push(Node::combine(
                        Node::combine(prev[i], prev[i + 1]),
                        Node::combine(prev[i + fine], prev[i + fine + 1]),
                    ));
                }
            }
            pyramid.push(next);
        }
        Self {
            origin,
            span,
            cols,
            pyramid,
        }
    }

    #[inline]
    fn column(&self, x: i32, z: i32) -> Column {
        self.cols[(x - self.origin[0]) as usize + self.span * (z - self.origin[2]) as usize]
    }

    #[inline]
    fn node(&self, l: i32, cell: [i32; 3]) -> Node {
        self.pyramid[l as usize][(cell[0] - (self.origin[0] >> l)) as usize
            + (self.span >> l) * (cell[2] - (self.origin[2] >> l)) as usize]
    }
}

struct Evaluator<'a> {
    c: &'a Config,
    columns: Columns,
}

impl Evaluator<'_> {
    fn evaluate(&self, l: i32, cell: [i32; 3]) -> Value {
        let scale = 1 << l;
        let min_y = cell[1] * scale;
        let max_y = min_y + scale - 1;
        let node = self.columns.node(l, cell);

        // 保守剪枝 1：整块完全在群岛外或岛体垂直区间之外 -> 必为空气。
        if !node.any_present || min_y > node.max_top || max_y < node.min_bottom {
            return Value::uniform(MAT_AIR);
        }

        // 保守剪枝 2：整块每列都在岛内、且完全处于土层之下与倒锥底之上、并落在单一岩带 -> 必为该岩石。
        if node.all_present && max_y < node.min_top - self.c.soil_depth && min_y >= node.max_bottom
        {
            let rock = uniform_rock_band(min_y, max_y, self.c);
            if rock != 0 {
                return Value::uniform(rock);
            }
        }

        if l == 0 {
            return Value::uniform(classify_cell(
                cell[1],
                self.columns.column(cell[0], cell[2]),
                self.c,
            ));
        }

        let children = std::array::from_fn(|octant| {
            self.evaluate(
                l - 1,
                std::array::from_fn(|axis| cell[axis] * 2 + ((octant >> axis) & 1) as i32),
            )
        });
        skin::reduce(&children, l)
    }
}

/// 生成完整 66³ cells 与六向表皮，并编码为既有 VXR4 未压缩 body（level 0..5）。
pub fn generate_body(level: i32, coord: [i32; 3], config: &Config) -> Vec<u8> {
    let origin = coord.map(|v| v * OWNED - 1);
    let scale = 1 << level;
    let canonical = origin.map(|v| v * scale);
    let span = EXTENT << level;
    let max_x = canonical[0] + span as i32 - 1;
    let max_z = canonical[2] + span as i32 - 1;

    // 水平外接圆外直接 O(1) 返回全空气，避免为 5 km 浮空群岛外的空域做无意义采样。
    if rect_outside_island(canonical[0], max_x, canonical[2], max_z, config) {
        return uniform_body(level, MAT_AIR);
    }

    let evaluator = Evaluator {
        c: config,
        columns: Columns::new(canonical, span, level, config),
    };
    let mut cells = Vec::with_capacity(EXTENT.pow(3));
    let mut records = Vec::new();
    for z in 0..EXTENT {
        for y in 0..EXTENT {
            for x in 0..EXTENT {
                let cell = [
                    origin[0] + x as i32,
                    origin[1] + y as i32,
                    origin[2] + z as i32,
                ];
                let value = evaluator.evaluate(level, cell);
                if !value.skins.trivial(value.material) {
                    records.push((cells.len(), value.skins));
                }
                cells.push(value.material);
            }
        }
    }
    skin::encode(&cells, &records, level)
}

/// 一列的折叠边界 `[min_bottom, max_top, max_bottom, min_top]`。
/// 若整列存在非岛体空列，则 `max_bottom = i32::MAX, min_top = i32::MIN`（标记不全实心，禁止判纯岩石）。
pub fn column_bounds(level: i32, coord: [i32; 2], config: &Config) -> [i32; 4] {
    let scale = 1 << level;
    let min_x = (coord[0] * OWNED - 1) * scale;
    let min_z = (coord[1] * OWNED - 1) * scale;
    let span = (EXTENT << level) as i32;
    let max_x = min_x + span - 1;
    let max_z = min_z + span - 1;

    if rect_outside_island(min_x, max_x, min_z, max_z, config) {
        return [i32::MAX, i32::MIN, i32::MAX, i32::MIN];
    }

    let mut min_bottom = i32::MAX;
    let mut max_top = i32::MIN;
    let mut max_bottom = i32::MIN;
    let mut min_top = i32::MAX;
    let mut all_present = true;

    for z in min_z..=max_z {
        for x in min_x..=max_x {
            match sample_heights(x, z, config) {
                Some((b, t)) => {
                    min_bottom = min_bottom.min(b);
                    max_top = max_top.max(t);
                    max_bottom = max_bottom.max(b);
                    min_top = min_top.min(t);
                }
                None => {
                    all_present = false;
                }
            }
        }
    }

    if min_bottom > max_top {
        [i32::MAX, i32::MIN, i32::MAX, i32::MIN]
    } else if all_present {
        [min_bottom, max_top, max_bottom, min_top]
    } else {
        [min_bottom, max_top, i32::MAX, i32::MIN]
    }
}

#[inline]
fn region_y_span(level: i32, ry: i32) -> (i32, i32) {
    let scale = 1 << level;
    let min_y = (ry * OWNED - 1) * scale;
    (min_y, min_y + (EXTENT as i32) * scale - 1)
}

/// 严格保守分类：`Some(m)` 保证整个 66³ region 逐格都是 `m`；否则 `None`（`:mixed`）。
pub fn classify_region(level: i32, ry: i32, bounds: [i32; 4], config: &Config) -> Option<u16> {
    let [min_bottom, max_top, max_bottom, min_top] = bounds;
    if min_bottom > max_top {
        return Some(MAT_AIR);
    }
    let (min_y, max_y) = region_y_span(level, ry);
    if min_y > max_top || max_y < min_bottom {
        return Some(MAT_AIR);
    }
    if max_bottom <= min_top && max_y < min_top - config.soil_depth && min_y >= max_bottom {
        let rock = uniform_rock_band(min_y, max_y, config);
        if rock != 0 {
            return Some(rock);
        }
    }
    None
}

/// 返回该列上全部 `:mixed` 的 `ry`（升序）；纯空列直接返回空列表。
pub fn mixed_rows(level: i32, bounds: [i32; 4], config: &Config) -> Vec<i32> {
    let [min_bottom, max_top, _, _] = bounds;
    if min_bottom > max_top {
        return Vec::new();
    }
    let scale = 1 << level;
    let ry_of = |y: i32| y.div_euclid(scale).div_euclid(OWNED);
    let lo = ry_of(min_bottom) - 1;
    let hi = ry_of(max_top) + 1;
    (lo..=hi)
        .filter(|&ry| classify_region(level, ry, bounds, config).is_none())
        .collect()
}

pub fn uniform_body(level: i32, material: u16) -> Vec<u8> {
    skin::encode(&vec![material; EXTENT.pow(3)], &[], level)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn galaxia_archipelago_has_deep_main_island_sky_gaps_and_satellites() {
        let cfg = Config::default();
        // 1. 中央主城高台与深厚倒锥山体
        let (center_b, center_t) = sample_heights(0, 0, &cfg).expect("中心必须在主岛内");
        assert!(center_t >= 14 && center_t <= 22, "主城台地应平缓抬升: {center_t}");
        assert!(center_b <= -500, "主岛中心倒锥应有 500m+ 厚实山体: {center_b}");

        // 2. 主岛与卫星岛之间存在采光云隙（约 1400 m 处南向空隙）
        assert!(
            sample_heights(0, -1400, &cfg).is_none(),
            "主岛外缘与外圈卫星岛之间应留有采光天空缝隙"
        );

        // 3. 外圈卫星浮岛真实存在且比主岛更薄（验证南向门户垫脚岛 -88° @ 0.82 R）
        let sat_rad = (-88.0_f64).to_radians();
        let sx = (sat_rad.cos() * 0.82 * cfg.radius_m as f64) as i32;
        let sz = (sat_rad.sin() * 0.82 * cfg.radius_m as f64) as i32;
        let (sat_b, sat_t) = sample_heights(sx, sz, &cfg).expect("南向门户卫星岛必须存在");
        assert!(sat_t < center_t, "南向垫脚卫星岛应略低于主岛以便接桥: {sat_t} vs {center_t}");
        assert!((center_t - center_b) > (sat_t - sat_b));

        // 4. 5 km 外围远端必须彻底为空
        assert!(sample_heights(3000, 0, &cfg).is_none());
        assert!(sample_heights(0, -3000, &cfg).is_none());
    }

    #[test]
    fn classify_region_matches_generated_body_exactly() {
        let cfg = Config {
            radius_m: 160,
            citadel_radius_m: 40,
            max_depth_m: 96,
            top_amplitude: 16.0,
            bottom_roughness: 20.0,
            ..Config::default()
        };
        for level in [0, 1, 2] {
            for (rx, rz) in [(0, 0), (-1, 0), (1, -2), (10, 10)] {
                let bounds = column_bounds(level, [rx, rz], &cfg);
                for ry in -4..=3 {
                    if let Some(m) = classify_region(level, ry, bounds, &cfg) {
                        assert_eq!(
                            generate_body(level, [rx, ry, rz], &cfg),
                            uniform_body(level, m),
                            "level={level} region=({rx},{ry},{rz}) expected uniform {m}"
                        );
                    }
                }
            }
        }
    }
}
