//! 全局系统功能：窗口快照的纯投影与线字节编码 DirtyCpu NIF（不持有世界状态、不改变内容身份）。
//!
//! 职责严格正交，另由 fine 模块负责装饰叶发布编译：
//! 1. `encode_epoch_chunks/1`：直接消费按 16³ chunk 紧凑存储的 `EpochChunk.data`（10 B/条），
//!    排序并编码为与 `PlayerWire.property_batch` 逐字节一致的大端 20 B/条线字节，避免在 BEAM 堆展平 200 万键 Map。
//! 2. `project_region_body/6`：直接消费解压后的 L0 region body（v4..v15），跳过表皮/实例/附件/冠层，
//!    将 64 个 chunk 投影为 `16³` 或 `128³` 增强 u8 碰撞占用，输出与 `VoxelRegion.CollisionSource` 逐字节一致。

mod fine;
use flate2::{write::ZlibEncoder, Compression};
use rustler::{types::list::ListIterator, Binary, Env, Error, NifResult, OwnedBinary, Term};
use std::collections::HashMap;

const EDGE: i32 = 16;
const MICRO: usize = 8;
const REGION_EXTENT: usize = 66;
const REGION_CELLS: usize = REGION_EXTENT * REGION_EXTENT * REGION_EXTENT;
const REGION_INTERIOR: usize = 64;
const CHUNKS_PER_AXIS: usize = 4;
const CHUNK_COUNT: usize = CHUNKS_PER_AXIS * CHUNKS_PER_AXIS * CHUNKS_PER_AXIS;
const MACRO_CHUNK_LEN: usize = 16 * 16 * 16;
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
fn read_u16_le(buf: &[u8], off: &mut usize) -> Result<u16, Error> {
    if *off + 2 > buf.len() {
        return Err(Error::BadArg);
    }
    let v = u16::from_le_bytes([buf[*off], buf[*off + 1]]);
    *off += 2;
    Ok(v)
}

