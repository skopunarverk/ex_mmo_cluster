//! Sekai 宏观图集（.vxat）驱动的确定性体素局部合成器（切片 S5）。
//!
//! 职责边界：
//! - 宏观地形高程、水体（海/湖/坡度河）、生物群落、岩带、森林密度、温度湿度与城路压平掩码
//!   100% 服从 Sekai 导出的角点对齐瓦片（`129×129` 等）；
//! - 局部体素细节（有界微起伏、洞穴、矿脉、树干树冠、地被花草、水/冰面、多层表皮归约）
//!   在请求时确定性即时合成，与 `voxim_worldgen` 共用 `skin.rs` / `noise.rs` / `tree_shapes.rs`。

use crate::{
    noise::*,
    skin::{self, Value, EXTENT, OWNED},
    tree_shapes::*,
};

/// 无地表水哨兵（i16::MIN）。
pub const NO_WATER_Q4: i16 = i16::MIN;

pub const FLAG_RIVER: u8 = 1 << 0;
pub const FLAG_LAKE: u8 = 1 << 1;
pub const FLAG_OCEAN: u8 = 1 << 2;
pub const FLAG_COASTAL_CLIFF: u8 = 1 << 3;
pub const FLAG_FLATTEN: u8 = 1 << 4;
/// 河谷/滨水过渡缓坡掩码（平滑衰减中尺度丘陵起伏，防止河岸陡坎或壅水）。
pub const FLAG_VALLEY: u8 = 1 << 5;

const MAT_AIR: u16 = 0;
const MAT_GRASS: u16 = 1;
const MAT_DRY_GRASS: u16 = 2;
const MAT_MOSS: u16 = 3;
const MAT_SNOW: u16 = 4;
const MAT_SAND: u16 = 5;
const MAT_GRAVEL: u16 = 6;
const MAT_DIRT: u16 = 7;
const MAT_CLAY: u16 = 8;
const MAT_SANDSTONE: u16 = 9;
const MAT_STONE: u16 = 11;
const MAT_GRANITE: u16 = 12;
const MAT_BASALT: u16 = 13;
const MAT_ICE: u16 = 20;
const MAT_WATER: u16 = 21;

const CAVE_MIN_Y: i32 = -384;
const CAVE_COVER: i32 = 12;
const CAVE_THRESHOLD: f64 = 0.70;
const VEIN_THRESHOLD: f64 = 0.75;
const GRANITE_DEPTH: i32 = 96;
const BASALT_DEPTH: i32 = 288;
const SLOPE_BASELINE: i32 = 4;
const TREE_GRID: i32 = 6;
const TREE_MAX: usize = 9;
const TREE_CLEAR: i32 = 16;
const TREE_WOOD: [u16; 4] = [19, 25, 26, 27];
const TREE_LEAVES: u16 = 28;
const FLORA_SALT: u32 = 0x534b464c;
const MICRO_SALT: u32 = 0x534b4d52;
const HILL_SALT_A: u32 = 0x534b4831;
const HILL_SALT_B: u32 = 0x534b4832;
const RIDGE_SALT_A: u32 = 0x534b5231;
const RIDGE_SALT_B: u32 = 0x534b5232;
const GLADE_SALT: u32 = 0x534b474c;

#[inline]
fn smoothstep(edge0: f64, edge1: f64, x: f64) -> f64 {
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// 给定宏观海拔，返回中尺度丘陵 + 锐脊山脉放大的严格上界幅度（米）。
/// 基于 Musgrave (1989) 坡度/海拔调制分形放大原则：近海与水面平滑归零，高地与山地逐级增强，
/// 同时供 `column_height` 与 `column_bounds` 共用（SSOT），保证列边界 100% 保守。
#[inline]
fn relief_amplitudes(height_m: f64, sea_level: i32, micro_relief_m: f64) -> (f64, f64) {
    let meso_scale = (micro_relief_m.max(0.0) / 2.0).clamp(0.0, 4.0);
    if meso_scale <= 0.0 {
        return (0.0, 0.0);
    }
    let above_sea = (height_m - sea_level as f64).max(0.0);
    let coast_ramp = smoothstep(4.0, 36.0, above_sea);
    let hill_amp = (12.0 + 18.0 * smoothstep(24.0, 200.0, above_sea)) * coast_ramp * meso_scale;
    let ridge_amp = 42.0 * smoothstep(90.0, 400.0, above_sea) * coast_ramp * meso_scale;
    (hill_amp, ridge_amp)
}

/// Sekai 合成参数配置。
#[derive(Clone, Copy, Debug)]
pub struct SynthConfig {
    pub seed: i64,
    pub sea_level: i32,
    pub soil_depth: i32,
    pub cave_max_depth: i32,
    pub micro_relief_m: f64,
    pub tile_size_m: i32,
    pub grid_step_m: i32,
}

impl Default for SynthConfig {
    fn default() -> Self {
        Self {
            seed: 1337,
            sea_level: 64,
            soil_depth: 4,
            cave_max_depth: 96,
            micro_relief_m: 2.0,
            tile_size_m: 1024,
            grid_step_m: 8,
        }
    }
}

impl SynthConfig {
    pub fn samples_per_side(&self) -> usize {
        (self.tile_size_m / self.grid_step_m + 1) as usize
    }

    pub fn expected_tile_bytes(&self) -> usize {
        let n = self.samples_per_side();
        n * n * 10
    }

    pub fn micro_margin(&self) -> i32 {
        self.micro_relief_m.abs().ceil() as i32 + 1
    }
}

/// 一块已解压、只读借用的 `.vxat` 平面通道瓦片。
#[derive(Clone, Copy)]
pub struct AtlasTileRef<'a> {
    pub tx: i32,
    pub tz: i32,
    pub data: &'a [u8],
    pub side: usize,
}

impl<'a> AtlasTileRef<'a> {
    #[inline]
    fn idx(&self, gx: usize, gz: usize) -> usize {
        gz * self.side + gx
    }

    #[inline]
    fn n(&self) -> usize {
        self.side * self.side
    }

    #[inline]
    fn height_q4(&self, idx: usize) -> i16 {
        let o = idx * 2;
        i16::from_le_bytes([self.data[o], self.data[o + 1]])
    }

    #[inline]
    fn water_q4(&self, idx: usize) -> i16 {
        let o = self.n() * 2 + idx * 2;
        i16::from_le_bytes([self.data[o], self.data[o + 1]])
    }

    #[inline]
    fn biome(&self, idx: usize) -> u8 {
        self.data[self.n() * 4 + idx]
    }

    #[inline]
    fn rock_province(&self, idx: usize) -> u8 {
        self.data[self.n() * 5 + idx]
    }

