//! 5 km 级浮空群岛精修地形生成（Galaxia 方案 A · 精修版）：
//! - 中央主城巨岛（直径 ~2.3 km）：
//!   - 核心大教堂圣台（r <= 92 m，标高 Y = 24 m，平滑过渡至 Y = 20 m 首都平缓台地 r <= 440 m），
//!     可直接承载 Sekai 首都级城市（帕尔明）城墙、广场、街道、坊区与中央大教堂；
//!   - 外围阶地牧场与石灰岩山崖（440..1150 m），含自然草地/苔藓/向阳干草与碎石崖坡变化；
//!   - 底部 540 m 优雅收束的浮空山体倒锥（流畅圆锥脊线 + 石灰岩/砂岩/青灰岩/花岗岩/深黑玄武岩自然地质层理，
//!     彻底消除高频锯齿与圆柱断崖感）。
//! - 外圈 9 座错落卫星浮岛（直径 500–800 m、柔和丘顶 + 自然收束山根，供玩家领地与浮空港口使用，
//!   主岛与卫星岛间留出 250–500 m 采光云隙）；
//! - 8 座悬空岩礁/浮空石笋点缀云隙，强化俯瞰与仰望纵深。
//!
//! 坐标系为浮空岛局部 canonical Y-up（原点为群岛水平中心，`surface_y` 为主岛基准高度）。
//! 所有区间分类（`classify_region`）与八叉树评估（`Evaluator::evaluate`）共用同一严格保守上下界，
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
/// 海岸线最大径向自然扰动比例（±11%，打破规则圆盘、形成自然半岛与崖湾）。
const EDGE_JITTER: f64 = 0.11;
/// 主城首都台地相对基准面的抬升（米）：保证 `surface_y = 0` 时首都基底稳在 `Y = 20 m`。
const CITADEL_PLATEAU_BOOST: f64 = 20.0;
/// 中央大教堂圣台相对首都平面的额外抬升（米）：`Y = 30 m`（+10 m 宏伟双层石砌台基）。
const CATHEDRAL_ACROPOLIS_BOOST: f64 = 10.0;
/// 帕尔明「王城内堡」独立岩石山丘相对首都平面的额外抬升（米）：`Y = 34 m`（+14 m 峭壁内堡）。
const ROYAL_CITADEL_BOOST: f64 = 14.0;
/// 王城内堡在 Galaxia 主岛上的中心坐标（严格对齐 Sekai 帕尔明 `wall[1]` 内堡核心）。
const ROYAL_CITADEL_CX: f64 = -93.0;
const ROYAL_CITADEL_CZ: f64 = 310.0;
/// 地质层理最大水平波幅（米），与 `uniform_rock_band` 保守留白严格一致。
const STRATA_WARP_MAX: i32 = 8;
const SLOPE_STEP: i32 = 4;

// 现行 `voxim_materials.json` / `vxpd.py` 材质 ID（高山雪冠 + 石灰岩 + 砂岩 + 青灰岩 + 花岗岩 + 玄武岩 + 岩苔）
const MAT_AIR: u16 = 0;
const MAT_GRASS: u16 = 1;
const MAT_DRY_GRASS: u16 = 2;
const MAT_MOSS: u16 = 3;
const MAT_SNOW: u16 = 4;
const MAT_GRAVEL: u16 = 6;
const MAT_SOIL: u16 = 7;
const MAT_SANDSTONE: u16 = 9;
const MAT_LIMESTONE: u16 = 10;
const MAT_STONE: u16 = 11;
const MAT_GRANITE: u16 = 12;
const MAT_BASALT: u16 = 13;
const MAT_ROCK_MOSS: u16 = 72;

