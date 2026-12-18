//! Galaxia 云海群岛，以同一水平列定义地表、岩根与保守剪枝。
//! 帕尔明三级台地外是斜裂海湾、北部雪峰与南港，离岸分布九座卫星岛和十六座岩礁。
//! 蓝图采用默认领地米制坐标，采样入口统一按配置缩放到蓝图空间。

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
    /// 主岛底部岩根深度基准（米，如 520）。
    pub max_depth_m: i32,
    /// 外围玩家领地丘陵振幅（米，如 42.0）。
    pub top_amplitude: f64,
    /// 底部岩脊起伏（米，如 120.0）。
    pub bottom_roughness: f64,
    /// 平缓地表土层深度（米，如 4）。
    pub soil_depth: i32,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            seed: 20261207,
            radius_m: DESIGN_RADIUS as i32,
            citadel_radius_m: 560,
            surface_y: 0,
            max_depth_m: 520,
            top_amplitude: 42.0,
            bottom_roughness: 120.0,
            soil_depth: 4,
        }
    }
}

const DESIGN_RADIUS: f64 = 2500.0;
const MAIN_BOUND: f64 = 1800.0;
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

/// 局部长轴方向预先旋转，逐列只需点积。横向弯曲量以短半轴为单位。
struct Fragment {
    center: (f64, f64),
    axes: (f64, f64),
    along: (f64, f64),
    bend: f64,
    elevation: f64,
    depth: f64,
    spire: bool,
}

impl Fragment {
    /// 每座岛的位移场在这个外接圆内收束，供采样剪枝与包络证明共用。
    fn bound(&self) -> f64 {
        self.axes.0 * 1.25
    }
}

const fn fragment(
    center: (f64, f64),
    axes: (f64, f64),
    along: (f64, f64),
    bend: f64,
    elevation: f64,
    depth: f64,
    spire: bool,
) -> Fragment {
    Fragment {
        center,
        axes,
        along,
        bend,
        elevation,
        depth,
        spire,
    }
}