    #[inline]
    fn forest_density(&self, idx: usize) -> u8 {
        self.data[self.n() * 6 + idx]
    }

    #[inline]
    fn moisture(&self, idx: usize) -> u8 {
        self.data[self.n() * 7 + idx]
    }

    #[inline]
    fn temperature_i8(&self, idx: usize) -> i8 {
        self.data[self.n() * 8 + idx] as i8
    }

    #[inline]
    fn flags(&self, idx: usize) -> u8 {
        self.data[self.n() * 9 + idx]
    }
}

/// 覆盖一次查询所需的一组只读瓦片窗口（O(1) 二维表直接索引）。
pub struct TileWindow<'a> {
    pub tiles: Vec<AtlasTileRef<'a>>,
    pub config: SynthConfig,
    tx_min: i32,
    tz_min: i32,
    grid_w: usize,
    grid_h: usize,
    grid: Vec<Option<AtlasTileRef<'a>>>,
}

#[derive(Clone, Copy)]
struct MacroSample {
    height_m: f64,
    water_m: Option<f64>,
    biome: u8,
    rock_province: u16,
    forest_density: f64,
    moisture: f64,
    temperature_c: f64,
    flags: u8,
    flatten: f64,
    valley_damp: f64,
}

impl<'a> TileWindow<'a> {
    pub fn new(tiles: Vec<AtlasTileRef<'a>>, config: SynthConfig) -> Self {
        if tiles.is_empty() {
            return Self {
                tiles,
                config,
                tx_min: 0,
                tz_min: 0,
                grid_w: 0,
                grid_h: 0,
                grid: Vec::new(),
            };
        }
        let mut tx_min = i32::MAX;
        let mut tx_max = i32::MIN;
        let mut tz_min = i32::MAX;
        let mut tz_max = i32::MIN;
        for t in &tiles {
            tx_min = tx_min.min(t.tx);
            tx_max = tx_max.max(t.tx);
            tz_min = tz_min.min(t.tz);
            tz_max = tz_max.max(t.tz);
        }
        let grid_w = (tx_max - tx_min + 1) as usize;
        let grid_h = (tz_max - tz_min + 1) as usize;
        let mut grid = vec![None; grid_w * grid_h];
        for &t in &tiles {
            let idx = (t.tz - tz_min) as usize * grid_w + (t.tx - tx_min) as usize;
            grid[idx] = Some(t);
        }
        Self {
            tiles,
            config,
            tx_min,
            tz_min,
            grid_w,
            grid_h,
            grid,
        }
    }