#[inline]
fn read_i64_le(buf: &[u8], off: &mut usize) -> Result<i64, Error> {
    if *off + 8 > buf.len() {
        return Err(Error::BadArg);
    }
    let v = i64::from_le_bytes(buf[*off..*off + 8].try_into().map_err(|_| Error::BadArg)?);
    *off += 8;
    Ok(v)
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

/// 将若干 `{cx, cy, cz, packed_10b}` 编码为按 `(x, y, z)` 升序排列的大端 20 B/条线字节并直接写入目标缓冲。
///
/// 合法 `EpochChunk` 在单块内按 `local = lx + 16*ly + 256*lz` 严格升序，且块坐标两两相异：
/// 按 `(cx, cy, cz)` 排序块索引后，按 `cx` 分组并分桶到 `(lx, cy_idx, ly)`，每个桶内 `z` 天然升序，
/// 实现 O(N) 线性直写（免去百万级通用比较排序与二次 20 MiB 缓冲拷贝）；若输入含重复块或乱序 `local`
/// 则回退通用排序以保持测试兼容语义。
fn encode_epoch_chunks_into(chunks: &[(i32, i32, i32, &[u8])], out: &mut [u8]) -> Result<usize, Error> {
    if chunks.is_empty() {
        return Ok(0);
    }

    let mut order: Vec<usize> = (0..chunks.len()).collect();
    order.sort_unstable_by_key(|&i| (chunks[i].0, chunks[i].1, chunks[i].2));

    let mut unique_chunks = true;
    for w in order.windows(2) {
        let a = chunks[w[0]];
        let b = chunks[w[1]];
        if a.0 == b.0 && a.1 == b.1 && a.2 == b.2 {
            unique_chunks = false;
            break;
        }
    }

    if unique_chunks && chunks_are_sorted_local(chunks)? {
        let mut pos = 0usize;
        let mut i = 0usize;
        while i < order.len() {
            let cx = chunks[order[i]].0;
            let ox = cx.checked_mul(EDGE).ok_or(Error::BadArg)?;
            let mut j = i;
            let mut cy_vals: Vec<i32> = Vec::new();
            while j < order.len() && chunks[order[j]].0 == cx {
                let cy = chunks[order[j]].1;
                if cy_vals.last() != Some(&cy) {
                    cy_vals.push(cy);
                }
                j += 1;
            }
            let num_cy = cy_vals.len();
            let num_buckets = 16 * num_cy * 16;
            let mut buckets: Vec<Vec<(i32, i32, u64)>> = vec![Vec::new(); num_buckets];

            let mut cy_idx = 0usize;
            for &idx in &order[i..j] {
                let (_, cy, cz, data) = chunks[idx];
                while cy_vals[cy_idx] != cy {
                    cy_idx += 1;
                }
                let oy = cy.checked_mul(EDGE).ok_or(Error::BadArg)?;
                let oz = cz.checked_mul(EDGE).ok_or(Error::BadArg)?;
                for rec in data.chunks_exact(EPOCH_RECORD_BYTES) {
                    let local = u16::from_le_bytes([rec[0], rec[1]]) as usize;
                    let lx = local & 15;
                    let ly = (local >> 4) & 15;
                    let lz = (local >> 8) as i32;
                    let epoch = u64::from_le_bytes([
                        rec[2], rec[3], rec[4], rec[5], rec[6], rec[7], rec[8], rec[9],
                    ]);
                    let b = (lx * num_cy + cy_idx) * 16 + ly;
                    buckets[b].push((oy + ly as i32, oz + lz, epoch));
                }
            }

            for lx in 0..16usize {
                let x_be = (ox + lx as i32).to_be_bytes();
                let base = lx * num_cy * 16;
                for b in &buckets[base..base + num_cy * 16] {
                    for &(y, z, epoch) in b {
                        out[pos..pos + 4].copy_from_slice(&x_be);
                        out[pos + 4..pos + 8].copy_from_slice(&y.to_be_bytes());
                        out[pos + 8..pos + 12].copy_from_slice(&z.to_be_bytes());
                        out[pos + 12..pos + 20].copy_from_slice(&epoch.to_be_bytes());
                        pos += EPOCH_WIRE_BYTES;
                    }
                }
            }
            i = j;
        }
        return Ok(pos / EPOCH_WIRE_BYTES);
    }

    let total = out.len() / EPOCH_WIRE_BYTES;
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

    let mut pos = 0usize;
    for (x, y, z, epoch) in rows {
        out[pos..pos + 4].copy_from_slice(&x.to_be_bytes());
        out[pos + 4..pos + 8].copy_from_slice(&y.to_be_bytes());
        out[pos + 8..pos + 12].copy_from_slice(&z.to_be_bytes());
        out[pos + 12..pos + 20].copy_from_slice(&epoch.to_be_bytes());
        pos += EPOCH_WIRE_BYTES;
    }
    Ok(total)
}

fn chunks_are_sorted_local(chunks: &[(i32, i32, i32, &[u8])]) -> Result<bool, Error> {
    let mut sorted = true;
    for &(_, _, _, data) in chunks {
        let mut prev: i32 = -1;
        for rec in data.chunks_exact(EPOCH_RECORD_BYTES) {
            let local = u16::from_le_bytes([rec[0], rec[1]]) as i32;
            if local >= 4096 {
                return Err(Error::BadArg);
            }
            if local <= prev {
                sorted = false;
            }
            prev = local;
        }
    }
    Ok(sorted)
}

#[cfg(test)]
fn encode_epoch_chunks_impl(chunks: &[(i32, i32, i32, &[u8])]) -> Result<(usize, Vec<u8>), Error> {
    let mut total = 0usize;
    for &(_, _, _, data) in chunks {
        if data.len() % EPOCH_RECORD_BYTES != 0 {
            return Err(Error::BadArg);
        }
        total += data.len() / EPOCH_RECORD_BYTES;
    }
    let mut out = vec![0u8; total * EPOCH_WIRE_BYTES];
    let count = encode_epoch_chunks_into(chunks, &mut out)?;
    Ok((count, out))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn encode_epoch_chunks<'a>(
    env: Env<'a>,
    chunks: Vec<(i32, i32, i32, Binary<'a>)>,
) -> NifResult<(usize, Binary<'a>)> {
    let mut total = 0usize;
    let mut slices: Vec<(i32, i32, i32, &[u8])> = Vec::with_capacity(chunks.len());
    for (cx, cy, cz, b) in &chunks {
        let data = b.as_slice();
        if data.len() % EPOCH_RECORD_BYTES != 0 {
            return Err(Error::BadArg);
        }
        total += data.len() / EPOCH_RECORD_BYTES;
        slices.push((*cx, *cy, *cz, data));
    }
    let mut out = OwnedBinary::new(total * EPOCH_WIRE_BYTES)
        .ok_or_else(|| Error::Term(Box::new("allocation_failed")))?;
    let count = encode_epoch_chunks_into(&slices, out.as_mut_slice())?;
    Ok((count, out.release(env)))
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
    /// `(local_macro_idx_in_chunk, slot_0_511, micro_code)` 用于 Phase 2 Solid Fine 阻挡微格
    fine_solid: Vec<(usize, usize, u8)>,
}

impl<'a> ChunkDetail<'a> {
    fn new() -> Self {
        Self {
            refined: Vec::new(),
            phase_slots: Vec::new(),
            water_overrides: Vec::new(),
            fine_solid: Vec::new(),
        }
    }

    #[inline]
    fn needs_micro(&self) -> bool {
        !self.refined.is_empty() || !self.phase_slots.is_empty() || !self.fine_solid.is_empty()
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

/// 解析 VXRF/15（`fine_version = 2`）尾部扩展段：
/// 先跳过按 `base_refined_inst_count` 对齐的 `local_damage_bitmask`，再将 `flags == 0`（Solid）实例
/// 按存活 `live_mask`（严守 `def_mask` 秩取材质）落在本区 64³ core 内的阻挡微格叠加进 `details`。
fn overlay_fine_solid(
    fine_tail: &[u8],
    base_refined_inst_count: usize,
    micro_lut: &[u8],
    region: (i32, i32, i32),
    details: &mut [ChunkDetail<'_>],
) -> Result<(), Error> {
    let bitmask_len = (base_refined_inst_count + 7) / 8;
    if bitmask_len + 3 > fine_tail.len() {
        return Err(Error::BadArg);
    }
    let bitmask = &fine_tail[..bitmask_len];
    let rem_bits = base_refined_inst_count % 8;
    if rem_bits != 0 && (bitmask[bitmask_len - 1] >> rem_bits) != 0 {
        return Err(Error::BadArg);
    }
    let any_local = bitmask.iter().any(|&b| b != 0);
    let mut off = bitmask_len;
    if fine_tail[off] != 2 {
        return Err(Error::BadArg);
    }
    off += 1;
    let def_count = read_u16_le(fine_tail, &mut off)? as usize;
    if def_count == 0 {
        let inst_count = read_u16_le(fine_tail, &mut off)? as usize;
        if inst_count != 0 || off != fine_tail.len() || !any_local {
            return Err(Error::BadArg);
        }
        return Ok(());
    }
    if def_count > 256 {
        return Err(Error::BadArg);
    }

    struct FineDef {
        solid: bool,
        def_mask: [u8; 64],
        bricks: Vec<(usize, [i64; 3], u8)>,
    }
    let mut defs = Vec::with_capacity(def_count);
    for _ in 0..def_count {
        // definition_id(32) + flags(1) + mask(64)
        skip(fine_tail, &mut off, 32)?;
        if off + 65 > fine_tail.len() {
            return Err(Error::BadArg);
        }
        let flags = fine_tail[off];
        if flags > 1 {
            return Err(Error::BadArg);
        }
        off += 1;
        let mut def_mask = [0u8; 64];
        def_mask.copy_from_slice(&fine_tail[off..off + 64]);
        off += 64;
        let solid = flags == 0;
        let mut bricks = Vec::new();
        for i in 0..512usize {
            if (def_mask[i >> 3] & (1u8 << (i & 7))) != 0 {
                let mat = read_u16_le(fine_tail, &mut off)? as usize;
                let code = *micro_lut.get(mat).ok_or(Error::BadArg)?;
                if solid {
                    let bx = (i % 8) as i64;
                    let by = ((i / 8) % 8) as i64;
                    let bz = (i / 64) as i64;
                    bricks.push((i, [bx, by, bz], code));
                }
            }
        }
        defs.push(FineDef {
            solid,
            def_mask,
            bricks,
        });
    }

    let inst_count = read_u16_le(fine_tail, &mut off)? as usize;
    if inst_count == 0 || inst_count > 1024 {
        return Err(Error::BadArg);
    }
    let min_x = i64::from(region.0) * 512;
    let min_y = i64::from(region.1) * 512;
    let min_z = i64::from(region.2) * 512;

    for _ in 0..inst_count {
        // birth(8) + occ(4)
        skip(fine_tail, &mut off, 12)?;
        let def_idx = read_u16_le(fine_tail, &mut off)? as usize;
        let ax = read_i64_le(fine_tail, &mut off)?;
        let ay = read_i64_le(fine_tail, &mut off)?;
        let az = read_i64_le(fine_tail, &mut off)?;
        if off + 2 > fine_tail.len() {
            return Err(Error::BadArg);
        }
        let orient = fine_tail[off];
        let inst_flags = fine_tail[off + 1];
        off += 2;
        let def = defs.get(def_idx).ok_or(Error::BadArg)?;
        if orient >= 24 || inst_flags > 3 || ((inst_flags & 1) != 0 && !def.solid) {
            return Err(Error::BadArg);
        }
        let live_mask: &[u8] = if (inst_flags & 1) != 0 {
            if off + 64 > fine_tail.len() {
                return Err(Error::BadArg);
            }
            let lm = &fine_tail[off..off + 64];
            off += 64;
            let mut any_live = false;
            let mut same_as_def = true;
            for k in 0..64 {
                if (lm[k] & !def.def_mask[k]) != 0 {
                    return Err(Error::BadArg);
                }
                if lm[k] != 0 {
                    any_live = true;
                }
                if lm[k] != def.def_mask[k] {
                    same_as_def = false;
                }
            }
            if !any_live || same_as_def {
                return Err(Error::BadArg);
            }
            lm
        } else {
            &def.def_mask
        };
        if (inst_flags & 2) != 0 {
            skip(fine_tail, &mut off, 16)?;
        }
        if !def.solid {
            continue;
        }
        let params = fine::transform_params([ax, ay, az], orient);
        for &(bit_idx, local, code) in &def.bricks {
            if (live_mask[bit_idx >> 3] & (1u8 << (bit_idx & 7))) == 0 {
                continue;
            }
            let w = fine::transform_brick(local, &params);
            if w[0] >= min_x
                && w[0] < min_x + 512
                && w[1] >= min_y
                && w[1] < min_y + 512
                && w[2] >= min_z
                && w[2] < min_z + 512
            {
                let lx = (w[0] - min_x) as usize;
                let ly = (w[1] - min_y) as usize;
                let lz = (w[2] - min_z) as usize;
                let ix = lx / 8;
                let iy = ly / 8;
                let iz = lz / 8;
                let cidx = (ix / 16) * 16 + (iy / 16) * 4 + (iz / 16);
                let mx = ix % 16;
                let my = iy % 16;
                let mz = iz % 16;
                let local_macro = mx + 16 * (my + 16 * mz);
                let slot = (lx % 8) + 8 * ((ly % 8) + 8 * (lz % 8));
                details[cidx].fine_solid.push((local_macro, slot, code));
            }
        }
    }
    if off != fine_tail.len() {
        return Err(Error::BadArg);
    }
    Ok(())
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
    region: (i32, i32, i32),
) -> Result<Vec<(u8, u8, u8, u16, Vec<u8>)>, Error> {
    let (cells, mut tail) = split_terrain_sections(raw)?;
    let mut ver = version;
    let mut fine_tail: Option<&[u8]> = None;

    // VXRF/15：解出基础尾段与扩展尾段（local_damage_bitmask + Fine v2）。
    if ver == 15 {
        let mut offset = 0;
        ver = read_u32_le(tail, &mut offset)?;
        let len = read_u32_le(tail, &mut offset)? as usize;
        if !(4..=13).contains(&ver) || ver == 6 || offset + len > tail.len() {
            return Err(Error::BadArg);
        }
        fine_tail = Some(&tail[offset + len..]);
        tail = &tail[offset..offset + len];
    }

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

    // 按版本解析 refined 与 liquid_units，同时读取 base_refined_inst_count 供 VXRF/15 位图对齐。
    let mut base_refined_inst_count = 0usize;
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

        base_refined_inst_count = read_u32_le(tail, &mut toff)? as usize;

        // 仅 v9..v12 携带 liquid_units；跳过 instances（v7+ 每条 85 B）和 attachments（每条 36 B）。
        if matches!(ver, 9 | 10 | 11 | 12) {
            skip(tail, &mut toff, base_refined_inst_count * 85)?;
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

    if let Some(ft) = fine_tail {
        overlay_fine_solid(ft, base_refined_inst_count, micro_lut, region, &mut details)?;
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

                // 4. 紧凑两级稀疏编码 `"VXSC"`（4 KiB 宏格 + 仅非均匀宏格的 512 B 微格），
                // 避免每块分配与跨节点复制 2 MiB 扁平 128³ 数组；水体宏格（0x80|layers）留存单字节原码。
                let mut touched: Vec<usize> = Vec::with_capacity(
                    detail.phase_slots.len() + detail.refined.len() + detail.fine_solid.len(),
                );
                for &(local_macro, _, _) in &detail.phase_slots {
                    touched.push(local_macro);
                }
                for &(local_macro, _) in &detail.refined {
                    touched.push(local_macro);
                }
                for &(local_macro, _, _) in &detail.fine_solid {
                    touched.push(local_macro);
                }
                touched.sort_unstable();
                touched.dedup();

                let mut out = Vec::with_capacity(4102 + touched.len() * 514);
                out.extend_from_slice(b"VXSC");
                let macro_start = out.len();
                out.extend_from_slice(&blocks);
                out.extend_from_slice(&(touched.len() as u16).to_le_bytes());

                for &local_macro in &touched {
                    let base_code = blocks[local_macro];
                    let mut micro512 = [0u8; 512];
                    if base_code >= 128 {
                        let layers = (base_code & 0x7F) as usize;
                        for sz in 0..8usize {
                            for sy in 0..8usize {
                                let v = if sy < layers { water_micro_code } else { 0 };
                                let off = sz * 64 + sy * 8;
                                micro512[off..off + 8].fill(v);
                            }
                        }
                    } else if base_code != 0 {
                        micro512.fill(base_code);
                    }

                    // 先写 phase_slots（非水体有限数量宏格向上取整层），再写显式 refined 槽覆盖
                    for &(lm, layers, mc) in &detail.phase_slots {
                        if lm == local_macro {
                            for sz in 0..8usize {
                                for sy in 0..8usize {
                                    let val = if sy < layers { mc } else { 0 };
                                    let off = sz * 64 + sy * 8;
                                    micro512[off..off + 8].fill(val);
                                }
                            }
                        }
                    }
                    for &(lm, slots_bytes) in &detail.refined {
                        if lm == local_macro {
                            for rec in slots_bytes.chunks_exact(16) {
                                let slot = u16::from_le_bytes([rec[0], rec[1]]) as usize;
                                let mat = u16::from_le_bytes([rec[2], rec[3]]) as usize;
                                if slot >= 512 {
                                    return Err(Error::BadArg);
                                }
                                let code = *micro_lut.get(mat).ok_or(Error::BadArg)?;
                                micro512[slot] = code;
                            }
                        }
                    }
                    for &(lm, slot, code) in &detail.fine_solid {
                        if lm == local_macro {
                            micro512[slot] = code;
                        }
                    }

                    // 规范化：已展开进稀疏表的宏格在 4096 B 头部清零，保证同内容字节唯一。
                    out[macro_start + local_macro] = 0;
                    out.extend_from_slice(&(local_macro as u16).to_le_bytes());
                    out.extend_from_slice(&micro512);
                }

                results.push((dx as u8, dy as u8, dz as u8, 128u16, out));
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
    region: (i32, i32, i32),
) -> NifResult<Vec<(u8, u8, u8, u16, Binary<'a>)>> {
    let chunks = project_region_body_impl(
        version,
        raw.as_slice(),
        macro_lut.as_slice(),
        micro_lut.as_slice(),
        water_id,
        water_micro_code,
        capacity,
        region,
    )?;
    let mut out = Vec::with_capacity(chunks.len());
    for (dx, dy, dz, n, bytes) in chunks {
        out.push((dx, dy, dz, n, to_binary(env, &bytes)?));
    }
    Ok(out)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn zlib_md5_iodata<'a>(
    env: Env<'a>,
    iodata: Term<'a>,
    max_bytes: usize,
) -> NifResult<(u32, u64, Binary<'a>)> {
    let (raw_len, md5_u64, compressed) = compress_and_md5_iodata_term(iodata, max_bytes)?;
    Ok((raw_len, md5_u64, to_binary(env, &compressed)?))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn zlib_compress_iodata<'a>(
    env: Env<'a>,
    iodata: Term<'a>,
    max_bytes: usize,
) -> NifResult<Binary<'a>> {
    let compressed = compress_fast_iodata_term(iodata, max_bytes)?;
    to_binary(env, &compressed)
}

const CSR_ROWS: usize = REGION_EXTENT * REGION_EXTENT;

enum SkinPatch<'a> {
    Delete,
    Upsert([(u8, Option<&'a [u8]>); 6]),
}

struct ParsedSkinPatch<'a> {
    row: usize,
    x: u16,
    ext: u32,
    op: SkinPatch<'a>,
}

struct PatchedSkinField {
    ext: u32,
    rows: Vec<u8>,
    xs: Vec<u8>,
    faces: Vec<u8>,
    masks: Vec<u8>,
    bases: Vec<u8>,
    fmi: Vec<u8>,
    maps: Vec<u8>,
    count: usize,
}

#[inline]
fn get_u16_le(buf: &[u8], off: usize) -> Result<u16, Error> {
    if off + 2 > buf.len() {
        return Err(Error::BadArg);
    }
    Ok(u16::from_le_bytes([buf[off], buf[off + 1]]))
}

#[inline]
fn get_u32_le(buf: &[u8], off: usize) -> Result<u32, Error> {
    if off + 4 > buf.len() {
        return Err(Error::BadArg);
    }
    Ok(u32::from_le_bytes([
        buf[off],
        buf[off + 1],
        buf[off + 2],
        buf[off + 3],
    ]))
}

#[inline]
fn intern_skin_tex<'a>(
    tex: &'a [u8],
    pool: &mut HashMap<&'a [u8], u16>,
    out_maps: &mut Vec<u8>,
) -> Result<u16, Error> {
    if let Some(&idx) = pool.get(tex) {
        Ok(idx)
    } else {
        let idx = u16::try_from(pool.len()).map_err(|_| Error::BadArg)?;
        pool.insert(tex, idx);
        out_maps.extend_from_slice(tex);
        Ok(idx)
    }
}

/// 线性单趟合并规范表皮 CSR 与稀疏补丁，按首次使用序重建贴图池，与 Elixir `Payload.build_csr/2` 逐字节一致。
#[allow(clippy::too_many_arguments)]
fn patch_skin_field_impl<'a>(
    old_ext: u32,
    rows: &[u8],
    xs: &[u8],
    faces: &[u8],
    masks: &[u8],
    bases: &[u8],
    fmi: &[u8],
    maps: &'a [u8],
    mut patches: Vec<ParsedSkinPatch<'a>>,
) -> Result<PatchedSkinField, Error> {
    if old_ext == 0 || masks.len() % 2 != 0 || fmi.len() % 2 != 0 {
        return Err(Error::BadArg);
    }
    let old_n = masks.len() / 2;
    if xs.len() != old_n * 2 || faces.len() != old_n * 6 || bases.len() != old_n * 4 {
        return Err(Error::BadArg);
    }
    if old_n > 0 && rows.len() != (CSR_ROWS + 1) * 4 {
        return Err(Error::BadArg);
    }
    let old_tex_size = (old_ext as usize)
        .checked_mul(old_ext as usize)
        .ok_or(Error::BadArg)?;
    if !fmi.is_empty() && (old_tex_size == 0 || maps.len() % old_tex_size != 0) {
        return Err(Error::BadArg);
    }

    let mut out_ext = old_ext;
    for p in &patches {
        if matches!(p.op, SkinPatch::Upsert(_)) && p.ext > out_ext {
            out_ext = p.ext;
        }
    }
    let out_tex_size = (out_ext as usize)
        .checked_mul(out_ext as usize)
        .ok_or(Error::BadArg)?;
    if !fmi.is_empty() && old_ext != out_ext {
        return Err(Error::BadArg);
    }
    for p in &patches {
        if let SkinPatch::Upsert(ref f6) = p.op {
            for &(_, opt_tex) in f6 {
                if let Some(tex) = opt_tex {
                    if tex.len() != out_tex_size {
                        return Err(Error::BadArg);
                    }
                }
            }
        }
    }

    patches.sort_by_key(|p| (p.row, p.x));
    let est_n = old_n + patches.len();
    let mut out_rows = vec![0u32; CSR_ROWS + 1];
    let mut out_xs: Vec<u16> = Vec::with_capacity(est_n);
    let mut out_faces: [Vec<u8>; 6] = std::array::from_fn(|_| Vec::with_capacity(est_n));
    let mut out_masks: Vec<u16> = Vec::with_capacity(est_n);
    let mut out_bases: Vec<u32> = Vec::with_capacity(est_n);
    let mut out_fmi: Vec<u16> = Vec::with_capacity(fmi.len() / 2 + 16);
    let mut out_maps: Vec<u8> = Vec::with_capacity(maps.len());
    let mut pool: HashMap<&'a [u8], u16> = HashMap::with_capacity(if old_tex_size > 0 {
        maps.len() / old_tex_size + 16
    } else {
        16
    });

    let emit_old = |i: usize,
                    out_xs: &mut Vec<u16>,
                    out_faces: &mut [Vec<u8>; 6],
                    out_masks: &mut Vec<u16>,
                    out_bases: &mut Vec<u32>,
                    out_fmi: &mut Vec<u16>,
                    out_maps: &mut Vec<u8>,
                    pool: &mut HashMap<&'a [u8], u16>|
     -> Result<(), Error> {
        let x = get_u16_le(xs, i * 2)?;
        let old_mask = get_u16_le(masks, i * 2)?;
        let mut cursor = get_u32_le(bases, i * 4)? as usize;
        out_xs.push(x);
        out_bases.push(u32::try_from(out_fmi.len()).map_err(|_| Error::BadArg)?);
        let mut new_mask = 0u16;
        for (face, plane) in out_faces.iter_mut().enumerate() {
            let id = faces[face * old_n + i];
            plane.push(id);
            if (old_mask & (1u16 << face)) != 0 {
                let idx = get_u16_le(fmi, cursor * 2)? as usize;
                cursor += 1;
                let start = idx.checked_mul(old_tex_size).ok_or(Error::BadArg)?;
                let end = start.checked_add(old_tex_size).ok_or(Error::BadArg)?;
                if end > maps.len() {
                    return Err(Error::BadArg);
                }
                let tex = &maps[start..end];
                if !tex.iter().all(|&b| b == id) {
                    let pool_idx = intern_skin_tex(tex, pool, out_maps)?;
                    new_mask |= 1u16 << face;
                    out_fmi.push(pool_idx);
                }
            }
        }
        out_masks.push(new_mask);
        Ok(())
    };

    let emit_upsert = |x: u16,
                       f6: &[(u8, Option<&'a [u8]>); 6],
                       out_xs: &mut Vec<u16>,
                       out_faces: &mut [Vec<u8>; 6],
                       out_masks: &mut Vec<u16>,
                       out_bases: &mut Vec<u32>,
                       out_fmi: &mut Vec<u16>,
                       out_maps: &mut Vec<u8>,
                       pool: &mut HashMap<&'a [u8], u16>|
     -> Result<(), Error> {
        out_xs.push(x);
        out_bases.push(u32::try_from(out_fmi.len()).map_err(|_| Error::BadArg)?);
        let mut new_mask = 0u16;
        for (face, plane) in out_faces.iter_mut().enumerate() {
            let (id, opt_tex) = f6[face];
            plane.push(id);
            if let Some(tex) = opt_tex {
                if !tex.iter().all(|&b| b == id) {
                    let pool_idx = intern_skin_tex(tex, pool, out_maps)?;
                    new_mask |= 1u16 << face;
                    out_fmi.push(pool_idx);
                }
            }
        }
        out_masks.push(new_mask);
        Ok(())
    };

    let mut pi = 0usize;
    let plen = patches.len();
    for row in 0..CSR_ROWS {
        let (mut oi, oend) = if old_n == 0 {
            (0usize, 0usize)
        } else {
            (
                get_u32_le(rows, row * 4)? as usize,
                get_u32_le(rows, (row + 1) * 4)? as usize,
            )
        };
        if oi > oend || oend > old_n {
            return Err(Error::BadArg);
        }

        while oi < oend && pi < plen && patches[pi].row == row {
            let ox = get_u16_le(xs, oi * 2)?;
            let px = patches[pi].x;
            if ox < px {
                emit_old(
                    oi,
                    &mut out_xs,
                    &mut out_faces,
                    &mut out_masks,
                    &mut out_bases,
                    &mut out_fmi,
                    &mut out_maps,
                    &mut pool,
                )?;
                oi += 1;
            } else if ox == px {
                if let SkinPatch::Upsert(ref f6) = patches[pi].op {
                    emit_upsert(
                        px,
                        f6,
                        &mut out_xs,
                        &mut out_faces,
                        &mut out_masks,
                        &mut out_bases,
                        &mut out_fmi,
                        &mut out_maps,
                        &mut pool,
                    )?;
                }
                oi += 1;
                pi += 1;
            } else {
                if let SkinPatch::Upsert(ref f6) = patches[pi].op {
                    emit_upsert(
                        px,
                        f6,
                        &mut out_xs,
                        &mut out_faces,
                        &mut out_masks,
                        &mut out_bases,
                        &mut out_fmi,
                        &mut out_maps,
                        &mut pool,
                    )?;
                }
                pi += 1;
            }
        }

        while oi < oend {
            emit_old(
                oi,
                &mut out_xs,
                &mut out_faces,
                &mut out_masks,
                &mut out_bases,
                &mut out_fmi,
                &mut out_maps,
                &mut pool,
            )?;
            oi += 1;
        }
        while pi < plen && patches[pi].row == row {
            if let SkinPatch::Upsert(ref f6) = patches[pi].op {
                emit_upsert(
                    patches[pi].x,
                    f6,
                    &mut out_xs,
                    &mut out_faces,
                    &mut out_masks,
                    &mut out_bases,
                    &mut out_fmi,
                    &mut out_maps,
                    &mut pool,
                )?;
            }
            pi += 1;
        }

        out_rows[row + 1] = u32::try_from(out_xs.len()).map_err(|_| Error::BadArg)?;
    }

    let count = out_xs.len();
    if count == 0 {
        return Ok(PatchedSkinField {
            ext: 1,
            rows: Vec::new(),
            xs: Vec::new(),
            faces: Vec::new(),
            masks: Vec::new(),
            bases: Vec::new(),
            fmi: Vec::new(),
            maps: Vec::new(),
            count: 0,
        });
    }

    let mut rows_bytes = Vec::with_capacity(out_rows.len() * 4);
    for r in out_rows {
        rows_bytes.extend_from_slice(&r.to_le_bytes());
    }
    let mut xs_bytes = Vec::with_capacity(count * 2);
    for x in out_xs {
        xs_bytes.extend_from_slice(&x.to_le_bytes());
    }
    let mut faces_bytes = Vec::with_capacity(count * 6);
    for plane in &out_faces {
        faces_bytes.extend_from_slice(plane);
    }
    let mut masks_bytes = Vec::with_capacity(count * 2);
    for m in out_masks {
        masks_bytes.extend_from_slice(&m.to_le_bytes());
    }
    let mut bases_bytes = Vec::with_capacity(count * 4);
    for b in out_bases {
        bases_bytes.extend_from_slice(&b.to_le_bytes());
    }
    let mut fmi_bytes = Vec::with_capacity(out_fmi.len() * 2);
    for idx in out_fmi {
        fmi_bytes.extend_from_slice(&idx.to_le_bytes());
    }

    Ok(PatchedSkinField {
        ext: out_ext,
        rows: rows_bytes,
        xs: xs_bytes,
        faces: faces_bytes,
        masks: masks_bytes,
        bases: bases_bytes,
        fmi: fmi_bytes,
        maps: out_maps,
        count,
    })
}

/// 常规调度器稀疏表皮 CSR 修补 NIF（2 万级记录 < 0.5 ms），避免纯 Elixir 展平重建阻塞近 1 秒或排队 DirtyCpu。
#[derive(rustler::NifTuple)]
struct PatchedSkinFieldOut<'a>(
    u32,
    Binary<'a>,
    Binary<'a>,
    Binary<'a>,
    Binary<'a>,
    Binary<'a>,
    Binary<'a>,
    Binary<'a>,
    usize,
);

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn patch_skin_field<'a>(
    env: Env<'a>,
    old_ext: u32,
    rows: Binary<'a>,
    xs: Binary<'a>,
    faces: Binary<'a>,
    masks: Binary<'a>,
    bases: Binary<'a>,
    fmi: Binary<'a>,
    maps: Binary<'a>,
    patches_term: Term<'a>,
) -> NifResult<PatchedSkinFieldOut<'a>> {
    let iter: ListIterator<'a> = patches_term.decode()?;
    let mut parsed = Vec::new();
    for item in iter {
        let tup = rustler::types::tuple::get_tuple(item)?;
        match tup.as_slice() {
            [tx, ty, tz, t_nil] => {
                let x: u16 = tx.decode()?;
                let y: u16 = ty.decode()?;
                let z: u16 = tz.decode()?;
                let none: Option<u8> = t_nil.decode()?;
                if none.is_some()
                    || x as usize >= REGION_EXTENT
                    || y as usize >= REGION_EXTENT
                    || z as usize >= REGION_EXTENT
                {
                    return Err(Error::BadArg);
                }
                parsed.push(ParsedSkinPatch {
                    row: (y as usize) + REGION_EXTENT * (z as usize),
                    x,
                    ext: 1,
                    op: SkinPatch::Delete,
                });
            }
            [tx, ty, tz, t_ext, t_faces] => {
                let x: u16 = tx.decode()?;
                let y: u16 = ty.decode()?;
                let z: u16 = tz.decode()?;
                let ext: u32 = t_ext.decode()?;
                if ext == 0
                    || x as usize >= REGION_EXTENT
                    || y as usize >= REGION_EXTENT
                    || z as usize >= REGION_EXTENT
                {
                    return Err(Error::BadArg);
                }
                let f_iter: ListIterator<'a> = t_faces.decode()?;
                let mut f6: [(u8, Option<&'a [u8]>); 6] = [(0, None); 6];
                let mut fi = 0usize;
                for f_item in f_iter {
                    if fi >= 6 {
                        return Err(Error::BadArg);
                    }
                    let ft = rustler::types::tuple::get_tuple(f_item)?;
                    let [t_id, t_tex] = ft.as_slice() else {
                        return Err(Error::BadArg);
                    };
                    let id: u8 = t_id.decode()?;
                    let opt_bin: Option<Binary<'a>> = t_tex.decode()?;
                    f6[fi] = (id, opt_bin.map(|b| b.as_slice()));
                    fi += 1;
                }
                if fi != 6 {
                    return Err(Error::BadArg);
                }
                parsed.push(ParsedSkinPatch {
                    row: (y as usize) + REGION_EXTENT * (z as usize),
                    x,
                    ext,
                    op: SkinPatch::Upsert(f6),
                });
            }
            _ => return Err(Error::BadArg),
        }
    }

    let patched = patch_skin_field_impl(
        old_ext,
        rows.as_slice(),
        xs.as_slice(),
        faces.as_slice(),
        masks.as_slice(),
        bases.as_slice(),
        fmi.as_slice(),
        maps.as_slice(),
        parsed,
    )?;

    Ok(PatchedSkinFieldOut(
        patched.ext,
        to_binary(env, &patched.rows)?,
        to_binary(env, &patched.xs)?,
        to_binary(env, &patched.faces)?,
        to_binary(env, &patched.masks)?,
        to_binary(env, &patched.bases)?,
        to_binary(env, &patched.fmi)?,
        to_binary(env, &patched.maps)?,
        patched.count,
    ))
}

const MD5_S: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
    14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
    21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const MD5_K: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

struct Md5State {
    state: [u32; 4],
    buf: [u8; 64],
    buf_len: usize,
    total_bytes: u64,
}

impl Md5State {
    fn new() -> Self {
        Self {
            state: [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476],
            buf: [0u8; 64],
            buf_len: 0,
            total_bytes: 0,
        }
    }

    #[inline]
    fn process_block(state: &mut [u32; 4], block: &[u8; 64]) {
        let mut m = [0u32; 16];
        for (i, chunk) in block.chunks_exact(4).enumerate() {
            m[i] = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        }
        let [mut a, mut b, mut c, mut d] = *state;
        for i in 0..64 {
            let (f, g) = if i < 16 {
                ((b & c) | (!b & d), i)
            } else if i < 32 {
                ((d & b) | (!d & c), (5 * i + 1) & 15)
            } else if i < 48 {
                (b ^ c ^ d, (3 * i + 5) & 15)
            } else {
                (c ^ (b | !d), (7 * i) & 15)
            };
            let tmp = d;
            d = c;
            c = b;
            b = b.wrapping_add(
                a.wrapping_add(f)
                    .wrapping_add(MD5_K[i])
                    .wrapping_add(m[g])
                    .rotate_left(MD5_S[i]),
            );
            a = tmp;
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_bytes += data.len() as u64;
        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                Self::process_block(&mut self.state, &self.buf);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let block: &[u8; 64] = data[..64].try_into().unwrap();
            Self::process_block(&mut self.state, block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    fn finish_digest(mut self) -> [u8; 16] {
        let bits = self.total_bytes.wrapping_mul(8).to_le_bytes();
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            self.buf[self.buf_len..64].fill(0);
            Self::process_block(&mut self.state, &self.buf);
            self.buf_len = 0;
        }
        self.buf[self.buf_len..56].fill(0);
        self.buf[56..64].copy_from_slice(&bits);
        Self::process_block(&mut self.state, &self.buf);

        let mut out = [0u8; 16];
        for (i, w) in self.state.iter().enumerate() {
            out[i * 4..(i + 1) * 4].copy_from_slice(&w.to_le_bytes());
        }
        out
    }

    fn finish_u64_le(self) -> u64 {
        let d = self.finish_digest();
        u64::from_le_bytes(d[..8].try_into().unwrap())
    }
}

struct ZlibMd5Sink {
    md5: Md5State,
    zlib: ZlibEncoder<Vec<u8>>,
    stage: Vec<u8>,
    total: usize,
    max_bytes: usize,
}

impl ZlibMd5Sink {
    fn new(max_bytes: usize) -> Self {
        Self {
            md5: Md5State::new(),
            zlib: ZlibEncoder::new(Vec::with_capacity(64 * 1024), Compression::default()),
            stage: Vec::with_capacity(64 * 1024),
            total: 0,
            max_bytes,
        }
    }

    fn flush_stage(&mut self) -> Result<(), Error> {
        if !self.stage.is_empty() {
            use std::io::Write;
            self.md5.update(&self.stage);
            self.zlib.write_all(&self.stage).map_err(|_| Error::BadArg)?;
            self.stage.clear();
        }
        Ok(())
    }

    fn push_slice(&mut self, slice: &[u8]) -> Result<(), Error> {
        if slice.is_empty() {
            return Ok(());
        }
        self.total = self.total.checked_add(slice.len()).ok_or(Error::BadArg)?;
        if self.total > self.max_bytes || self.total > u32::MAX as usize {
            return Err(Error::BadArg);
        }
        use std::io::Write;
        let mut rest = slice;
        if !self.stage.is_empty() {
            let take = (64 * 1024 - self.stage.len()).min(rest.len());
            self.stage.extend_from_slice(&rest[..take]);
            rest = &rest[take..];
            if self.stage.len() == 64 * 1024 {
                self.flush_stage()?;
            }
        }
        let mut chunks = rest.chunks_exact(64 * 1024);
        for block in &mut chunks {
            self.md5.update(block);
            self.zlib.write_all(block).map_err(|_| Error::BadArg)?;
        }
        self.stage.extend_from_slice(chunks.remainder());
        Ok(())
    }

    fn finish(mut self) -> Result<(u32, u64, Vec<u8>), Error> {
        self.flush_stage()?;
        let compressed = self.zlib.finish().map_err(|_| Error::BadArg)?;
        Ok((self.total as u32, self.md5.finish_u64_le(), compressed))
    }
}

struct ZlibFastSink {
    zlib: ZlibEncoder<Vec<u8>>,
    stage: Vec<u8>,
    total: usize,
    max_bytes: usize,
}

impl ZlibFastSink {
    fn new(max_bytes: usize) -> Self {
        Self {
            zlib: ZlibEncoder::new(Vec::with_capacity(64 * 1024), Compression::new(2)),
            stage: Vec::with_capacity(64 * 1024),
            total: 0,
            max_bytes,
        }
    }

    fn flush_stage(&mut self) -> Result<(), Error> {
        if !self.stage.is_empty() {
            use std::io::Write;
            self.zlib.write_all(&self.stage).map_err(|_| Error::BadArg)?;
            self.stage.clear();
        }
        Ok(())
    }

    fn push_slice(&mut self, slice: &[u8]) -> Result<(), Error> {
        if slice.is_empty() {
            return Ok(());
        }
        self.total = self.total.checked_add(slice.len()).ok_or(Error::BadArg)?;
        if self.total > self.max_bytes || self.total > u32::MAX as usize {
            return Err(Error::BadArg);
        }
        use std::io::Write;
        let mut rest = slice;
        if !self.stage.is_empty() {
            let take = (64 * 1024 - self.stage.len()).min(rest.len());
            self.stage.extend_from_slice(&rest[..take]);
            rest = &rest[take..];
            if self.stage.len() == 64 * 1024 {
                self.flush_stage()?;
            }
        }
        let mut chunks = rest.chunks_exact(64 * 1024);
        for block in &mut chunks {
            self.zlib.write_all(block).map_err(|_| Error::BadArg)?;
        }
        self.stage.extend_from_slice(chunks.remainder());
        Ok(())
    }

    fn finish(mut self) -> Result<Vec<u8>, Error> {
        self.flush_stage()?;
        self.zlib.finish().map_err(|_| Error::BadArg)
    }
}

enum IodataFrame<'a> {
    Term(Term<'a>),
    Iter(ListIterator<'a>),
}

fn walk_iodata<'a>(
    root: Term<'a>,
    push: &mut impl FnMut(&[u8]) -> Result<(), Error>,
) -> Result<(), Error> {
    let mut stack = vec![IodataFrame::Term(root)];
    while let Some(frame) = stack.pop() {
        match frame {
            IodataFrame::Term(t) => {
                if t.is_binary() {
                    let b: Binary<'a> = t.decode()?;
                    push(b.as_slice())?;
                } else if t.is_empty_list() {
                    continue;
                } else if t.is_list() {
                    let iter: ListIterator<'a> = t.decode()?;
                    stack.push(IodataFrame::Iter(iter));
                } else {
                    let byte: u8 = t.decode()?;
                    push(&[byte])?;
                }
            }
            IodataFrame::Iter(mut iter) => {
                if let Some(next) = iter.next() {
                    stack.push(IodataFrame::Iter(iter));
                    stack.push(IodataFrame::Term(next));
                }
            }
        }
    }
    Ok(())
}

fn compress_and_md5_iodata_term<'a>(
    root: Term<'a>,
    max_bytes: usize,
) -> Result<(u32, u64, Vec<u8>), Error> {
    let mut sink = ZlibMd5Sink::new(max_bytes);
    walk_iodata(root, &mut |slice| sink.push_slice(slice))?;
    sink.finish()
}

fn compress_fast_iodata_term<'a>(root: Term<'a>, max_bytes: usize) -> Result<Vec<u8>, Error> {
    let mut sink = ZlibFastSink::new(max_bytes);
    walk_iodata(root, &mut |slice| sink.push_slice(slice))?;
    sink.finish()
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

    #[test]
    fn encode_epoch_chunks_bucketed_matches_full_sort_across_multi_chunk_xyz() {
        let mk_chunk = |locals: &[(u16, u64)]| {
            let mut v = Vec::new();
            for &(l, e) in locals {
                v.extend_from_slice(&l.to_le_bytes());
                v.extend_from_slice(&e.to_le_bytes());
            }
            v
        };
        // 同 cx=-1 下跨多个 cy/cz 与混合 (lx, ly, lz)，输入块故意乱序
        let a = mk_chunk(&[(0, 1), (16, 2), (256, 3), (273, 4), (4095, 5)]);
        let b = mk_chunk(&[(1, 6), (17, 7), (512, 8), (528, 9)]);
        let c = mk_chunk(&[(0, 10), (15, 11), (255, 12), (4080, 13)]);
        let d = mk_chunk(&[(0, 14), (256, 15)]);
        let chunks: Vec<(i32, i32, i32, &[u8])> = vec![
            (-1, 2, 1, &a),
            (-1, -1, 0, &b),
            (-1, 2, -2, &c),
            (0, -3, -1, &d),
        ];
        let (count, bin) = encode_epoch_chunks_impl(&chunks).unwrap();
        assert_eq!(count, 15);
        let mut expected = Vec::new();
        for &(cx, cy, cz, data) in &chunks {
            for rec in data.chunks_exact(10) {
                let l = u16::from_le_bytes([rec[0], rec[1]]) as i32;
                let e = u64::from_le_bytes(rec[2..10].try_into().unwrap());
                expected.push((cx * 16 + (l & 15), cy * 16 + ((l >> 4) & 15), cz * 16 + (l >> 8), e));
            }
        }
        expected.sort_unstable_by_key(|&(x, y, z, _)| (x, y, z));
        for (i, exp) in expected.iter().enumerate() {
            let s = &bin[i * 20..(i + 1) * 20];
            let got = (
                i32::from_be_bytes(s[0..4].try_into().unwrap()),
                i32::from_be_bytes(s[4..8].try_into().unwrap()),
                i32::from_be_bytes(s[8..12].try_into().unwrap()),
                u64::from_be_bytes(s[12..20].try_into().unwrap()),
            );
            assert_eq!(got, *exp);
        }
    }

    #[test]
    fn streaming_md5_and_zlib_sink_match_rfc1321_and_enforce_capacity() {
        use flate2::read::ZlibDecoder;
        use std::io::Read;

        let hex = |d: [u8; 16]| -> String { d.iter().map(|b| format!("{:02x}", b)).collect() };
        assert_eq!(hex(Md5State::new().finish_digest()), "d41d8cd98f00b204e9800998ecf8427e");

        let mut m_abc = Md5State::new();
        m_abc.update(b"abc");
        assert_eq!(hex(m_abc.finish_digest()), "900150983cd24fb0d6963f7d28e17f72");

        let mut m_alpha = Md5State::new();
        m_alpha.update(b"abcdefghij");
        m_alpha.update(b"klmnopqrstuvwxyz");
        assert_eq!(hex(m_alpha.finish_digest()), "c3fcd3d76192e4007dfb496cca67e13b");

        let mut sink = ZlibMd5Sink::new(300_000);
        let big = vec![0x5au8; 200_000];
        sink.push_slice(b"head").unwrap();
        sink.push_slice(&big).unwrap();
        sink.push_slice(b"tail").unwrap();
        let (len, h, compressed) = sink.finish().unwrap();
        assert_eq!(len, 200_008);

        let mut dec = ZlibDecoder::new(&compressed[..]);
        let mut roundtrip = Vec::new();
        dec.read_to_end(&mut roundtrip).unwrap();
        assert_eq!(roundtrip.len(), 200_008);
        assert_eq!(&roundtrip[..4], b"head");
        assert_eq!(&roundtrip[200_004..], b"tail");

        let mut m_all = Md5State::new();
        m_all.update(&roundtrip);
        assert_eq!(h, m_all.finish_u64_le());

        let mut small_cap = ZlibMd5Sink::new(10);
        assert!(small_cap.push_slice(&[0u8; 11]).is_err());
    }

    #[test]
    fn streaming_zlib_fast_sink_roundtrips_and_enforces_capacity() {
        use flate2::read::ZlibDecoder;
        use std::io::Read;

        let mut sink = ZlibFastSink::new(300_000);
        let big = vec![0x3cu8; 200_000];
        sink.push_slice(b"prop-head").unwrap();
        sink.push_slice(&big).unwrap();
        sink.push_slice(b"prop-tail").unwrap();
        let compressed = sink.finish().unwrap();
        assert!(compressed.len() < 4_000);

        let mut dec = ZlibDecoder::new(&compressed[..]);
        let mut roundtrip = Vec::new();
        dec.read_to_end(&mut roundtrip).unwrap();
        assert_eq!(roundtrip.len(), 200_018);
        assert_eq!(&roundtrip[..9], b"prop-head");
        assert_eq!(&roundtrip[200_009..], b"prop-tail");

        let mut cap = ZlibFastSink::new(10);
        assert!(cap.push_slice(&[1u8; 11]).is_err());
    }
}