/// 卫星浮岛与悬空岩礁的归一化蓝图（全部按 `radius_m` / `max_depth_m` 等比缩放）。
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
    // 南向门户垫脚岛（-88°，略低 -52 m，天然承接大陆南侧跨空大桥上岛）
    SatelliteSpec { angle_deg: -88.0,  dist_ratio: 0.82, radius_ratio: 0.110, y_offset_ratio: -0.10, depth_ratio: 0.46, is_spire: false },
    // 西南浮空港口岛（主相机近景左侧，大岛）
    SatelliteSpec { angle_deg: -116.0, dist_ratio: 0.74, radius_ratio: 0.155, y_offset_ratio: -0.04, depth_ratio: 0.56, is_spire: false },
    // 东南高台浮岛（主相机近景右侧，偏高形成错落天际线）
    SatelliteSpec { angle_deg: -60.0,  dist_ratio: 0.76, radius_ratio: 0.145, y_offset_ratio:  0.08, depth_ratio: 0.52, is_spire: false },
    // 东侧空中圣塔领地岛（高耸）
    SatelliteSpec { angle_deg: -14.0,  dist_ratio: 0.74, radius_ratio: 0.150, y_offset_ratio:  0.12, depth_ratio: 0.55, is_spire: false },
    // 东北花园领地岛
    SatelliteSpec { angle_deg:  34.0,  dist_ratio: 0.78, radius_ratio: 0.135, y_offset_ratio:  0.04, depth_ratio: 0.48, is_spire: false },
    // 北侧公会船坞大岛
    SatelliteSpec { angle_deg:  82.0,  dist_ratio: 0.74, radius_ratio: 0.160, y_offset_ratio: -0.04, depth_ratio: 0.54, is_spire: false },
    // 西北高原浮岛
    SatelliteSpec { angle_deg: 130.0,  dist_ratio: 0.77, radius_ratio: 0.140, y_offset_ratio:  0.10, depth_ratio: 0.50, is_spire: false },
    // 西侧外港大岛
    SatelliteSpec { angle_deg: 172.0,  dist_ratio: 0.72, radius_ratio: 0.150, y_offset_ratio: -0.07, depth_ratio: 0.52, is_spire: false },
    // 西南外缘哨塔岛
    SatelliteSpec { angle_deg: -148.0, dist_ratio: 0.80, radius_ratio: 0.115, y_offset_ratio:  0.05, depth_ratio: 0.46, is_spire: false },
    // 8 座悬空岩礁 / 浮空石笋（错落分布在主岛与卫星岛之间的云隙中，强化景深与奇观剪影）
    SatelliteSpec { angle_deg: -102.0, dist_ratio: 0.60, radius_ratio: 0.044, y_offset_ratio: -0.18, depth_ratio: 0.38, is_spire: true },
    SatelliteSpec { angle_deg: -74.0,  dist_ratio: 0.62, radius_ratio: 0.040, y_offset_ratio: -0.12, depth_ratio: 0.36, is_spire: true },
    SatelliteSpec { angle_deg: -92.0,  dist_ratio: 0.61, radius_ratio: 0.032, y_offset_ratio: -0.26, depth_ratio: 0.34, is_spire: true },
    SatelliteSpec { angle_deg: -36.0,  dist_ratio: 0.61, radius_ratio: 0.045, y_offset_ratio:  0.12, depth_ratio: 0.38, is_spire: true },
    SatelliteSpec { angle_deg:  58.0,  dist_ratio: 0.60, radius_ratio: 0.040, y_offset_ratio: -0.16, depth_ratio: 0.35, is_spire: true },
    SatelliteSpec { angle_deg: 150.0,  dist_ratio: 0.61, radius_ratio: 0.044, y_offset_ratio:  0.08, depth_ratio: 0.36, is_spire: true },
    SatelliteSpec { angle_deg: -132.0, dist_ratio: 0.62, radius_ratio: 0.038, y_offset_ratio: -0.22, depth_ratio: 0.34, is_spire: true },
    SatelliteSpec { angle_deg: -48.0,  dist_ratio: 0.60, radius_ratio: 0.034, y_offset_ratio:  0.04, depth_ratio: 0.32, is_spire: true },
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
    /// 地表装饰材质（草地 / 向阳干草 / 苔藓 / 碎石崖面 / 裸露石灰岩）。
    surface_mat: u16,
    /// 地质层理的垂直波幅偏移（严格钳制在 `[-STRATA_WARP_MAX, +STRATA_WARP_MAX]`）。
    strata_warp: i32,
}