    #[inline]
    fn find_tile(&self, tx: i32, tz: i32) -> Option<AtlasTileRef<'a>> {
        if self.grid_w == 0 {
            return None;
        }
        let dx = tx - self.tx_min;
        let dz = tz - self.tz_min;
        if dx >= 0 && dz >= 0 && (dx as usize) < self.grid_w && (dz as usize) < self.grid_h {
            self.grid[dz as usize * self.grid_w + dx as usize]
        } else {
            None
        }
    }

    fn sample_macro(&self, x: i32, z: i32) -> MacroSample {
        let ts = self.config.tile_size_m;
        let step = self.config.grid_step_m;
        let tx = x.div_euclid(ts);
        let tz = z.div_euclid(ts);

        let (tile, lx, lz) = match self.find_tile(tx, tz) {
            Some(t) => (t, x - tx * ts, z - tz * ts),
            None => {
                // O(1) 按图集瓦片网格边界夹紧（零线性扫描，边界无缝延续）。
                let ctx = tx.clamp(self.tx_min, self.tx_min + self.grid_w as i32 - 1);
                let ctz = tz.clamp(self.tz_min, self.tz_min + self.grid_h as i32 - 1);
                if let Some(nearest) = self.find_tile(ctx, ctz).or_else(|| self.tiles.first().copied()) {
                    let clamped_x = x.clamp(nearest.tx * ts, nearest.tx * ts + ts);
                    let clamped_z = z.clamp(nearest.tz * ts, nearest.tz * ts + ts);
                    (
                        nearest,
                        clamped_x - nearest.tx * ts,
                        clamped_z - nearest.tz * ts,
                    )
                } else {
                    return MacroSample {
                        height_m: (self.config.sea_level - 16) as f64,
                        water_m: Some(self.config.sea_level as f64),
                        biome: 0,
                        rock_province: MAT_BASALT,
                        forest_density: 0.0,
                        moisture: 1.0,
                        temperature_c: 12.0,
                        flags: FLAG_OCEAN,
                        flatten: 1.0,
                        valley_damp: 1.0,
                    };
                }
            }
        };

        let max_g = tile.side - 1;
        let gx0 = ((lx / step) as usize).min(max_g);
        let gz0 = ((lz / step) as usize).min(max_g);
        let gx1 = (gx0 + 1).min(max_g);
        let gz1 = (gz0 + 1).min(max_g);
        let fx = if gx0 == gx1 {
            0.0
        } else {
            (lx - (gx0 as i32) * step) as f64 / step as f64
        };
        let fz = if gz0 == gz1 {
            0.0
        } else {
            (lz - (gz0 as i32) * step) as f64 / step as f64
        };

        let i00 = tile.idx(gx0, gz0);
        let i10 = tile.idx(gx1, gz0);
        let i01 = tile.idx(gx0, gz1);
        let i11 = tile.idx(gx1, gz1);

        let w00 = (1.0 - fx) * (1.0 - fz);
        let w10 = fx * (1.0 - fz);
        let w01 = (1.0 - fx) * fz;
        let w11 = fx * fz;

        let height_m = (tile.height_q4(i00) as f64 * w00
            + tile.height_q4(i10) as f64 * w10
            + tile.height_q4(i01) as f64 * w01
            + tile.height_q4(i11) as f64 * w11)
            / 16.0;

        let mut wet_w = 0.0;
        let mut wet_sum = 0.0;
        for &(idx, w) in &[(i00, w00), (i10, w10), (i01, w01), (i11, w11)] {
            let wq = tile.water_q4(idx);
            if wq != NO_WATER_Q4 {
                wet_w += w;
                wet_sum += (wq as f64 / 16.0) * w;
            }
        }
        let water_m = if wet_w >= 0.5 {
            Some(wet_sum / wet_w)
        } else {
            None
        };

        let forest_density = (tile.forest_density(i00) as f64 * w00
            + tile.forest_density(i10) as f64 * w10
            + tile.forest_density(i01) as f64 * w01
            + tile.forest_density(i11) as f64 * w11)
            / 255.0;

        let moisture = (tile.moisture(i00) as f64 * w00
            + tile.moisture(i10) as f64 * w10
            + tile.moisture(i01) as f64 * w01
            + tile.moisture(i11) as f64 * w11)
            / 255.0;

        let temperature_c = tile.temperature_i8(i00) as f64 * w00
            + tile.temperature_i8(i10) as f64 * w10
            + tile.temperature_i8(i01) as f64 * w01
            + tile.temperature_i8(i11) as f64 * w11;

        let flatten = (if tile.flags(i00) & FLAG_FLATTEN != 0 { w00 } else { 0.0 })
            + (if tile.flags(i10) & FLAG_FLATTEN != 0 { w10 } else { 0.0 })
            + (if tile.flags(i01) & FLAG_FLATTEN != 0 { w01 } else { 0.0 })
            + (if tile.flags(i11) & FLAG_FLATTEN != 0 { w11 } else { 0.0 });

        let is_damp = |idx: usize| -> bool {
            tile.water_q4(idx) != NO_WATER_Q4
                || tile.flags(idx) & (FLAG_RIVER | FLAG_LAKE | FLAG_OCEAN | FLAG_VALLEY) != 0
        };
        let valley_damp = (if is_damp(i00) { w00 } else { 0.0 })
            + (if is_damp(i10) { w10 } else { 0.0 })
            + (if is_damp(i01) { w01 } else { 0.0 })
            + (if is_damp(i11) { w11 } else { 0.0 });

        let n_idx = match (fx >= 0.5, fz >= 0.5) {
            (false, false) => i00,
            (true, false) => i10,
            (false, true) => i01,
            (true, true) => i11,
        };
        let raw_prov = tile.rock_province(n_idx) as u16;
        let rock_province = if (9..=14).contains(&raw_prov) {
            raw_prov
        } else {
            MAT_STONE
        };

        MacroSample {
            height_m,
            water_m,
            biome: tile.biome(n_idx),
            rock_province,
            forest_density,
            moisture,
            temperature_c,
            flags: tile.flags(n_idx),
            flatten,
            valley_damp,
        }
    }

    fn column_height(&self, x: i32, z: i32) -> (i32, MacroSample) {
        let m = self.sample_macro(x, z);
        let underwater = m.water_m.is_some_and(|w| w > m.height_m + 0.25);
        let land_mask = (1.0 - m.flatten) * (1.0 - m.valley_damp);
        let micro_scale = if underwater { 0.25 } else { 1.0 } * (1.0 - m.flatten);

        let mut delta = 0.0;
        if self.config.micro_relief_m > 0.0 {
            let seed = self.config.seed as u32;
            let fx = x as f64;
            let fz = z as f64;
            if micro_scale > 0.0 {
                let n = noise2(fx / 28.0, fz / 28.0, seed ^ MICRO_SALT);
                delta += (n - 0.5) * 2.0 * self.config.micro_relief_m * micro_scale;
            }
            if land_mask > 0.0 {
                let (hill_amp, ridge_amp) =
                    relief_amplitudes(m.height_m, self.config.sea_level, self.config.micro_relief_m);
                if hill_amp > 0.0 {
                    // 双频中尺度丘陵（220 m + 92 m 波长），消除低频大平面在 L4/L5 上的规整台阶感。
                    let h1 = noise2(fx / 220.0, fz / 220.0, seed ^ HILL_SALT_A) * 2.0 - 1.0;
                    let h2 = noise2(fx / 92.0, fz / 92.0, seed ^ HILL_SALT_B) * 2.0 - 1.0;
                    delta += (0.68 * h1 + 0.32 * h2) * hill_amp * land_mask;
                }
                if ridge_amp > 0.0 {
                    // Musgrave 锐脊分形（360 m + 145 m 波长），高地与山地雕出山脊、山谷与岩崖轮廓。
                    let r1 = 1.0 - (noise2(fx / 360.0, fz / 360.0, seed ^ RIDGE_SALT_A) * 2.0 - 1.0).abs();
                    let r2 = 1.0 - (noise2(fx / 145.0, fz / 145.0, seed ^ RIDGE_SALT_B) * 2.0 - 1.0).abs();
                    let ridge = 0.70 * (r1 * r1) + 0.30 * (r2 * r2); // [0, 1]
                    delta += (ridge * 2.0 - 1.0) * 0.65 * ridge_amp * land_mask;
                }
            }
        }
        let height = (m.height_m + delta + 0.5).floor() as i32;
        (height, m)
    }
}

#[derive(Clone, Copy, Default)]
struct Tree {
    species: u8,
    dx: i8,
    dz: i8,
    base: i32,
}

#[derive(Clone, Copy)]
struct Profile {
    height: i32,
    water_y: i32, // i32::MIN 表示无水
    cover: u16,
    soil: u16,
    province: u16,
    flags: u8, // bit0=has_water, bit1=frozen_water, bit2=flattened
    tree_count: u8,
    tree_start: u32,
}

const PROF_HAS_WATER: u8 = 1 << 0;
const PROF_FROZEN: u8 = 1 << 1;
const PROF_FLATTENED: u8 = 1 << 2;

impl Profile {
    #[inline]
    fn has_water(self) -> bool {
        self.flags & PROF_HAS_WATER != 0
    }
    #[inline]
    fn frozen_water(self) -> bool {
        self.flags & PROF_FROZEN != 0
    }
    #[inline]
    fn flattened(self) -> bool {
        self.flags & PROF_FLATTENED != 0
    }
}

