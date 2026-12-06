//! 全局系统功能：窗口快照的纯投影与线字节编码 DirtyCpu NIF（不持有世界状态、不改变内容身份）。
//!
//! 职责严格正交，只做两件热路径纯计算：
//! 1. `encode_epoch_chunks/1`：直接消费按 16³ chunk 紧凑存储的 `EpochChunk.data`（10 B/条），
//!    排序并编码为与 `PlayerWire.property_batch` 逐字节一致的大端 20 B/条线字节，避免在 BEAM 堆展平 200 万键 Map。
//! 2. `project_region_body/6`：直接消费解压后的 L0 region body（v4..v13），跳过表皮/实例/附件/冠层，
//!    将 64 个 chunk 投影为 `16³` 或 `128³` 增强 u8 碰撞占用，输出与 `VoxelRegion.CollisionSource` 逐字节一致。

use rustler::{Binary, Env, Error, NifResult, OwnedBinary};

const EDGE: i32 = 16;
const MICRO: usize = 8;
const REGION_EXTENT: usize = 66;
const REGION_CELLS: usize = REGION_EXTENT * REGION_EXTENT * REGION_EXTENT;
const REGION_INTERIOR: usize = 64;
const CHUNKS_PER_AXIS: usize = 4;
const CHUNK_COUNT: usize = CHUNKS_PER_AXIS * CHUNKS_PER_AXIS * CHUNKS_PER_AXIS;
const MACRO_CHUNK_LEN: usize = 16 * 16 * 16;
const MICRO_CHUNK_LEN: usize = 128 * 128 * 128;
const EPOCH_RECORD_BYTES: usize = 10;
const EPOCH_WIRE_BYTES: usize = 20;
const WATER_CELL_FLAG: u8 = 0x80;

fn to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> NifResult<Binary<'a>> {
    let mut out = OwnedBinary::new(bytes.len())
        .ok_or_else(|| Error::Term(Box::new("allocation_failed")))?;
    out.as_mut_slice().copy_from_slice(bytes);
    Ok(out.release(env))
}

#[inline]
fn read_u32_le(buf: &[u8], off: &mut usize) -> Result<u32, Error> {
    if *off + 4 > buf.len() {
        return Err(Error::BadArg);
    }
    let v = u32::from_le_bytes([buf[*off], buf[*off + 1], buf[*off + 2], buf[*off + 3]]);
    *off += 4;
    Ok(v)
}

#[inline]
fn skip(buf: &[u8], off: &mut usize, n: usize) -> Result<(), Error> {
    let end = off.checked_add(n).ok_or(Error::BadArg)?;
    if end > buf.len() {
        return Err(Error::BadArg);
    }
    *off = end;
    Ok(())
}