impl Column {
    const EMPTY: Self = Self {
        present: false,
        bottom: i32::MAX,
        top: i32::MIN,
        steep: false,
        surface_mat: MAT_AIR,
        strata_warp: 0,
    };
}

/// 柔和地质阶地折弯：让山地缓坡呈现自然台坎层次（类似手绘动画中的山坡阶地），而不破坏平滑性。
#[inline]
fn soft_terrace(h: f64, step: f64, strength: f64) -> f64 {
    if step <= 0.0 || strength <= 0.0 {
        return h;
    }
    let u = h / step;
    let base = u.floor();
    let f = u - base;
    let shaped = base + smooth(smooth(f));
    h * (1.0 - strength) + shaped * step * strength
}

/// 采样中央主城巨岛（直径 ~2.3 km，三级立体山城台地 + 环抱高山岩脊 + 流畅倒锥山根）。
fn sample_main_body(xf: f64, zf: f64, c: &Config) -> Option<(i32, i32)> {
    let main_r = (c.radius_m as f64) * MAIN_RADIUS_RATIO;
    let max_r = main_r * (1.0 + EDGE_JITTER);
    let dist_sq = xf * xf + zf * zf;
    if dist_sq > max_r * max_r {
        return None;
    }

    let seed = c.seed as u32;
    let dist = dist_sq.sqrt();
    let edge_scale = (main_r * 0.44).max(32.0);
    let edge_noise = fbm2(
        xf,
        zf,
        seed.wrapping_add(17),
        &[(edge_scale, 1.0), (edge_scale * 0.46, 0.45)],
    ) * 2.0
        - 1.0;

    let rho = (dist / main_r) + EDGE_JITTER * edge_noise;
    if rho >= 1.0 {
        return None;
    }
    let rho_clamped = rho.max(0.0);

    // 1. 城内三级立体山城台地（仅在完整尺度主岛启用王城高丘，小尺寸测试配置保持简洁）：
    //    - 首都基准台地（r <= 437 m）：Y = 20 m；
    //    - 中央大教堂圣台（r <= 92 m，92..116 m 过渡）：Y = 30 m（+10 m 宏伟石基高台）；
    //    - 东北/北侧王城内堡独立岩丘（(-93, 310), r <= 56 m，56..82 m 过渡）：Y = 34 m（+14 m 峭壁内堡）。
    let citadel_r = (c.citadel_radius_m as f64).min(main_r * 0.85);
    let city_flat_r = citadel_r * 0.78;
    let acropolis_r = (citadel_r * 0.165).max(8.0);
    let acropolis_blend = if citadel_r >= 100.0 {
        1.0 - smoothstep(acropolis_r, acropolis_r * 1.26, dist)
    } else {
        0.0
    };
    let royal_hill_blend = if citadel_r >= 200.0 {
        let rc_dist = ((xf - ROYAL_CITADEL_CX).powi(2) + (zf - ROYAL_CITADEL_CZ).powi(2)).sqrt();
        1.0 - smoothstep(56.0, 82.0, rc_dist)
    } else {
        0.0
    };
    let outer_blend = if citadel_r > 0.0 {
        smoothstep(city_flat_r, citadel_r * 1.06, dist)
    } else {
        1.0
    };
    let rim_falloff = 1.0 - smoothstep(0.80, 1.0, rho_clamped);

    // 2. 城外宏伟环抱山地与四向垭口（彻底打破平面大绿饼！）：
    //    - 北/东/西北外弧隆起 +45..+110 m 的环抱高山岩脊与阶地悬崖，形成史诗天际线背景；
    //    - 南向礼仪轴（z < -350, |x| < 120）保持缓降观景阶地，不遮挡大教堂南立面与大陆天桥视野；
    //    - 四向门户官道沿线留出自然山谷垭口，便于铺设出城石道。
    let inv_dist = 1.0 / dist.max(1.0);
    let nx = xf * inv_dist;
    let nz = zf * inv_dist;
    // 北/东/西侧环抱山脉弧：南向（nz < -0.55）自然开口，北/东北/西北雄浑抬升
    let north_arc = smoothstep(-0.35, 0.45, nz);
    let east_arc = smoothstep(0.15, 0.82, nx) * 0.55;
    let west_arc = smoothstep(0.25, 0.88, -nx) * 0.35;
    let mountain_arc = (north_arc * 0.92 + east_arc + west_arc).min(1.15);

    // 南向礼仪大道豁口 + 四向城门官道垭口
    let south_vista_open = if zf < -320.0 {
        smoothstep(45.0, 180.0, xf.abs())
    } else {
        1.0
    };
    let axis_dist = xf.abs().min(zf.abs());
    let pass_damp = 0.28 + 0.72 * smoothstep(26.0, 108.0, axis_dist);

    let hill_base = fbm2(
        xf,
        zf,
        seed.wrapping_add(101),
        &[(380.0, 1.0), (165.0, 0.55), (72.0, 0.28)],
    );
    let ridge_macro = ridged2(
        xf,
        zf,
        seed.wrapping_add(211),
        &[(440.0, 1.0), (205.0, 0.56), (92.0, 0.26)],
    );
    let ridge_fine = ridged2(xf, zf, seed.wrapping_add(317), &[(140.0, 1.0), (62.0, 0.42)]);

    // 环抱主峰带集中在 rho = 0.52..0.86，内外两端柔和收坡
    let ring_arch = smoothstep(0.40, 0.62, rho_clamped) * (1.0 - smoothstep(0.76, 0.96, rho_clamped));
    let alpine_massif = (ridge_macro.powf(1.25) * 0.72 + ridge_fine * 0.28)
        * (c.top_amplitude * 2.45)
        * mountain_arc
        * ring_arch
        * pass_damp;
    let highland_hills = ((hill_base - 0.36) * 1.45 + (ridge_fine - 0.35) * 0.75)
        * (c.top_amplitude * 1.25)
        * pass_damp
        * south_vista_open;
    let raw_outer = (alpine_massif + highland_hills).max(-18.0);
    let terraced_outer = soft_terrace(raw_outer, 14.0, 0.34);

    let city_base_y = CITADEL_PLATEAU_BOOST * (1.0 - outer_blend)
        + CATHEDRAL_ACROPOLIS_BOOST * acropolis_blend
        + ROYAL_CITADEL_BOOST * royal_hill_blend
        + 16.0 * outer_blend * rim_falloff;
    let rim_bevel = 16.0 * smoothstep(0.80, 1.0, rho_clamped).powf(1.35);
    let top_f = (c.surface_y as f64)
        + city_base_y
        + terraced_outer * outer_blend * rim_falloff
        - rim_bevel;
    let top = (top_f + 0.5).floor() as i32;

    // 2. 底部倒锥山体：自然收束的圆锥轮廓（无垂直桶壁）+ 低中频粗犷岩脊（彻底消除棋盘噪点）。
    let core = (1.0 - rho_clamped.powf(1.55)).max(0.0).powf(1.25);
    let central_spire = (1.0 - (rho_clamped * 1.55).min(1.0)).powf(1.85) * 0.24;
    let stalactite = ridged2(
        xf,
        zf,
        seed.wrapping_add(419),
        &[(280.0, 1.0), (136.0, 0.52)],
    );
    let detail = fbm2(xf, zf, seed.wrapping_add(523), &[(160.0, 1.0), (76.0, 0.4)]);
    let raw_depth = (c.max_depth_m as f64) * (core + central_spire)
        + c.bottom_roughness * core * (stalactite.powf(1.2) - 0.18 + (detail - 0.5) * 0.28);
    let min_thickness = 5.0 + 18.0 * core;
    let bottom = (top as f64 - min_thickness)
        .min((c.surface_y as f64) - raw_depth)
        .floor() as i32;

    if bottom > top {
        None
    } else {
        Some((bottom, top))
    }
}