fn ground_from_macro(height: i32, slope: i32, m: MacroSample) -> Profile {
    let water_y = match m.water_m {
        Some(w) => (w + 0.5).floor() as i32,
        None => i32::MIN,
    };
    let has_water = m.water_m.is_some() && water_y > height;
    let frozen_water = has_water && m.temperature_c <= -2.0;

    let cover;
    let soil;
    let mut province = m.rock_province;

    if has_water {
        // 河床/湖底/海底：高流速或陡岸为砂砾，其余沙或黏土。
        cover = if m.flags & FLAG_RIVER != 0 && slope >= 2 {
            MAT_GRAVEL
        } else if m.moisture >= 0.65 && m.flags & FLAG_OCEAN == 0 {
            MAT_CLAY
        } else {
            MAT_SAND
        };
        soil = if cover == MAT_SAND { MAT_SAND } else { MAT_CLAY };
    } else if slope >= 4 || (m.flags & FLAG_COASTAL_CLIFF != 0 && slope >= 3) {
        cover = province;
        soil = province;
    } else if slope >= 3 {
        cover = MAT_GRAVEL;
        soil = MAT_DIRT;
    } else {
        match m.biome {
            0 | 1 => {
                cover = MAT_SAND;
                soil = MAT_SAND;
            }
            3 => {
                cover = MAT_DRY_GRASS;
                soil = MAT_DIRT;
            }
            4 => {
                cover = MAT_MOSS;
                soil = if m.moisture >= 0.65 { MAT_CLAY } else { MAT_DIRT };
            }
            5 => {
                cover = MAT_SNOW;
                soil = MAT_DIRT;
            }
            6 => {
                cover = MAT_SAND;
                soil = MAT_SAND;
                province = MAT_SANDSTONE;
            }
            8 => {
                cover = if m.temperature_c < 8.0 { MAT_MOSS } else { MAT_GRASS };
                soil = MAT_CLAY;
            }
            9 => {
                cover = if m.temperature_c <= 0.0 { MAT_SNOW } else { MAT_GRAVEL };
                soil = province;
            }
            _ => {
                if m.temperature_c <= -1.0 {
                    cover = MAT_SNOW;
                } else if m.temperature_c < 6.0 {
                    cover = MAT_MOSS;
                } else if m.moisture < 0.30 {
                    cover = MAT_DRY_GRASS;
                } else {
                    cover = MAT_GRASS;
                }
                soil = if m.moisture >= 0.68 { MAT_CLAY } else { MAT_DIRT };
            }
        }
    }

    let mut pflags = 0u8;
    if has_water {
        pflags |= PROF_HAS_WATER;
    }
    if frozen_water {
        pflags |= PROF_FROZEN;
    }
    if m.flatten >= 0.5 {
        pflags |= PROF_FLATTENED;
    }

    Profile {
        height,
        water_y,
        cover,
        soil,
        province,
        flags: pflags,
        tree_count: 0,
        tree_start: 0,
    }
}

fn tree_species_for(biome: u8, temp_c: f64, hash: u32) -> u8 {
    match biome {
        4 => {
            if (hash & 3) == 0 { 1 } else { 3 } // 云杉为主 + 少量桦树
        }
        7 => match hash % 5 {
            0 | 1 => 0, // 橡树
            2 | 3 => 2, // 枫树
            _ => 1,     // 桦树
        },
        _ if temp_c < 7.0 => if (hash & 1) == 0 { 3 } else { 1 },
        _ => (hash % 4) as u8,
    }
}

#[cfg(test)]
fn profile_at(
    window: &TileWindow,
    x: i32,
    z: i32,
    height: i32,
    slope: i32,
    m: MacroSample,
) -> (Profile, Vec<Tree>) {
    let mut p = ground_from_macro(height, slope, m);
    let mut trees = Vec::new();
    let gx = x.div_euclid(TREE_GRID);
    let gz = z.div_euclid(TREE_GRID);
    let seed = window.config.seed as u32;

    for nz in gz - 1..=gz + 1 {
        for nx in gx - 1..=gx + 1 {
            let hash = squirrel(nz as u32, squirrel(nx as u32, seed ^ 0x54524545));
            let cx = nx * TREE_GRID + (hash % TREE_GRID as u32) as i32;
            let cz = nz * TREE_GRID + ((hash >> 8) % TREE_GRID as u32) as i32;
            if (x - cx).abs() > TREE_RADIUS || (z - cz).abs() > TREE_RADIUS {
                continue;
            }
            let (ch, cm) = if x == cx && z == cz {
                (height, m)
            } else {
                window.column_height(cx, cz)
            };
            if cm.flatten >= 0.25 || cm.forest_density <= 0.01 {
                continue;
            }
            if ((hash >> 20) % 1000) as f64 >= cm.forest_density * 920.0 {
                continue;
            }
            let center = if x == cx && z == cz {
                p
            } else {
                let d = SLOPE_BASELINE;
                let cs = [(-d, 0), (d, 0), (0, -d), (0, d)]
                    .iter()
                    .map(|&(dx, dz)| (window.column_height(cx + dx, cz + dz).0 - ch).abs())
                    .max()
                    .unwrap();
                ground_from_macro(ch, cs, cm)
            };
            if !center.has_water() && !center.flattened() && (center.cover == MAT_GRASS || center.cover == MAT_MOSS) {
                trees.push(Tree {
                    species: tree_species_for(cm.biome, cm.temperature_c, hash >> 16),
                    dx: (x - cx) as i8,
                    dz: (z - cz) as i8,
                    base: center.height,
                });
            }
        }
    }
    p.tree_count = trees.len().min(TREE_MAX) as u8;
    (p, trees)
}

fn deep(c: &SynthConfig) -> i32 {
    c.soil_depth.max(c.cave_max_depth)
}

fn classify_cell(p: [i32; 3], prof: Profile, trees: &[Tree], c: &SynthConfig, free: [bool; 2]) -> u16 {
    let [x, y, z] = p;
    if y >= prof.height {
        if prof.has_water() && y < prof.water_y {
            if prof.frozen_water() && y == prof.water_y - 1 {
                return MAT_ICE;
            }
            return MAT_WATER;
        }
        let above = y - prof.height;
        if above < TREE_CLEAR && !trees.is_empty() {
            for t in trees {
                let rel = y - t.base;
                if t.dx == 0 && t.dz == 0 && rel >= 0 && rel < TREE_TRUNK_HEIGHT[t.species as usize] {
                    return TREE_WOOD[t.species as usize];
                }
            }
            for t in trees {
                let rel = y - t.base;
                if rel >= 0 && rel < TREE_LEVELS {
                    let row = TREE_CROWN[t.species as usize][rel as usize][(t.dz as i32 + TREE_RADIUS) as usize];
                    if row >> (t.dx as i32 + TREE_RADIUS) & 1 == 1 {
                        return TREE_LEAVES + t.species as u16;
                    }
                }
            }
        }
        if above == 0 && !prof.has_water() && !prof.flattened() && (prof.cover == MAT_GRASS || prof.cover == MAT_MOSS) {
            let hash = squirrel(z as u32, squirrel(x as u32, (c.seed as u32) ^ FLORA_SALT));
            let roll = hash % 100;
            let moss = prof.cover == MAT_MOSS;
            let [short, tall, fern, flower] = if moss { [10, 14, 26, 27] } else { [20, 28, 31, 34] };
            if roll < short { return 32; }
            if roll < tall { return 33; }
            if roll < fern { return 34; }
            if roll < flower {
                let patch = squirrel(
                    z.div_euclid(8) as u32,
                    squirrel(x.div_euclid(8) as u32, (c.seed as u32) ^ FLORA_SALT ^ 1),
                );
                return 35 + (patch % 5) as u16;
            }
        }
        return MAT_AIR;
    }

    let depth = prof.height as i64 - y as i64;
    if !free[0]
        && y >= CAVE_MIN_Y
        && depth > CAVE_COVER as i64
        && depth <= c.cave_max_depth as i64
        && fbm3(&CAVE, p, (c.seed as u32) ^ CAVE_SALT) > CAVE_THRESHOLD
    {
        return MAT_AIR;
    }
    if depth == 1 {
        return prof.cover;
    }
    if depth <= c.soil_depth as i64 {
        return prof.soil;
    }
    if !free[1]
        && depth <= c.cave_max_depth as i64
        && fbm3(&VEIN, p, (c.seed as u32) ^ VEIN_SALT) > VEIN_THRESHOLD
    {
        return if depth <= 24 {
            15
        } else if depth <= 44 {
            16
        } else if depth <= 52 {
            24
        } else if depth <= 80 {
            17
        } else if depth <= 88 {
            18
        } else {
            23
        };
    }
    if y < c.sea_level - BASALT_DEPTH {
        MAT_BASALT
    } else if y < c.sea_level - GRANITE_DEPTH {
        MAT_GRANITE
    } else {
        prof.province
    }
}