// 中心、长短半轴、长轴方向、弯度、基准标高与厚度相对最大深度的比例、是否为尖礁。
#[rustfmt::skip]
const SATELLITES: &[Fragment] = &[
    // 南港、南偏西长弧和东南裂片。
    fragment((130., -1990.), (347., 191.), (0.96, -0.28), -0.88, -0.10, 0.46, false),
    fragment((-1104., -1455.), (476., 265.), (0.8, -0.6), 0.85, -0.04, 0.62, false),
    fragment((1145., -1280.), (457., 194.), (0.8, 0.6), -0.67, 0.08, 0.43, false),
    // 东缘孤峰、东侧花园、北方船坞群与西部港湾。
    fragment((1873., -920.), (243., 146.), (0.6, 0.8), 0.24, 0.22, 0.72, false),
    fragment((1785., 486.), (463., 218.), (0.28, 0.96), 0.94, 0.04, 0.57, false),
    fragment((977., 1746.), (336., 174.), (0.8, -0.6), 0.44, -0.12, 0.38, false),
    fragment((-485., 1610.), (580., 265.), (0.96, -0.28), 0.88, 0.10, 0.53, false),
    fragment((-1375., 573.), (324., 203.), (0.6, 0.8), -0.37, -0.07, 0.56, false),
    fragment((-1950., -354.), (348., 137.), (0.28, -0.96), -0.61, 0.06, 0.44, false),
    // 南部离岸碎屑，避让六跨天桥。
    fragment((-415., -1165.), (117., 48.), (0.6, 0.8), -0.31, -0.17, 0.33, true),
    fragment((-311., -1324.), (59., 26.), (0.8, 0.6), 0.31, -0.09, 0.18, true),
    fragment((-460., -1425.), (40., 21.), (0.6, 0.8), 0.18, -0.24, 0.15, true),
    fragment((572., -1680.), (153., 61.), (0.8, 0.6), -0.54, 0.03, 0.43, true),
    fragment((397., -1765.), (52., 24.), (0.96, 0.28), 0.2, -0.14, 0.27, true),
    // 东岸裂谷与东北远洋。
    fragment((1386., -504.), (127., 47.), (0.28, 0.96), -0.23, 0.06, 0.42, true),
    fragment((1305., -642.), (49., 23.), (0.6, 0.8), 0.41, -0.07, 0.2, true),
    fragment((1690., 1260.), (182., 65.), (0.6, -0.8), 0.28, 0.11, 0.36, true),
    fragment((1574., 1463.), (62., 34.), (0.8, -0.6), 0.25, -0.1, 0.16, true),
    fragment((1425., 1612.), (39., 19.), (0.6, -0.8), -0.3, -0.26, 0.14, true),
    // 北部峡口与西侧断层。
    fragment((272., 1350.), (101., 36.), (0.96, -0.28), -0.42, -0.16, 0.32, true),
    fragment((125., 1464.), (52., 24.), (0.8, -0.6), 0.36, -0.27, 0.19, true),
    fragment((-1110., 1630.), (137., 73.), (0.8, 0.6), 0.59, 0.01, 0.39, true),
    fragment((-1310., 1503.), (64., 32.), (0.8, 0.6), -0.33, -0.04, 0.23, true),
    fragment((-1430., 32.), (143., 43.), (0.28, 0.96), -0.34, -0.16, 0.34, true),
    fragment((-1539., -144.), (72., 32.), (0.6, 0.8), 0.35, -0.11, 0.21, true),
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

#[inline]
fn norm(x: f64, z: f64) -> f64 {
    (x * x + z * z).sqrt()
}

/// 两个独立频带在同一坐标系位移，短波沿断层刻出岬角和碎边。
#[inline]
fn warp(x: f64, z: f64, seed: u32) -> f64 {
    noise2(x, z, seed) - 0.5 + (noise2(x * 3.7, z * 3.7, seed.wrapping_add(1013)) - 0.5) * 0.34
}

/// 用斜向长瓣扩展大陆架，从东、西、北切入峡湾。南端单独伸出接桥的岬角。
fn main_coast(x: f64, z: f64, seed: u32) -> f64 {
    let u = x + 278.0 * warp(x / 342.0, z / 342.0, seed.wrapping_add(17));
    let v = z + 256.0 * warp(x / 326.0, z / 326.0, seed.wrapping_add(43));
    let shelf = norm(u / 1026.0, v / 917.0);
    let west = norm((u + 655.0) / 794.0, (v - 0.45 * u - 105.0) / 405.0);
    let northwest = norm((u + 534.0) / 476.0, (v + 0.61 * u - 249.0) / 614.0);
    let northeast = norm((u - 510.0) / 649.0, (v - 0.51 * u - 352.0) / 545.0);
    let east = norm((u - 702.0) / 592.0, (v + 0.32 * u - 182.0) / 342.0);
    let south = norm((u - 106.0) / 608.0, (v + 0.09 * u + 557.0) / 454.0);
    let spur = norm((u + 644.0) / 364.0, (v - 247.0) / 295.0);
    let mainland = shelf
        .min(spur)
        .min(west)
        .min(northwest)
        .min(northeast)
        .min(east)
        .min(south);
    let east_inlet = norm((u - 1210.0) / 474.0, (v - 0.52 * u + 313.0) / 112.0);
    let west_inlet = norm((u + 1230.0) / 471.0, (v + 0.56 * u + 465.0) / 111.0);
    let north_inlet = norm((u + 0.45 * v - 488.0) / 124.0, (v - 1250.0) / 494.0);
    let coast = mainland.max(1.18 - 0.18 * east_inlet.min(west_inlet).min(north_inlet));
    let cape = norm((x + 0.24 * (z + 950.0)) / 192.0, (z + 708.0) / 355.0);
    let lip = (-z - 821.0 - 0.003 * x * x) / 250.0;
    let rho = coast.max(lip).min(cape);
    // 短波位移至多 0.039，更远的外海不可能重新进入岛内。
    if rho <= 0.72 || rho >= 1.05 {
        return rho;
    }
    let rock = noise2(x / 51.0, z / 51.0, seed.wrapping_add(83)) - 0.5;
    rho + rock
        * 0.078
        * smoothstep(0.72, 0.96, rho)
        * smoothstep(32.0, 96.0, x.abs() + (z + 1050.0).abs() * 0.24)
}

/// 山口只在官道通向岗哨的坡段展开，不贯穿整座山脉。
fn pass_relief(x: f64, z: f64) -> f64 {
    let ne = (x - 0.92 * z + 85.0).abs().max(390.0 - z);
    let nw = (z + 0.17 * x - 109.0).abs().max(475.0 + x);
    let se = (x + 0.66 * z + 159.0).abs().max(450.0 + z);
    let sw = (z - 0.55 * x + 122.0).abs().max(378.0 + x);
    0.25 + 0.75 * smoothstep(20.0, 154.0, ne.min(nw).min(se).min(sw))
}

/// 蓝图坐标只用于地形塑形。城内高台按实际米制半径放样。
fn sample_main_body(x: f64, z: f64, c: &Config) -> Option<(i32, i32)> {
    let dist_sq = x * x + z * z;
    if dist_sq >= MAIN_BOUND * MAIN_BOUND {
        return None;
    }
    let seed = c.seed as u32;
    let r = dist_sq.sqrt();
    let rho = main_coast(x, z, seed);
    if rho >= 1.0 {
        return None;
    }

    let scale = c.radius_m as f64 / DESIGN_RADIUS;
    let dist = r * scale;
    let citadel_r = (c.citadel_radius_m as f64).min(1150.0 * 0.85 * scale);
    let city_flat_r = citadel_r * 0.78;
    let acropolis_r = (citadel_r * 0.165).max(8.0);
    let acropolis_blend = if citadel_r >= 100.0 {
        1.0 - smoothstep(acropolis_r, acropolis_r * 1.26, dist)
    } else {
        0.0
    };
    let royal_hill_blend = if citadel_r >= 200.0 {
        let rc_dist = norm(x * scale - ROYAL_CITADEL_CX, z * scale - ROYAL_CITADEL_CZ);
        1.0 - smoothstep(56.0, 82.0, rc_dist)
    } else {
        0.0
    };
    let outer = smoothstep(city_flat_r, citadel_r * 1.06, dist);
    let mut height = CITADEL_PLATEAU_BOOST
        + CATHEDRAL_ACROPOLIS_BOOST * acropolis_blend
        + ROYAL_CITADEL_BOOST * royal_hill_blend;
    if outer > 0.0 {
        let hill = fbm2(
            x,
            z,
            seed.wrapping_add(101),
            &[(380.0, 1.0), (165.0, 0.55), (72.0, 0.28)],
        );
        let ridge = ridged2(
            x,
            z,
            seed.wrapping_add(211),
            &[(440.0, 1.0), (205.0, 0.56), (92.0, 0.26)],
        );
        let fine = ridged2(x, z, seed.wrapping_add(317), &[(140.0, 1.0), (62.0, 0.42)]);
        let nw = norm((x + 495.0) / 575.0, (z + 0.34 * x - 540.0) / 485.0);
        let ne = norm((x - 530.0) / 642.0, (z - 0.25 * x - 529.0) / 427.0);
        let massif = 1.0 - smoothstep(0.12, 1.25, nw.min(ne));
        let vista = smoothstep(300.0, 552.0, -z) * (1.0 - smoothstep(26.0, 228.0, x.abs()));
        let relief = 1.0 - (1.0 - pass_relief(x, z)) * (1.0 - smoothstep(929.0, 1150.0, r));
        let peaks = (0.51 + 2.18 * massif) * (0.23 + ridge * 0.72 + fine * 0.29);
        let hills = (hill - 0.47) * 1.45 + (fine - 0.35) * 0.78;
        let terrain = soft_terrace(
            ((peaks + hills) * c.top_amplitude * relief).max(-18.0),
            14.0,
            0.34,
        );
        let rim = smoothstep(0.79, 1.0, rho);
        let upland = (16.0 + terrain) * (1.0 - rim) - 16.0 * rim;
        let approach =
            16.0 - 2.0 * smoothstep(825.0, 982.0, -z) - 25.0 * smoothstep(1016.0, 1063.0, -z);
        height += outer * (upland * (1.0 - vista) + approach * vista - CITADEL_PLATEAU_BOOST);
    }
    let top = (c.surface_y as f64 + height + 0.5).floor() as i32;

    // 主龙骨偏北，次脊斜穿西岬和东北高地，外崖随局部岸线收束。
    let keel = norm((x + 0.38 * z) / 825.0, (z - 114.0) / 817.0);
    let west = norm((x + 704.0) / 780.0, (z - 0.53 * x - 153.0) / 316.0);
    let east = norm((x - 590.0) / 630.0, (z - 0.62 * x - 102.0) / 341.0);
    let ribs = (1.0 - keel).max(0.71 - west).max(0.84 - east).max(0.0);
    let rock = ridged2(x, z, seed.wrapping_add(419), &[(280.0, 1.0), (136.0, 0.52)]);
    let core = (1.0 - rho * rho).sqrt();
    let depth = c.max_depth_m as f64
        * (0.49 * core + 0.65 * ribs * (1.0 - smoothstep(0.72, 1.0, rho)))
        + c.bottom_roughness * core * (rock - 0.26);
    let bottom = (top as f64 - 6.0 - 22.0 * core)
        .min(c.surface_y as f64 - depth)
        .floor() as i32;
    Some((bottom, top))
}

/// 将岛体旋至局部坐标，再弯曲长轴，刻出双瓣裂隙与棱状碎礁。
fn sample_satellite_body(
    x: f64,
    z: f64,
    idx: usize,
    spec: &Fragment,
    c: &Config,
) -> Option<(i32, i32)> {
    let dx = x - spec.center.0;
    let dz = z - spec.center.1;
    let bound = spec.bound();
    let dist_sq = dx * dx + dz * dz;
    if dist_sq >= bound * bound {
        return None;
    }

    let (a, b) = spec.axes;
    let (cos, sin) = spec.along;
    let seed = (c.seed as u32).wrapping_add((idx + 1) as u32 * 7919);
    let u = (dx * cos + dz * sin) / a;
    let v = (dz * cos - dx * sin) / b - spec.bend * u * u;
    let p = u + 0.36 * warp(dx / b, dz / b, seed.wrapping_add(31));
    let q = v + 0.55 * warp(dx / b, dz / b, seed.wrapping_add(79));
    let mut rho = if spec.spire {
        p.abs() + 0.83 * q.abs()
    } else {
        norm(p, q) + (1.0 - smoothstep(0.0, 0.38, (p + 0.17).abs())) * q.max(0.0) * 0.62
    };
    rho = rho.max(dist_sq / (bound * bound));

    // 南港坐落在自然岩舌上，北侧沿海湾退让，桥面下方留空。
    let port = norm(x - 74.0, z + 1878.0);
    if idx == 0 {
        rho = rho
            .min(port / 89.0)
            .max((z + 1961.0 - 0.003 * (x - 74.0).powi(2)) / 130.0);
    }
    if rho >= 1.0 {
        return None;
    }

    let base = c.surface_y as f64 + spec.elevation * c.max_depth_m as f64;
    let crag = ridged2(
        dx,
        dz,
        seed.wrapping_add(269),
        &[(a * 0.55, 1.0), (a * 0.24, 0.44)],
    );
    let core = 1.0 - rho * rho;
    let peak = (1.0 - norm((p - 0.26) / 0.88, (q + 0.19) / 0.83)).max(0.0);
    let mut rise = if spec.spire {
        c.top_amplitude * (1.62 * (1.0 - rho) + (crag - 0.35) * 0.54)
    } else {
        let hill = fbm2(
            dx,
            dz,
            seed.wrapping_add(137),
            &[(a * 0.62, 1.0), (a * 0.28, 0.48)],
        );
        let terrain =
            (peak + 0.48 * crag + (hill - 0.42) * 0.51) * c.top_amplitude * spec.depth * 2.95;
        let rim = smoothstep(0.74, 1.0, rho);
        soft_terrace(terrain, 12.0, 0.35) * (1.0 - rim) - 10.0 * rim
    };
    if idx == 0 {
        let blend = smoothstep(36.0, 108.0, port);
        rise = 14.0 * (1.0 - blend) + rise * blend;
    }
    let top = (base + rise + 0.5).floor() as i32;

    let spur = (0.64 - norm(p + 0.49, q * 0.81)).max(0.0);
    let depth = spec.depth
        * (c.max_depth_m as f64 * (0.49 * core + 0.69 * peak.max(spur) * core.sqrt())
            + c.bottom_roughness * core * (crag - 0.27));
    let bottom = (top as f64 - 4.0 - 12.0 * core).min(base - depth).floor() as i32;
    Some((bottom, top))
}

/// 仅计算单列 `(bottom, top)`，供坡度评估与列构建共用（DRY）。
fn sample_heights(x: i32, z: i32, c: &Config) -> Option<(i32, i32)> {
    let scale = DESIGN_RADIUS / c.radius_m as f64;
    let xf = x as f64 * scale;
    let zf = z as f64 * scale;
    if xf * xf + zf * zf > DESIGN_RADIUS * DESIGN_RADIUS {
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
    for (dx, dz) in [
        (-SLOPE_STEP, 0),
        (SLOPE_STEP, 0),
        (0, -SLOPE_STEP),
        (0, SLOPE_STEP),
    ] {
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
    let biome = fbm2(
        xf,
        zf,
        seed.wrapping_add(733),
        &[(155.0, 1.0), (62.0, 0.5), (26.0, 0.25)],
    );
    let moisture = fbm2(
        xf,
        zf,
        seed.wrapping_add(859),
        &[(210.0, 1.0), (88.0, 0.45)],
    );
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

    let warp_n = fbm2(
        xf,
        zf,
        seed.wrapping_add(911),
        &[(260.0, 1.0), (110.0, 0.45)],
    ) * 2.0
        - 1.0;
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

        // 保守剪枝 2：整块每列都在岛内、且完全处于土层之下与岩根底之上、并落在单一岩带 -> 必为该岩石。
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
        assert!(
            center_b <= -500,
            "主岛中心岩根应有 500m+ 厚实山体: {center_b}"
        );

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
            max_north_peak >= 95,
            "北侧环抱高山主峰应至少达 Y>=95m: {max_north_peak}"
        );

        // 2. 主岛与卫星岛之间存在采光云隙（约 1400 m 处南向空隙）
        assert!(
            sample_heights(0, -1400, &cfg).is_none(),
            "主岛外缘与外圈卫星岛之间应留有采光天空缝隙"
        );

        // 3. 外圈卫星浮岛真实存在且比主岛更薄（保留南向门户旧落点）
        let sat_rad = (-88.0_f64).to_radians();
        let sx = (sat_rad.cos() * 0.82 * cfg.radius_m as f64) as i32;
        let sz = (sat_rad.sin() * 0.82 * cfg.radius_m as f64) as i32;
        let (sat_b, sat_t) = sample_heights(sx, sz, &cfg).expect("南向门户卫星岛必须存在");
        assert!(
            sat_t < center_t,
            "南向垫脚卫星岛应略低于主岛以便接桥: {sat_t} vs {center_t}"
        );
        assert!((center_t - center_b) > (sat_t - sat_b));

        // 4. 5 km 外围远端必须彻底为空
        assert!(sample_heights(3000, 0, &cfg).is_none());
        assert!(sample_heights(0, -3000, &cfg).is_none());
    }

    #[test]
    fn main_coast_has_distinct_capes_and_bays() {
        let cfg = Config::default();
        let radii = std::array::from_fn::<_, 24, _>(|i| {
            let (dz, dx) = (i as f64 * 15.0).to_radians().sin_cos();
            (1..=1800)
                .rev()
                .step_by(5)
                .find(|&r| sample_main_body(dx * r as f64, dz * r as f64, &cfg).is_some())
                .unwrap()
        });
        assert!(
            radii.iter().max().unwrap() - radii.iter().min().unwrap() >= 500,
            "{radii:?}"
        );
    }

    #[test]
    fn skybridge_lands_on_both_ports_and_clears_the_channel() {
        let cfg = Config::default();
        for (z, y) in [(-66, 30), (-242, 20), (-1000, 14)] {
            assert_eq!(sample_heights(0, z, &cfg).unwrap().1, y);
        }
        for z in -1016..=-437 {
            let plaza = z <= -986;
            let half_width = if plaza { 16 } else { 6 };
            for x in -half_width..=half_width {
                let (_, top) = sample_main_body(x as f64, z as f64, &cfg).expect("南御道不能断开");
                assert!(!plaza || (8..=14).contains(&top), "{x},{z}: {top}");
            }
        }
        for dx in -36..=36 {
            for dz in -36..=36 {
                if dx * dx + dz * dz <= 36 * 36 {
                    let (_, top) = sample_satellite_body(
                        74.0 + dx as f64,
                        -1878.0 + dz as f64,
                        0,
                        &SATELLITES[0],
                        &cfg,
                    )
                    .expect("南港必须落地");
                    assert!((-46..=-38).contains(&top), "{dx},{dz}: {top}");
                }
            }
        }
        for z in -1858..=-1014 {
            let t = (-1014 - z) as f64 / 844.0;
            let center = (74.0 * t).round_ties_even() as i32;
            let clear = (-1800..=-1120).contains(&z);
            let margin = if clear { 48 } else { 7 };
            for x in center - margin..=center + margin {
                if let Some((_, top)) = sample_heights(x, z, &cfg) {
                    assert!(
                        !clear && top <= (14.0 - 52.0 * t).round_ties_even() as i32,
                        "{x},{z}: {top}"
                    );
                }
            }
        }
    }

    #[test]
    fn satellite_arc_has_a_long_shard_and_varied_distances() {
        let cfg = Config::default();
        let mut nearest = f64::INFINITY;
        let mut farthest = 0.0_f64;
        let mut elongated = false;
        for (idx, spec) in SATELLITES.iter().enumerate().filter(|(_, s)| !s.spire) {
            let (x, z) = spec.center;
            nearest = nearest.min(norm(x, z));
            farthest = farthest.max(norm(x, z));
            // 在实际岸线上量过岛心的两条弦，避免只有蓝图参数改变而采样仍为正圆。
            let chord = |dx: f64, dz: f64| {
                (-750..=750)
                    .step_by(5)
                    .filter(|&r| {
                        sample_satellite_body(x + r as f64 * dx, z + r as f64 * dz, idx, spec, &cfg)
                            .is_some()
                    })
                    .count()
            };
            let (dx, dz) = spec.along;
            elongated |= chord(dx, dz) > 2 * chord(-dz, dx);
        }
        assert!(farthest - nearest > 400.0 && elongated);
    }

    #[test]
    fn fragment_bounds_fit_inside_the_star_track_at_any_scale() {
        let cfg = Config::default();
        let track = 2436.0;
        assert!(
            MAIN_BOUND < track && track < DESIGN_RADIUS && DESIGN_RADIUS < outer_bound_radius(&cfg)
        );
        for (idx, spec) in SATELLITES.iter().enumerate() {
            let (x, z) = spec.center;
            assert!(norm(x, z) + spec.bound() < track, "第 {idx} 座越界");
            assert!(sample_satellite_body(x, z, idx, spec, &cfg).is_some());
        }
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