/// 采样单座卫星浮岛或悬空岩礁（流畅穹顶 + 优雅收束山根，杜绝圆柱侧壁锯齿）。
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
    let edge_scale = (sat_r * 0.62).max(18.0);
    let edge_noise = fbm2(
        dx,
        dz,
        seed.wrapping_add(31),
        &[(edge_scale, 1.0), (edge_scale * 0.48, 0.42)],
    ) * 2.0
        - 1.0;

    let rho = (dist / sat_r) + EDGE_JITTER * edge_noise;
    if rho >= 1.0 {
        return None;
    }
    let rho_clamped = rho.max(0.0);

    let base_y = (c.surface_y as f64) + spec.y_offset_ratio * (c.max_depth_m as f64);
    let rim_falloff = 1.0 - smoothstep(0.76, 1.0, rho_clamped);
    let hill = fbm2(
        dx,
        dz,
        seed.wrapping_add(137),
        &[((sat_r * 0.62).max(26.0), 1.0), ((sat_r * 0.28).max(12.0), 0.48)],
    );
    let crag = ridged2(
        dx,
        dz,
        seed.wrapping_add(269),
        &[((sat_r * 0.55).max(24.0), 1.0), ((sat_r * 0.24).max(12.0), 0.44)],
    );
    let top_f = if spec.is_spire {
        // 悬空岩礁：险峻尖峰岩柱
        base_y + (1.0 - rho_clamped).powf(0.78) * (c.top_amplitude * 1.45)
            + (crag - 0.35) * c.top_amplitude * 0.72 * (1.0 - rho_clamped * 0.5)
    } else {
        // 卫星浮岛：非对称立体山峰 + 阶地草甸（彻底摆脱扁平绿色铁饼）
        let peak_ang = ((idx as f64) * 1.7 + 0.6).sin() * std::f64::consts::PI;
        let pk_x = peak_ang.cos() * sat_r * 0.26;
        let pk_z = peak_ang.sin() * sat_r * 0.26;
        let pk_rho = (((dx - pk_x).powi(2) + (dz - pk_z).powi(2)).sqrt() / (sat_r * 0.78)).min(1.0);
        let peak_amp = if idx == 0 {
            // 南向门户垫脚岛保持略低平缓以便承接主桥
            c.top_amplitude * 0.52
        } else {
            c.top_amplitude * (1.15 + 0.28 * ((idx % 3) as f64))
        };
        let peak = (1.0 - pk_rho.powf(1.35)).max(0.0).powf(1.45) * peak_amp;
        let sculpted = soft_terrace(
            peak + (crag * 0.62 + (hill - 0.42) * 0.58) * (peak_amp * 0.65),
            12.0,
            0.35,
        );
        base_y + sculpted * rim_falloff - 10.0 * smoothstep(0.76, 1.0, rho_clamped).powf(1.3)
    };
    let top = (top_f + 0.5).floor() as i32;

    // 优雅的倒锥山根（1 - rho^1.5)^1.32，彻底消除外缘近垂直锯齿棋盘。
    let core_exp = if spec.is_spire { 1.45 } else { 1.32 };
    let core = (1.0 - rho_clamped.powf(1.50)).max(0.0).powf(core_exp);
    let stalactite = ridged2(
        dx,
        dz,
        seed.wrapping_add(443),
        &[((sat_r * 0.65).max(28.0), 1.0), ((sat_r * 0.32).max(16.0), 0.42)],
    );
    let sat_depth = (c.max_depth_m as f64) * spec.depth_ratio;
    let raw_depth = sat_depth * core
        + (c.bottom_roughness * spec.depth_ratio * 0.72) * core * (stalactite.powf(1.15) - 0.16);
    let min_thickness = 4.0 + 10.0 * core;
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
    let mut near_edge = false;
    for (dx, dz) in [(-SLOPE_STEP, 0), (SLOPE_STEP, 0), (0, -SLOPE_STEP), (0, SLOPE_STEP)] {
        match sample_heights(x + dx, z + dz, c) {
            Some((_, nh)) => max_diff = max_diff.max((nh - top).abs()),
            None => {
                near_edge = true;
                max_diff = max_diff.max(10);
            }
        }
    }

    let xf = x as f64;
    let zf = z as f64;
    let seed = c.seed as u32;
    let dist = (xf * xf + zf * zf).sqrt();
    let in_capital_plateau = dist <= (c.citadel_radius_m as f64) * 0.78;

    // 显著降低露岩坡度阈值，让山脊、台坎与峭壁自然裸露石灰岩/花岗岩/暖砂岩/青苔岩，消除单调大绿饼
    let steep = max_diff >= 4;
    let biome = fbm2(xf, zf, seed.wrapping_add(733), &[(155.0, 1.0), (62.0, 0.5), (26.0, 0.25)]);
    let moisture = fbm2(xf, zf, seed.wrapping_add(859), &[(210.0, 1.0), (88.0, 0.45)]);
    let high_alpine = top >= c.surface_y + 92;
    let mid_upland = top >= c.surface_y + 54;

    let surface_mat = if max_diff >= 6 || near_edge {
        if top >= c.surface_y + 68 {
            MAT_GRANITE
        } else {
            MAT_LIMESTONE
        }
    } else if max_diff >= 4 {
        if top >= c.surface_y + 72 {
            MAT_GRANITE
        } else if moisture < 0.46 {
            MAT_SANDSTONE
        } else {
            MAT_LIMESTONE
        }
    } else if max_diff >= 3 {
        if moisture > 0.54 {
            MAT_ROCK_MOSS
        } else {
            MAT_GRAVEL
        }
    } else if in_capital_plateau {
        // 城内王城高丘斜坡露青白/石灰岩；平地底色留绿草（城建阶段由全城石砖铺装覆盖）
        MAT_GRASS
    } else if high_alpine {
        // 最高峰顶覆盖薄雪冠与花岗岩脊
        if biome > 0.32 {
            MAT_SNOW
        } else {
            MAT_GRANITE
        }
    } else if mid_upland {
        // 高山草甸与碎石苔岩过渡带：青苔岩 + 浅金高山干草 + 深苔 + 碎石
        if biome > 0.66 {
            MAT_DRY_GRASS
        } else if biome < 0.34 {
            MAT_ROCK_MOSS
        } else if moisture < 0.42 {
            MAT_GRAVEL
        } else {
            MAT_MOSS
        }
    } else {
        // 低山丘陵牧场：绿草 + 幽谷青苔 + 向阳浅金草坡 + 局部碎石溪道
        if biome < 0.33 || moisture > 0.64 {
            MAT_MOSS
        } else if biome > 0.66 && moisture < 0.52 {
            MAT_DRY_GRASS
        } else if biome > 0.80 {
            MAT_GRAVEL
        } else {
            MAT_GRASS
        }
    };

    let warp_n = fbm2(xf, zf, seed.wrapping_add(911), &[(260.0, 1.0), (110.0, 0.45)]) * 2.0 - 1.0;
    let strata_warp = ((warp_n * (STRATA_WARP_MAX as f64)).round() as i32)
        .clamp(-STRATA_WARP_MAX, STRATA_WARP_MAX);

    Column {
        present: true,
        bottom,
        top,
        steep,
        surface_mat,
        strata_warp,
    }
}