#[derive(Clone, Copy)]
struct Node {
    hmin: i32,
    hmax: i32,
    top_max: i32,
    min_water_y: i32,
    all_water: bool,
    any_frozen: bool,
    cmin: u16,
    cmax: u16,
    smin: u16,
    smax: u16,
    pmin: u16,
    pmax: u16,
}

impl Node {
    fn from(p: Profile) -> Self {
        let top = if p.has_water() {
            p.water_y.max(p.height + TREE_CLEAR)
        } else {
            p.height + TREE_CLEAR
        };
        Self {
            hmin: p.height,
            hmax: p.height,
            top_max: top,
            min_water_y: if p.has_water() { p.water_y } else { i32::MIN },
            all_water: p.has_water(),
            any_frozen: p.frozen_water(),
            cmin: p.cover,
            cmax: p.cover,
            smin: p.soil,
            smax: p.soil,
            pmin: p.province,
            pmax: p.province,
        }
    }

    fn combine(a: Self, b: Self) -> Self {
        Self {
            hmin: a.hmin.min(b.hmin),
            hmax: a.hmax.max(b.hmax),
            top_max: a.top_max.max(b.top_max),
            min_water_y: a.min_water_y.min(b.min_water_y),
            all_water: a.all_water && b.all_water,
            any_frozen: a.any_frozen || b.any_frozen,
            cmin: a.cmin.min(b.cmin),
            cmax: a.cmax.max(b.cmax),
            smin: a.smin.min(b.smin),
            smax: a.smax.max(b.smax),
            pmin: a.pmin.min(b.pmin),
            pmax: a.pmax.max(b.pmax),
        }
    }
}

fn rock_band(c: &SynthConfig, min_y: i32, max_y: i32, pmin: u16, pmax: u16) -> u16 {
    if max_y < c.sea_level - BASALT_DEPTH {
        MAT_BASALT
    } else if min_y >= c.sea_level - BASALT_DEPTH && max_y < c.sea_level - GRANITE_DEPTH {
        MAT_GRANITE
    } else if min_y >= c.sea_level - GRANITE_DEPTH && pmin == pmax {
        pmin
    } else {
        0
    }
}

struct Columns {
    origin: [i32; 3],
    span: usize,
    profiles: Vec<Profile>,
    tree_pool: Vec<Tree>,
    pyramid: Vec<Vec<Node>>,
}