/// 纯函数实现：将若干 `{cx, cy, cz, packed_10b}` 编码为按 `(x, y, z)` 升序排列的大端 20 B/条线字节。
fn encode_epoch_chunks_impl(chunks: &[(i32, i32, i32, &[u8])]) -> Result<(usize, Vec<u8>), Error> {
    let mut total = 0usize;
    for &(_, _, _, data) in chunks {
        if data.len() % EPOCH_RECORD_BYTES != 0 {
            return Err(Error::BadArg);
        }
        total += data.len() / EPOCH_RECORD_BYTES;
    }

    let mut rows: Vec<(i32, i32, i32, u64)> = Vec::with_capacity(total);
    for &(cx, cy, cz, data) in chunks {
        let ox = cx.checked_mul(EDGE).ok_or(Error::BadArg)?;
        let oy = cy.checked_mul(EDGE).ok_or(Error::BadArg)?;
        let oz = cz.checked_mul(EDGE).ok_or(Error::BadArg)?;
        for rec in data.chunks_exact(EPOCH_RECORD_BYTES) {
            let local = u16::from_le_bytes([rec[0], rec[1]]) as i32;
            if local >= 4096 {
                return Err(Error::BadArg);
            }
            let epoch = u64::from_le_bytes([
                rec[2], rec[3], rec[4], rec[5], rec[6], rec[7], rec[8], rec[9],
            ]);
            let x = ox + (local & 15);
            let y = oy + ((local >> 4) & 15);
            let z = oz + (local >> 8);
            rows.push((x, y, z, epoch));
        }
    }

    rows.sort_unstable_by_key(|&(x, y, z, _)| (x, y, z));

    let mut out = Vec::with_capacity(rows.len() * EPOCH_WIRE_BYTES);
    for (x, y, z, epoch) in rows {
        out.extend_from_slice(&x.to_be_bytes());
        out.extend_from_slice(&y.to_be_bytes());
        out.extend_from_slice(&z.to_be_bytes());
        out.extend_from_slice(&epoch.to_be_bytes());
    }
    Ok((total, out))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_epoch_chunks<'a>(
    env: Env<'a>,
    chunks: Vec<(i32, i32, i32, Binary<'a>)>,
) -> NifResult<(usize, Binary<'a>)> {
    let slices: Vec<(i32, i32, i32, &[u8])> = chunks
        .iter()
        .map(|(cx, cy, cz, b)| (*cx, *cy, *cz, b.as_slice()))
        .collect();
    let (count, bytes) = encode_epoch_chunks_impl(&slices)?;
    Ok((count, to_binary(env, &bytes)?))
}

/// 跳过 L0 region body 的地形段，返回 `(cells_slice, tail_slice)`。
fn split_terrain_sections(raw: &[u8]) -> Result<(&[u8], &[u8]), Error> {
    let mut off = 0usize;
    let n = read_u32_le(raw, &mut off)? as usize;
    if n != REGION_CELLS {
        return Err(Error::BadArg);
    }
    let cells_start = off;
    skip(raw, &mut off, n * 2)?;
    let cells = &raw[cells_start..off];

    // Extent (3 * u32) + MapExtent (u32)
    skip(raw, &mut off, 16)?;
    // RowStart: u32 count + count * 4
    let row_cnt = read_u32_le(raw, &mut off)? as usize;
    skip(raw, &mut off, row_cnt * 4)?;
    // ColX: u32 count + count * 2
    let col_cnt = read_u32_le(raw, &mut off)? as usize;
    skip(raw, &mut off, col_cnt * 2)?;
    // RecordCount + 6*faces + 2*masks
    let rec_cnt = read_u32_le(raw, &mut off)? as usize;
    skip(raw, &mut off, rec_cnt * 8)?;
    // FaceMapIndex: u32 count + count * 2
    let fmi_cnt = read_u32_le(raw, &mut off)? as usize;
    skip(raw, &mut off, fmi_cnt * 2)?;
    // Maps: u32 count + count
    let maps_cnt = read_u32_le(raw, &mut off)? as usize;
    skip(raw, &mut off, maps_cnt)?;

    Ok((cells, &raw[off..]))
}

struct ChunkDetail<'a> {
    /// `(local_macro_idx_in_chunk, slots_raw_bytes_16b_each)`
    refined: Vec<(usize, &'a [u8])>,
    /// `(local_macro_idx_in_chunk, layers, micro_code)` 用于非水体的有限数量相态/散体宏格
    phase_slots: Vec<(usize, usize, u8)>,
    /// `(local_macro_idx_in_chunk, water_code)` 用于非满水的水体宏格
    water_overrides: Vec<(usize, u8)>,
}

impl<'a> ChunkDetail<'a> {
    fn new() -> Self {
        Self {
            refined: Vec::new(),
            phase_slots: Vec::new(),
            water_overrides: Vec::new(),
        }
    }

    #[inline]
    fn needs_micro(&self) -> bool {
        !self.refined.is_empty() || !self.phase_slots.is_empty()
    }
}

#[inline]
fn water_cell_code(quantity: u64, capacity: u64) -> u8 {
    let layers = (quantity * (MICRO as u64) + capacity - 1) / capacity;
    let clamped = layers.clamp(1, 8) as u8;
    WATER_CELL_FLAG | clamped
}

#[inline]
fn cell_material(cells: &[u8], index: usize) -> u16 {
    let off = index * 2;
    u16::from_le_bytes([cells[off], cells[off + 1]])
}

/// 纯函数实现：将解压后的 L0 region body 直接投影为 64 个 `{dx, dy, dz, n, cells}`。
fn project_region_body_impl(
    version: u32,
    raw: &[u8],
    macro_lut: &[u8],
    micro_lut: &[u8],
    water_id: u16,
    water_micro_code: u8,
    capacity: u64,
) -> Result<Vec<(u8, u8, u8, u16, Vec<u8>)>, Error> {
    let (cells, mut tail) = split_terrain_sections(raw)?;
    let mut ver = version;

    // VXR13 冠层包装：解出底层 base 版本与 base_tail，跳过冠层尾部（碰撞不依赖冠层表现）。
    if ver == 13 {
        let mut toff = 0usize;
        let base = read_u32_le(tail, &mut toff)?;
        let size = read_u32_le(tail, &mut toff)? as usize;
        if toff + size > tail.len() {
            return Err(Error::BadArg);
        }
        ver = base;
        tail = &tail[toff..toff + size];
    }

    let mut details: Vec<ChunkDetail<'_>> = (0..CHUNK_COUNT).map(|_| ChunkDetail::new()).collect();
    let plane = REGION_EXTENT * REGION_EXTENT;
    let water_full_code = WATER_CELL_FLAG | 8;

    // 按版本解析 refined 与 liquid_units（跳过 instances 与 attachments）。
    if matches!(ver, 5 | 7 | 8 | 9 | 10 | 11 | 12) && !tail.is_empty() {
        let mut toff = 0usize;
        let refined_count = read_u32_le(tail, &mut toff)? as usize;
        for _ in 0..refined_count {
            let cell_index = read_u32_le(tail, &mut toff)? as usize;
            let slot_count = read_u32_le(tail, &mut toff)? as usize;
            let slots_start = toff;
            skip(tail, &mut toff, slot_count * 16)?;
            if slot_count == 0 || cell_index >= REGION_CELLS {
                continue;
            }
            let lz = cell_index / plane;
            let rem_xy = cell_index % plane;
            let ly = rem_xy / REGION_EXTENT;
            let lx = rem_xy % REGION_EXTENT;
            if lx >= 1
                && lx <= REGION_INTERIOR
                && ly >= 1
                && ly <= REGION_INTERIOR
                && lz >= 1
                && lz <= REGION_INTERIOR
            {
                let ix = lx - 1;
                let iy = ly - 1;
                let iz = lz - 1;
                let cidx = (ix / 16) * 16 + (iy / 16) * 4 + (iz / 16);
                let mx = ix % 16;
                let my = iy % 16;
                let mz = iz % 16;
                let local_macro = mx + 16 * (my + 16 * mz);
                details[cidx]
                    .refined
                    .push((local_macro, &tail[slots_start..toff]));
            }
        }

        // 仅 v9..v12 携带 liquid_units；跳过 instances（v7+ 每条 85 B）和 attachments（每条 36 B）。
        if matches!(ver, 9 | 10 | 11 | 12) {
            let inst_count = read_u32_le(tail, &mut toff)? as usize;
            skip(tail, &mut toff, inst_count * 85)?;
            let att_count = read_u32_le(tail, &mut toff)? as usize;
            skip(tail, &mut toff, att_count * 36)?;
            let liq_count = read_u32_le(tail, &mut toff)? as usize;
            for _ in 0..liq_count {
                let cell_index = read_u32_le(tail, &mut toff)? as usize;
                let quantity = read_u32_le(tail, &mut toff)? as u64;
                if cell_index >= REGION_CELLS {
                    continue;
                }
                let lz = cell_index / plane;
                let rem_xy = cell_index % plane;
                let ly = rem_xy / REGION_EXTENT;
                let lx = rem_xy % REGION_EXTENT;
                if lx >= 1
                    && lx <= REGION_INTERIOR
                    && ly >= 1
                    && ly <= REGION_INTERIOR
                    && lz >= 1
                    && lz <= REGION_INTERIOR
                {
                    let mat = cell_material(cells, cell_index);
                    let ix = lx - 1;
                    let iy = ly - 1;
                    let iz = lz - 1;
                    let cidx = (ix / 16) * 16 + (iy / 16) * 4 + (iz / 16);
                    let mx = ix % 16;
                    let my = iy % 16;
                    let mz = iz % 16;
                    let local_macro = mx + 16 * (my + 16 * mz);

                    if mat == water_id && capacity > 0 {
                        let code = water_cell_code(quantity, capacity);
                        if code != water_full_code {
                            details[cidx].water_overrides.push((local_macro, code));
                        }
                    } else if mat != 0 && mat != water_id && capacity > 0 && quantity < capacity {
                        let layers = ((quantity * (MICRO as u64) + capacity - 1) / capacity) as usize;
                        let mc = *micro_lut.get(mat as usize).ok_or(Error::BadArg)?;
                        details[cidx].phase_slots.push((local_macro, layers, mc));
                    }
                }
            }
        }
    }

    let mut results = Vec::with_capacity(CHUNK_COUNT);
    for dx in 0..CHUNKS_PER_AXIS {
        for dy in 0..CHUNKS_PER_AXIS {
            for dz in 0..CHUNKS_PER_AXIS {
                let cidx = dx * 16 + dy * 4 + dz;
                let detail = &details[cidx];

                // 1. 构建 16³ 宏格底图（x 最快）
                let mut blocks = vec![0u8; MACRO_CHUNK_LEN];
                let base_lx = 1 + dx * 16;
                let base_ly = 1 + dy * 16;
                let base_lz = 1 + dz * 16;

                let mut dst = 0usize;
                for z in 0..16usize {
                    let z_off = (base_lz + z) * plane;
                    for y in 0..16usize {
                        let row_cell = z_off + (base_ly + y) * REGION_EXTENT + base_lx;
                        let byte_start = row_cell * 2;
                        for x in 0..16usize {
                            let off = byte_start + x * 2;
                            let mat = u16::from_le_bytes([cells[off], cells[off + 1]]) as usize;
                            blocks[dst] = *macro_lut.get(mat).ok_or(Error::BadArg)?;
                            dst += 1;
                        }
                    }
                }

                // 2. 叠加水体 8 层覆写
                for &(local_macro, code) in &detail.water_overrides {
                    blocks[local_macro] = code;
                }

                // 3. 无细化且无相态微格：直接输出 16³（4 KB）
                if !detail.needs_micro() {
                    results.push((dx as u8, dy as u8, dz as u8, 16u16, blocks));
                    continue;
                }

                // 4. 展开为 128³（2 MB），按与 CollisionSource.occupancy_cells 完全相同的规则展开并覆写
                let mut micro = vec![0u8; MICRO_CHUNK_LEN];
                for mz in 0..16usize {
                    for my in 0..16usize {
                        let macro_row = 16 * (my + 16 * mz);
                        let mut has_water = false;
                        for mx in 0..16usize {
                            if blocks[macro_row + mx] >= 128 {
                                has_water = true;
                                break;
                            }
                        }

                        if !has_water {
                            // 构建一条 128 字节 x 行，复制 8 个 dy 与 8 个 dz
                            let mut xrow = [0u8; 128];
                            for mx in 0..16usize {
                                let code = blocks[macro_row + mx];
                                xrow[mx * 8..(mx + 1) * 8].fill(code);
                            }
                            for dz_m in 0..8usize {
                                let z_base = (mz * 8 + dz_m) * (128 * 128);
                                for dy_m in 0..8usize {
                                    let row_off = z_base + (my * 8 + dy_m) * 128;
                                    micro[row_off..row_off + 128].copy_from_slice(&xrow);
                                }
                            }
                        } else {
                            // 含水行：按 dy_m 区分水面上下层
                            let mut slab = [0u8; 8 * 128];
                            for dy_m in 0..8usize {
                                let y_off = dy_m * 128;
                                for mx in 0..16usize {
                                    let code = blocks[macro_row + mx];
                                    let b = if code >= 128 {
                                        if dy_m < (code & 0x7F) as usize {
                                            water_micro_code
                                        } else {
                                            0
                                        }
                                    } else {
                                        code
                                    };
                                    slab[y_off + mx * 8..y_off + (mx + 1) * 8].fill(b);
                                }
                            }
                            for dz_m in 0..8usize {
                                let dst_off = ((mz * 8 + dz_m) * 128 + my * 8) * 128;
                                micro[dst_off..dst_off + 8 * 128].copy_from_slice(&slab);
                            }
                        }
                    }
                }

                // 5. 先写 phase_slots（非水体有限数量宏格向上取整层），再写显式 refined 槽覆盖
                for &(local_macro, layers, mc) in &detail.phase_slots {
                    let mx = local_macro & 15;
                    let my = (local_macro >> 4) & 15;
                    let mz = local_macro >> 8;
                    for sz in 0..8usize {
                        let z_base = (mz * 8 + sz) * (128 * 128);
                        for sy in 0..8usize {
                            let val = if sy < layers { mc } else { 0 };
                            let off = z_base + (my * 8 + sy) * 128 + mx * 8;
                            micro[off..off + 8].fill(val);
                        }
                    }
                }

                for &(local_macro, slots_bytes) in &detail.refined {
                    let mx = local_macro & 15;
                    let my = (local_macro >> 4) & 15;
                    let mz = local_macro >> 8;
                    for rec in slots_bytes.chunks_exact(16) {
                        let slot = u16::from_le_bytes([rec[0], rec[1]]) as usize;
                        let mat = u16::from_le_bytes([rec[2], rec[3]]) as usize;
                        if slot >= 512 {
                            return Err(Error::BadArg);
                        }
                        let sx = slot & 7;
                        let sy = (slot >> 3) & 7;
                        let sz = slot >> 6;
                        let x = mx * 8 + sx;
                        let y = my * 8 + sy;
                        let z = mz * 8 + sz;
                        let code = *micro_lut.get(mat).ok_or(Error::BadArg)?;
                        micro[x + 128 * (y + 128 * z)] = code;
                    }
                }

                results.push((dx as u8, dy as u8, dz as u8, 128u16, micro));
            }
        }
    }

    Ok(results)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn project_region_body<'a>(
    env: Env<'a>,
    version: u32,
    raw: Binary<'a>,
    macro_lut: Binary<'a>,
    micro_lut: Binary<'a>,
    water_id: u16,
    water_micro_code: u8,
    capacity: u64,
) -> NifResult<Vec<(u8, u8, u8, u16, Binary<'a>)>> {
    let chunks = project_region_body_impl(
        version,
        raw.as_slice(),
        macro_lut.as_slice(),
        micro_lut.as_slice(),
        water_id,
        water_micro_code,
        capacity,
    )?;
    let mut out = Vec::with_capacity(chunks.len());
    for (dx, dy, dz, n, bytes) in chunks {
        out.push((dx, dy, dz, n, to_binary(env, &bytes)?));
    }
    Ok(out)
}

rustler::init!("Elixir.VoxelRegion.ProjectionNative");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_epoch_chunks_sorts_by_global_xyz_and_encodes_big_endian() {
        let mut c1 = Vec::new();
        // chunk (-1, 0, 0), local 0 -> (-16, 0, 0), epoch 42
        c1.extend_from_slice(&0u16.to_le_bytes());
        c1.extend_from_slice(&42u64.to_le_bytes());
        // chunk (-1, 0, 0), local 17 (x=1,y=1,z=0) -> (-15, 1, 0), epoch 7
        c1.extend_from_slice(&17u16.to_le_bytes());
        c1.extend_from_slice(&7u64.to_le_bytes());

        let mut c2 = Vec::new();
        // chunk (-2, 0, 0), local 4095 (x=15,y=15,z=15) -> (-17, 15, 15), epoch u64::MAX
        c2.extend_from_slice(&4095u16.to_le_bytes());
        c2.extend_from_slice(&u64::MAX.to_le_bytes());

        let (count, bin) =
            encode_epoch_chunks_impl(&[(-1, 0, 0, &c1), (-2, 0, 0, &c2)]).unwrap();
        assert_eq!(count, 3);
        assert_eq!(bin.len(), 60);

        let decode = |i: usize| {
            let s = &bin[i * 20..(i + 1) * 20];
            (
                i32::from_be_bytes(s[0..4].try_into().unwrap()),
                i32::from_be_bytes(s[4..8].try_into().unwrap()),
                i32::from_be_bytes(s[8..12].try_into().unwrap()),
                u64::from_be_bytes(s[12..20].try_into().unwrap()),
            )
        };
        assert_eq!(decode(0), (-17, 15, 15, u64::MAX));
        assert_eq!(decode(1), (-16, 0, 0, 42));
        assert_eq!(decode(2), (-15, 1, 0, 7));
    }
}