/// 地质岩带基准标高（相对 `surface_y`）：
/// 浅层石灰岩（含薄砂岩夹层）→ 中上青灰岩 → 中下花岗岩 → 深部玄武岩山根。
#[inline]
fn rock_bands(c: &Config) -> (i32, i32, i32, i32, i32) {
    let sand_hi = c.surface_y - (c.max_depth_m / 40).max(4);
    let sand_lo = sand_hi - (c.max_depth_m / 55).max(3);
    let stone_y = c.surface_y - (c.max_depth_m / 11).max(12);
    let granite_y = c.surface_y - (c.max_depth_m / 4).max(24);
    let basalt_y = c.surface_y - ((c.max_depth_m * 45) / 100).max(40);
    (sand_hi, sand_lo, stone_y, granite_y, basalt_y)
}

#[inline]
fn rock_at_y(y: i32, strata_warp: i32, c: &Config) -> u16 {
    let (sand_hi, sand_lo, stone_y, granite_y, basalt_y) = rock_bands(c);
    let wy = y - strata_warp;
    if wy < basalt_y {
        MAT_BASALT
    } else if wy < granite_y {
        MAT_GRANITE
    } else if wy < stone_y {
        MAT_STONE
    } else if wy >= sand_lo && wy <= sand_hi {
        MAT_SANDSTONE
    } else {
        MAT_LIMESTONE
    }
}