impl Columns {
    fn new(window: &TileWindow, origin: [i32; 3], span: usize, level: i32) -> Self {
        let d = SLOPE_BASELINE as usize;
        let hspan = span + 2 * d;
        let mut heights = Vec::with_capacity(hspan * hspan);
        // 仅在 1..=hspan-1 中先缓存高度（4 B/列，L5 仅 17 MB，无 357 MB macros 缓冲）。
        for z in 0..hspan {
            for x in 0..hspan {
                let wx = origin[0] + x as i32 - d as i32;
                let wz = origin[2] + z as i32 - d as i32;
                heights.push(window.column_height(wx, wz).0);
            }
        }

        let mut profiles = Vec::with_capacity(span * span);
        for z in 0..span {
            for x in 0..span {
                let at = |ix, iz| heights[ix + hspan * iz];
                let hx = x + d;
                let hz = z + d;
                let height = at(hx, hz);
                let slope = [
                    (at(hx - d, hz) - height).abs(),
                    (at(hx + d, hz) - height).abs(),
                    (at(hx, hz - d) - height).abs(),
                    (at(hx, hz + d) - height).abs(),
                ]
                .into_iter()
                .max()
                .unwrap();
                let m = window.sample_macro(origin[0] + x as i32, origin[2] + z as i32);
                profiles.push(ground_from_macro(height, slope, m));
            }
        }

        // 紧凑两遍收集树池：每列 Profile 仅 20 B（比内嵌 [Tree; 9] 省 10× 内存），并保持 (nz, nx) 升序。
        let seed = window.config.seed as u32;
        let gx_lo = (origin[0] - TREE_RADIUS).div_euclid(TREE_GRID);
        let gx_hi = (origin[0] + span as i32 - 1 + TREE_RADIUS).div_euclid(TREE_GRID);
        let gz_lo = (origin[2] - TREE_RADIUS).div_euclid(TREE_GRID);
        let gz_hi = (origin[2] + span as i32 - 1 + TREE_RADIUS).div_euclid(TREE_GRID);

        let mut active_trees: Vec<(i32, i32, u8, i32, i32, i32, i32, i32)> = Vec::new();
        for nz in gz_lo..=gz_hi {
            for nx in gx_lo..=gx_hi {
                let hash = squirrel(nz as u32, squirrel(nx as u32, seed ^ 0x54524545));
                let cx = nx * TREE_GRID + (hash % TREE_GRID as u32) as i32;
                let cz = nz * TREE_GRID + ((hash >> 8) % TREE_GRID as u32) as i32;
                let lx0 = (cx - TREE_RADIUS - origin[0]).max(0);
                let lx1 = (cx + TREE_RADIUS - origin[0]).min(span as i32 - 1);
                let lz0 = (cz - TREE_RADIUS - origin[2]).max(0);
                let lz1 = (cz + TREE_RADIUS - origin[2]).min(span as i32 - 1);
                if lx0 > lx1 || lz0 > lz1 {
                    continue;
                }

                let (ch, cm) = window.column_height(cx, cz);
                if cm.flatten >= 0.25 || cm.forest_density <= 0.01 {
                    continue;
                }
                // 林间空地/草甸调制（140 m 波长），避免森林均匀铺满整片山坡，留出自然视野与花草空地。
                let glade = noise2(cx as f64 / 140.0, cz as f64 / 140.0, seed ^ GLADE_SALT);
                let glade_factor = smoothstep(0.28, 0.58, glade);
                let effective_density = cm.forest_density * glade_factor;
                if effective_density <= 0.01
                    || ((hash >> 20) % 1000) as f64 >= effective_density * 920.0
                {
                    continue;
                }
                let center = if cx >= origin[0]
                    && cx < origin[0] + span as i32
                    && cz >= origin[2]
                    && cz < origin[2] + span as i32
                {
                    profiles[(cx - origin[0]) as usize + span * (cz - origin[2]) as usize]
                } else {
                    let sd = SLOPE_BASELINE;
                    let cs = [(-sd, 0), (sd, 0), (0, -sd), (0, sd)]
                        .iter()
                        .map(|&(dx, dz)| (window.column_height(cx + dx, cz + dz).0 - ch).abs())
                        .max()
                        .unwrap();
                    ground_from_macro(ch, cs, cm)
                };
                if center.has_water()
                    || center.flattened()
                    || (center.cover != MAT_GRASS && center.cover != MAT_MOSS)
                {
                    continue;
                }
                let species = tree_species_for(cm.biome, cm.temperature_c, hash >> 16);
                for lz in lz0..=lz1 {
                    for lx in lx0..=lx1 {
                        let p = &mut profiles[lx as usize + span * lz as usize];
                        if (p.tree_count as usize) < TREE_MAX {
                            p.tree_count += 1;
                        }
                    }
                }
                active_trees.push((cx, cz, species, center.height, lx0, lx1, lz0, lz1));
            }
        }

        let mut total_tree_refs: usize = 0;
        for p in &mut profiles {
            p.tree_start = total_tree_refs as u32;
            total_tree_refs += p.tree_count as usize;
            p.tree_count = 0;
        }
        let mut tree_pool = vec![Tree::default(); total_tree_refs];
        for (cx, cz, species, base, lx0, lx1, lz0, lz1) in active_trees {
            for lz in lz0..=lz1 {
                for lx in lx0..=lx1 {
                    let p = &mut profiles[lx as usize + span * lz as usize];
                    if (p.tree_count as usize) < TREE_MAX {
                        let slot = p.tree_start as usize + p.tree_count as usize;
                        tree_pool[slot] = Tree {
                            species,
                            dx: (origin[0] + lx - cx) as i8,
                            dz: (origin[2] + lz - cz) as i8,
                            base,
                        };
                        p.tree_count += 1;
                    }
                }
            }
        }

        let mut pyramid = Vec::with_capacity(level as usize + 1);
        pyramid.push(profiles.iter().copied().map(Node::from).collect::<Vec<_>>());
        for _ in 1..=level {
            let previous = pyramid.last().unwrap();
            let width = (previous.len() as f64).sqrt() as usize;
            let next_width = width / 2;
            let mut next = Vec::with_capacity(next_width * next_width);
            for z in 0..next_width {
                for x in 0..next_width {
                    let a = Node::combine(
                        previous[2 * x + width * (2 * z)],
                        previous[2 * x + 1 + width * (2 * z)],
                    );
                    let b = Node::combine(
                        previous[2 * x + width * (2 * z + 1)],
                        previous[2 * x + 1 + width * (2 * z + 1)],
                    );
                    next.push(Node::combine(a, b));
                }
            }
            pyramid.push(next);
        }

        Self {
            origin,
            span,
            profiles,
            tree_pool,
            pyramid,
        }
    }

    #[inline]
    fn profile(&self, x: i32, z: i32) -> Profile {
        self.profiles[(x - self.origin[0]) as usize + self.span * (z - self.origin[2]) as usize]
    }

    #[inline]
    fn trees_of(&self, p: Profile) -> &[Tree] {
        let start = p.tree_start as usize;
        &self.tree_pool[start..start + p.tree_count as usize]
    }

    fn node(&self, level: i32, cell: [i32; 3]) -> Node {
        let scale = 1 << level;
        let width = self.span >> level;
        let x = ((cell[0] * scale - self.origin[0]) >> level) as usize;
        let z = ((cell[2] * scale - self.origin[2]) >> level) as usize;
        self.pyramid[level as usize][x + width * z]
    }
}

struct Evaluator<'a> {
    config: &'a SynthConfig,
    columns: &'a Columns,
}

impl<'a> Evaluator<'a> {
    fn evaluate(&self, level: i32, cell: [i32; 3], mut free: [bool; 2]) -> Value {
        let scale = 1 << level;
        let min = cell.map(|v| v * scale);
        let max = min.map(|v| v + scale - 1);
        let node = self.columns.node(level, cell);

        if min[1] >= node.top_max {
            return Value::uniform(MAT_AIR);
        }
        if max[1] < node.hmin - deep(self.config) {
            let rock = rock_band(self.config, min[1], max[1], node.pmin, node.pmax);
            if rock != 0 {
                return Value::uniform(rock);
            }
        }
        if node.all_water && min[1] >= node.hmax && max[1] < node.min_water_y - if node.any_frozen { 1 } else { 0 } {
            return Value::uniform(MAT_WATER);
        }
        if level == 0 {
            let prof = self.columns.profile(cell[0], cell[2]);
            return Value::uniform(classify_cell(
                cell,
                prof,
                self.columns.trees_of(prof),
                self.config,
                free,
            ));
        }

        let dmin = node.hmin as i64 - max[1] as i64;
        let dmax = node.hmax as i64 - min[1] as i64;
        if !free[0] {
            free[0] = max[1] < CAVE_MIN_Y
                || dmax <= CAVE_COVER as i64
                || dmin > self.config.cave_max_depth as i64
                || upper_bound(&CAVE, min, max, (self.config.seed as u32) ^ CAVE_SALT)
                    <= CAVE_THRESHOLD;
        }
        if !free[1] {
            free[1] = dmax <= self.config.soil_depth as i64
                || dmin > self.config.cave_max_depth as i64
                || upper_bound(&VEIN, min, max, (self.config.seed as u32) ^ VEIN_SALT)
                    <= VEIN_THRESHOLD;
        }
        if free[0] && max[1] < node.hmin {
            if dmin > self.config.soil_depth as i64 {
                if free[1] {
                    let rock = rock_band(self.config, min[1], max[1], node.pmin, node.pmax);
                    if rock != 0 {
                        return Value::uniform(rock);
                    }
                }
            } else if dmax <= 1 {
                if node.cmin == node.cmax {
                    return Value::uniform(node.cmin);
                }
            } else if dmin > 1 && dmax <= self.config.soil_depth as i64 && node.smin == node.smax {
                return Value::uniform(node.smin);
            }
        }

        let mut children = [Value::uniform(0); 8];
        for (index, slot) in children.iter_mut().enumerate() {
            let child = [
                cell[0] * 2 + (index & 1) as i32,
                cell[1] * 2 + ((index >> 1) & 1) as i32,
                cell[2] * 2 + ((index >> 2) & 1) as i32,
            ];
            *slot = self.evaluate(level - 1, child, free);
        }
        skin::reduce(&children, level)
    }
}

/// 生成任意层（L0..L5）的 66³ VXR4 raw body。
pub fn generate_body(level: i32, coord: [i32; 3], window: &TileWindow) -> Vec<u8> {
    let scale = 1 << level;
    let origin = [
        coord[0] * OWNED - 1,
        coord[1] * OWNED - 1,
        coord[2] * OWNED - 1,
    ];
    let canonical = [origin[0] * scale, origin[1] * scale, origin[2] * scale];
    let columns = Columns::new(window, canonical, EXTENT << level, level);
    let evaluator = Evaluator {
        config: &window.config,
        columns: &columns,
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
                let value = evaluator.evaluate(level, cell, [false; 2]);
                if !value.skins.trivial(value.material) {
                    records.push((cells.len(), value.skins));
                }
                cells.push(value.material);
            }
        }
    }
    skin::encode(&cells, &records, level)
}

/// 严格保守的列折叠边界 `[hmin, top_max, pmin, pmax]`：
/// 直接按图集采样点 + 微起伏保守裕量计算，双线性插值凸包性质保证不漏任何地表/水体/树冠。
pub fn column_bounds(level: i32, coord: [i32; 2], window: &TileWindow) -> [i32; 4] {
    let scale = 1 << level;
    let x0 = (coord[0] * OWNED - 1) * scale;
    let z0 = (coord[1] * OWNED - 1) * scale;
    let span = (EXTENT << level) as i32;
    let x1 = x0 + span - 1;
    let z1 = z0 + span - 1;
    let step = window.config.grid_step_m.max(1);
    let margin = window.config.micro_margin();

    // 采样起点对齐到 grid_step_m 之外一格，覆盖双线性插值的全部四个角点。
    let sx0 = (x0.div_euclid(step) - 1) * step;
    let sz0 = (z0.div_euclid(step) - 1) * step;
    let sx1 = (x1.div_euclid(step) + 1) * step;
    let sz1 = (z1.div_euclid(step) + 1) * step;

    let mut hmin = i32::MAX;
    let mut top_max = i32::MIN;
    let mut pmin = i32::MAX;
    let mut pmax = i32::MIN;

    let mut z = sz0;
    while z <= sz1 {
        let mut x = sx0;
        while x <= sx1 {
            let m = window.sample_macro(x, z);
            let (hill_amp, ridge_amp) =
                relief_amplitudes(m.height_m, window.config.sea_level, window.config.micro_relief_m);
            let meso_pad = (hill_amp + 0.65 * ridge_amp).ceil() as i32;
            let total_pad = margin + meso_pad;
            let h_lo = m.height_m.floor() as i32 - total_pad;
            let h_hi = m.height_m.ceil() as i32 + total_pad;
            let water_hi = match m.water_m {
                Some(w) => w.ceil() as i32 + 1,
                None => i32::MIN,
            };
            hmin = hmin.min(h_lo);
            top_max = top_max.max(h_hi + TREE_CLEAR).max(water_hi);
            // 沙漠生物群落会将岩带覆写为 sandstone(9)，纳入保守岩带区间。
            let prov = if m.biome == 6 {
                MAT_SANDSTONE as i32
            } else {
                m.rock_province as i32
            };
            pmin = pmin.min(prov);
            pmax = pmax.max(prov);
            x += step;
        }
        z += step;
    }

    if hmin == i32::MAX {
        return [
            window.config.sea_level - 16,
            window.config.sea_level + TREE_CLEAR,
            MAT_BASALT as i32,
            MAT_BASALT as i32,
        ];
    }
    [hmin, top_max, pmin, pmax]
}

fn region_y_span(level: i32, ry: i32) -> (i32, i32) {
    let scale = 1 << level;
    let min_y = (ry * OWNED - 1) * scale;
    (min_y, min_y + (EXTENT as i32) * scale - 1)
}

/// 严格保守分类：`Some(material)` 保证整块 66³ region 与 `uniform_body(level, material)` 逐字节相同。
pub fn classify_region(level: i32, ry: i32, bounds: [i32; 4], config: &SynthConfig) -> Option<u16> {
    let (min_y, max_y) = region_y_span(level, ry);
    let [hmin, top_max, pmin, pmax] = bounds;
    if min_y >= top_max {
        return Some(MAT_AIR);
    }
    if max_y < hmin - deep(config) {
        let rock = rock_band(config, min_y, max_y, pmin as u16, pmax as u16);
        if rock != 0 {
            return Some(rock);
        }
    }
    None
}

/// 该列所有不能证明均匀的 `ry`（升序）。
pub fn mixed_rows(level: i32, bounds: [i32; 4], config: &SynthConfig) -> Vec<i32> {
    let scale = 1 << level;
    let ry_of = |y: i32| y.div_euclid(scale).div_euclid(OWNED);
    let lowest = (bounds[0] - deep(config)).min(config.sea_level - BASALT_DEPTH);
    let lo = ry_of(lowest) - 2;
    let hi = ry_of(bounds[1]) + 2;
    (lo..=hi)
        .filter(|&ry| classify_region(level, ry, bounds, config).is_none())
        .collect()
}