/// 区间 `[min_y, max_y]` 考虑最大层理波幅 `±STRATA_WARP_MAX` 后仍完整落入单一岩带时返回其材质，否则 0。
#[inline]
fn uniform_rock_band(min_y: i32, max_y: i32, c: &Config) -> u16 {
    let (sand_hi, sand_lo, stone_y, granite_y, basalt_y) = rock_bands(c);
    let w = STRATA_WARP_MAX;
    if max_y < basalt_y - w {
        MAT_BASALT
    } else if min_y >= basalt_y + w && max_y < granite_y - w {
        MAT_GRANITE
    } else if min_y >= granite_y + w && max_y < stone_y - w {
        MAT_STONE
    } else if min_y >= stone_y + w && max_y < sand_lo - w {
        MAT_LIMESTONE
    } else if min_y > sand_hi + w {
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
        col.surface_mat
    } else if !col.steep && y >= col.top - c.soil_depth {
        MAT_SOIL
    } else {
        rock_at_y(y, col.strata_warp, c)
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
    fn galaxia_archipelago_has_cathedral_acropolis_flat_capital_plateau_and_satellites() {
        let cfg = Config::default();
        // 1. 中央大教堂圣台（Y = 30 m）、王城内堡岩丘（Y = 34 m）、首都台地（Y = 20 m）及 500 m+ 山根
        let (center_b, center_t) = sample_heights(0, 0, &cfg).expect("中心必须在主岛内");
        assert_eq!(center_t, 30, "中央大教堂圣台应稳在 Y=30m: {center_t}");
        assert!(center_b <= -500, "主岛中心倒锥应有 500m+ 厚实山体: {center_b}");

        let (_, citadel_t) = sample_heights(-93, 310, &cfg).expect("王城内堡岩丘必须在主岛内");
        assert_eq!(citadel_t, 34, "王城内堡独立高丘应稳在 Y=34m: {citadel_t}");

        let (_, plateau_t) = sample_heights(220, 180, &cfg).expect("首都台地必须在主岛内");
        assert_eq!(plateau_t, 20, "首都平缓台地应稳在 Y=20m: {plateau_t}");

        // 1b. 北侧外围环抱山脊应显著高于首都台地（不再平坦）
        let mut max_north_peak = i32::MIN;
        for z in (560..=980).step_by(20) {
            for x in (-600..=600).step_by(20) {
                if let Some((_, t)) = sample_heights(x, z, &cfg) {
                    max_north_peak = max_north_peak.max(t);
                }
            }
        }
        assert!(
            max_north_peak >= 75,
            "北侧环抱高山主峰应至少达 Y>=75m: {max_north_peak}"
        );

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