/// 全均匀材质 VXR4 raw body。
pub fn uniform_body(level: i32, material: u16) -> Vec<u8> {
    skin::encode(&vec![material; EXTENT.pow(3)], &[], level)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_tile(
        tx: i32,
        tz: i32,
        cfg: &SynthConfig,
        f: impl Fn(i32, i32) -> (f64, Option<f64>, u8, u8, u8, u8, i8, u8),
    ) -> Vec<u8> {
        let side = cfg.samples_per_side();
        let n = side * side;
        let mut out = vec![0u8; n * 10];
        for gz in 0..side {
            for gx in 0..side {
                let wx = tx * cfg.tile_size_m + (gx as i32) * cfg.grid_step_m;
                let wz = tz * cfg.tile_size_m + (gz as i32) * cfg.grid_step_m;
                let (h, w, biome, rock, forest, moist, temp, flags) = f(wx, wz);
                let idx = gz * side + gx;
                let hq = (h * 16.0).round() as i16;
                let wq = match w {
                    Some(v) => (v * 16.0).round() as i16,
                    None => NO_WATER_Q4,
                };
                out[idx * 2..idx * 2 + 2].copy_from_slice(&hq.to_le_bytes());
                out[n * 2 + idx * 2..n * 2 + idx * 2 + 2].copy_from_slice(&wq.to_le_bytes());
                out[n * 4 + idx] = biome;
                out[n * 5 + idx] = rock;
                out[n * 6 + idx] = forest;
                out[n * 7 + idx] = moist;
                out[n * 8 + idx] = temp as u8;
                out[n * 9 + idx] = flags;
            }
        }
        out
    }

    #[test]
    fn flatten_zone_suppresses_micro_relief_and_trees_and_crosses_negative_tile_seam() {
        let cfg = SynthConfig {
            tile_size_m: 128,
            grid_step_m: 8,
            micro_relief_m: 2.0,
            ..Default::default()
        };
        let gen = |wx: i32, wz: i32| {
            // 负坐标与正坐标连续斜坡，y = 70 + 0.05 * wx；x in [-16, 16] 压平为城路。
            let h = if (-16..=16).contains(&wx) && (-16..=16).contains(&wz) {
                72.0
            } else {
                70.0 + (wx as f64) * 0.05
            };
            let flags = if (-16..=16).contains(&wx) && (-16..=16).contains(&wz) {
                FLAG_FLATTEN
            } else {
                0
            };
            (h, None, 2, 10, 220, 128, 15, flags)
        };
        let t_mm = build_tile(-1, -1, &cfg, gen);
        let t_pm = build_tile(0, -1, &cfg, gen);
        let t_mp = build_tile(-1, 0, &cfg, gen);
        let t_pp = build_tile(0, 0, &cfg, gen);
        let side = cfg.samples_per_side();
        let window = TileWindow::new(
            vec![
                AtlasTileRef { tx: -1, tz: -1, data: &t_mm, side },
                AtlasTileRef { tx: 0, tz: -1, data: &t_pm, side },
                AtlasTileRef { tx: -1, tz: 0, data: &t_mp, side },
                AtlasTileRef { tx: 0, tz: 0, data: &t_pp, side },
            ],
            cfg,
        );

        // 压平区内高度精确为 72 且无树、无微起伏。
        for z in -8..=8 {
            for x in -8..=8 {
                let (h, m) = window.column_height(x, z);
                assert_eq!(h, 72, "flattened cell ({x},{z}) deviated from 72");
                let (prof, _trees) = profile_at(&window, x, z, h, 0, m);
                assert_eq!(prof.tree_count, 0, "no tree in flattened zone at ({x},{z})");
            }
        }

        // 跨 (0, 0) 瓦片接缝平滑无断崖。
        let (h_neg, _) = window.column_height(-1, 40);
        let (h_pos, _) = window.column_height(0, 40);
        assert!((h_neg - h_pos).abs() <= 2, "seam jump too large: {h_neg} vs {h_pos}");
    }

    #[test]
    fn water_and_ice_and_uniform_classification_match_generate_body() {
        let cfg = SynthConfig {
            tile_size_m: 128,
            grid_step_m: 8,
            micro_relief_m: 1.5,
            ..Default::default()
        };
        let t0 = build_tile(0, 0, &cfg, |_wx, _wz| {
            // 河/湖床高 56m，水面 64m，低温 -5C -> 表层结冰(20)，水下水(21)。
            (56.0, Some(64.0), 5, 11, 0, 200, -5, FLAG_LAKE)
        });
        let side = cfg.samples_per_side();
        let window = TileWindow::new(
            vec![AtlasTileRef { tx: 0, tz: 0, data: &t0, side }],
            cfg,
        );

        let (h, m) = window.column_height(32, 32);
        let (prof, trees) = profile_at(&window, 32, 32, h, 0, m);
        assert_eq!(classify_cell([32, 63, 32], prof, &trees, &cfg, [false; 2]), MAT_ICE);
        assert_eq!(classify_cell([32, 60, 32], prof, &trees, &cfg, [false; 2]), MAT_WATER);
        assert_eq!(classify_cell([32, 64, 32], prof, &trees, &cfg, [false; 2]), MAT_AIR);

        // 严格保守边界分类：被判为 {:uniform, m} 的块与 generate_body 逐字节相等。
        let bounds = column_bounds(0, [0, 0], &window);
        assert_eq!(classify_region(0, 3, bounds, &cfg), Some(MAT_AIR));
        assert_eq!(
            generate_body(0, [0, 3, 0], &window),
            uniform_body(0, MAT_AIR)
        );
        assert_eq!(classify_region(0, -10, bounds, &cfg), Some(MAT_BASALT));
        assert_eq!(
            generate_body(0, [0, -10, 0], &window),
            uniform_body(0, MAT_BASALT)
        );
    }

    #[test]
    fn highland_meso_relief_amplifies_and_respects_bounds_and_valley_mask() {
        let cfg = SynthConfig {
            tile_size_m: 128,
            grid_step_m: 8,
            micro_relief_m: 2.0,
            ..Default::default()
        };
        let t0 = build_tile(0, 0, &cfg, |wx, _wz| {
            // x < 32 为河谷过渡带（FLAG_VALLEY），其余为 320m 高原山坡
            let flags = if wx < 32 { FLAG_VALLEY } else { 0 };
            (320.0, None, 7, 12, 180, 150, 8, flags)
        });
        let side = cfg.samples_per_side();
        let window = TileWindow::new(
            vec![AtlasTileRef { tx: 0, tz: 0, data: &t0, side }],
            cfg,
        );
        let bounds = column_bounds(0, [0, 0], &window);
        let mut min_high = i32::MAX;
        let mut max_high = i32::MIN;
        for z in 0..64 {
            for x in 0..64 {
                let (h, m) = window.column_height(x, z);
                assert!(
                    h >= bounds[0] && h < bounds[1],
                    "height {h} outside conservative bounds [{}, {}) at ({x},{z})",
                    bounds[0],
                    bounds[1]
                );
                if m.valley_damp >= 0.99 {
                    assert!((h - 320).abs() <= 3, "valley should suppress meso relief: {h}");
                } else if m.valley_damp <= 0.01 {
                    min_high = min_high.min(h);
                    max_high = max_high.max(h);
                }
            }
        }
        assert!(
            max_high - min_high >= 10,
            "highland should exhibit real meso-scale relief, got span {}",
            max_high - min_high
        );
    }
}
