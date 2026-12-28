"""改编自 Voxim ortutol_city/fine32.py。保持 VXF1 的分块、编码和六面邻接。"""

import json, struct, hashlib
from build_ortutol_world import ROOT as root, ROOF as roof, slope as roof_slope
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import numpy as np
import zstandard as zs

stone = (9, 10, 14, 46, 47, 53, 55, 77, 80, 83)
wood = (19, 25, 27, 49, 76, 85)
ignore = (
    20,
    21,
    28,
    29,
    30,
    31,
    32,
    33,
    34,
    35,
    36,
    37,
    38,
    39,
    44,
    50,
    58,
    60,
    62,
    64,
    74,
    87,
)
directions = ((1, 0, 0), (-1, 0, 0), (0, 0, 1), (0, 0, -1))


def setup():
    global world, micro, hero
    world = np.load(root / "macro.npy", mmap_mode="r")
    micro = np.load(root / "micro.npy", mmap_mode="r")
    hero = np.load(root / "hero.npy", mmap_mode="r")


def refine(g, area, offset, ref):
    # 在当前块的局部 XYZ 空间雕刻，跨边界构件由两侧读取相同的邻居。
    def box(x, y, z, w, h, d, m):
        g[
            max(0, x) : max(0, x + w),
            max(0, y) : max(0, y + h),
            max(0, z) : max(0, z + d),
        ] = m

    for i, j, k in np.argwhere(np.isin(area, stone + wood + roof + (23,))):
        i, j, k = int(i), int(j), int(k)
        m = int(area[i, j, k])
        x, y, z = (i - 1) * 32, (j - 1) * 32, (k - 1) * 32
        if offset[1] + j - 1 < 6 and m not in roof:
            continue
        a, b, c = offset[0] + i - 1, offset[1] + j - 1, offset[2] + k - 1

        def at(dx, dy, dz):
            return world[a + dx + 2, b + dy + 10, c + dz + 2]

        if m in roof:
            slope = roof_slope(at)
            if slope:
                dx, dz = slope
                view = g if dx else g.transpose(2, 1, 0)
                u, v = (x, z) if dx else (z, x)
                if u < 0 or v < 0 or u >= 256 or v >= 256:
                    continue
                for t in range(32):
                    # 每四列与 1/8 m 台阶居中对齐，瓦垄仅在低侧抬一格。
                    h = y + 33 + t + (t % 4 < 2)
                    q = u + (t if dx + dz > 0 else 31 - t)

                    view[q, max(0, y) : max(0, h + 1), v : v + 32] = m
                    if t % 4 < 2 and 0 <= h + 1 < 256:
                        view[q, h + 1, v : v + 32 : 16] = m
                    if t < 5 and at(-dx, -1, -dz) == 0:
                        view[q, max(0, y - 3) : max(0, y), v + 3 : v + 32 : 8] = 27
            else:
                for t in range(0, 32, 16):
                    box(x + t, y + 32, z, 1, 1, 32, m)
            continue
        if m == 23:
            box(x, y, z, 32, 32, 32, 0)
            box(x + 5, y + 4, z + 5, 22, 24, 22, 23)
            for t in (2, 27):
                for r in (2, 27):
                    box(x + t, y, z + r, 3, 32, 3, 13)
            for t in range(4):
                box(x + t * 3, y + 28 + t, z + t * 3, 32 - 6 * t, 1, 32 - 6 * t, 24)
            box(x, y, z, 32, 3, 32, 13)
            continue
        above, below = at(0, 1, 0), at(0, -1, 0)
        for dx, _, dz in directions:
            if at(dx, 0, dz):
                continue

            def trim(u, h, w, height, depth, mat):
                if dx:
                    box(
                        x + (32 if dx > 0 else -depth),
                        y + h,
                        z + u,
                        depth,
                        height,
                        w,
                        mat,
                    )
                else:
                    box(
                        x + u,
                        y + h,
                        z + (32 if dz > 0 else -depth),
                        w,
                        height,
                        depth,
                        mat,
                    )

            pale = 47 if m in (46, 55, 77) else m
            if below != m and below:
                trim(0, 0, 32, 4, 2, pale)
                trim(0, 5, 32, 1, 1, pale)
            if above != m and (above or below in stone + wood):
                trim(0, 27, 32, 2, 1, pale)
                trim(0, 30, 32, 2, 3, pale)
                if above in roof:
                    for u in (3, 19):
                        trim(u, 24, 4, 6, 4, 27)
                if above in roof + wood:
                    for t in range(5):
                        trim(13, 17 + t * 2, 6, 2, 1 + t * t // 4, m)
            for sign in (-1, 1):
                if at(sign * dz, 0, sign * dx) == 0:
                    u = 0 if sign < 0 else 26
                    if m in wood:
                        for t in (0, 4):
                            trim(u + t, 0, 2, 32, 2, m)
                    elif below in stone or above in stone:
                        for t in (0, 16):
                            trim(u, t, 6, 15, 1, pale)
    # 微格玻璃与布棚的包围盒确定朝向，保留透明原件。
    for r in (44, 50, 75, 23, 76):
        cells = ref[ref[:, 4] == r]
        if not len(cells):
            continue
        for pos in np.unique(cells[:, :3], axis=0):
            slots = cells[(cells[:, :3] == pos).all(1), 3]
            coords = (pos % 8) * 32 + np.stack(
                [slots % 8, (slots // 8) % 8, slots // 64], axis=1
            ) * 4
            x, y, z = map(int, coords.min(0))
            w, h, d = map(int, coords.max(0) - coords.min(0) + 4)
            if r == 23:
                for dx in (0, w - 1):
                    for dz in (0, d - 1):
                        box(x + dx, y, z + dz, 1, h, 1, 13)
                for t in range(2):
                    box(
                        x - 2 + t,
                        y + h + t,
                        z - 2 + t,
                        w + 4 - 2 * t,
                        1,
                        d + 4 - 2 * t,
                        24,
                    )
            elif r == 75:
                for t in range(0, w, 4):
                    box(x + t, y - 3 - (t // 4) % 2, z, 3, 5, 1, 75)
                box(x, y - 2, z + d - 2, w, 2, 2, 27)
                box(x, y + h - 1, z, w, 1, 1, 49)
            elif min(w, d) <= 12 and h >= 8:

                def frame(u, v, l, k, mat):
                    if w > d:
                        box(x + u, y + v, z - 1, l, k, d + 2, mat)
                    else:
                        box(x - 1, y + v, z + u, w + 2, k, l, mat)

                width = max(w, d)
                if r == 76:
                    for v in (2, h - 4):
                        frame(0, v, width, 2, 13)
                    frame(width - 5, h // 2, 3, 3, 24)
                    for u in range(1, width, 8):
                        frame(u, 0, 1, h, 49)
                else:
                    for u in (0, width - 2):
                        frame(u, 0, 2, h, 47)
                    for v in (0, h - 2):
                        frame(-1, v, width + 2, 2, 47)
                    frame(width // 2, 0, 1, h, 27)
                    frame(0, h * 2 // 3, width, 1, 27)
                    frame(-2, h, width + 4, 1, 49)
                    frame(width // 2 - 2, h - 2, 4, 3, 14)
                    frame(-2, -2, width + 4, 2, 47)
                    if r == 44 and width >= 20 and (x + z) % 3 == 0:
                        for u in range(2, width - 2, 4):
                            frame(u, 1, 2, 2, 84 if u % 8 == 2 else 76)
                    if width >= 12:
                        for u in (-5, width + 1):
                            frame(u, 0, 4, h, 49)
                            for v in range(1, h, 5):
                                frame(u, v, 4, 1, 85)
                        frame(2, -4, 3, 2, 47)
                        frame(width - 5, -4, 3, 2, 47)


def build(job):
    p, lo, hi = job
    x, y, z = offset = tuple(8 * t for t in p)
    area = world[x + 1 : x + 11, y + 9 : y + 19, z + 1 : z + 11]
    ref = micro[lo:hi]
    base = area[1:9, 1:9, 1:9].copy()
    base[np.isin(base, ignore)] = 0
    landmarks = [
        ((368.5, 10, 205), (9, 10, 11)),
        ((300.5, 10, 194), (25, 32, 24)),
        ((346.5, 10, 193.5), (10, 6.5, 10)),
    ]
    bounds = [
        (np.array(a) * 32 - np.array(offset) * 32, np.array(b) * 32)
        for a, b in landmarks
    ]
    near = any((a < 256).all() and (a + b > 0).all() for a, b in bounds)
    if (
        near
        or len(ref)
        or (y >= 0 and np.isin(area, roof + stone + wood + (23,)).any())
    ):
        g = base.repeat(32, 0).repeat(32, 1).repeat(32, 2)
        if len(ref):
            i, j, k, u, m = ref.T
            view = g.reshape(64, 4, 64, 4, 64, 4)
            view[
                i % 8 * 8 + u % 8, :, j % 8 * 8 + u // 8 % 8, :, k % 8 * 8 + u // 64, :
            ] = np.where(np.isin(m, ignore), 0, m)[:, None, None, None]
        refine(g, area, offset, ref)
        if near:
            for a, b in bounds:
                if (a < 256).all() and (a + b > 0).all():
                    g[
                        tuple(slice(max(0, int(t)), int(t + n)) for t, n in zip(a, b))
                    ] = 0
            runs = hero[
                (hero[:, 0] < (x + 8) * 32)
                & (hero[:, 3] > x * 32)
                & (hero[:, 1] // 256 == p[1])
                & (hero[:, 2] // 256 == p[2])
            ]
            for i, j, k, e, m in runs.tolist():
                g[max(0, i - x * 32) : e - x * 32, j % 256, k % 256] = m
        blocks = (
            g.transpose(2, 1, 0)
            .reshape(16, 16, 16, 16, 16, 16)
            .transpose(0, 2, 4, 1, 3, 5)
            .reshape(4096, 4096)
        )
        vals = blocks.max(1)
        varying = np.flatnonzero(vals != blocks.min(1))
        solids = np.count_nonzero(g)
        step = 1
    else:
        g = base
        vals = g.transpose(2, 1, 0).repeat(2, 0).repeat(2, 1).repeat(2, 2).ravel()
        varying = []
        solids = np.count_nonzero(g) * 32768
        step = 32
    if not solids:
        return
    faces = []
    for axis in range(3):
        for end in (0, -1):
            face = g.transpose(axis, (axis + 2) % 3, (axis + 1) % 3)[end]
            if step > 1:
                face = face.repeat(step, 0).repeat(step, 1)
            faces.append(np.packbits(face != 0, axis=1, bitorder="little").tobytes())
    groups = []
    if len(varying):
        vals[varying] = 0
        rows = (
            blocks[varying]
            .reshape(-1, 4, 4, 4, 4, 4, 4)
            .transpose(0, 1, 3, 5, 2, 4, 6)
            .reshape(-1, 64, 64)
        )
        coarse = (rows.min(2) == rows.max(2)).all(1)
        groups = [
            (varying[coarse], rows[coarse, :, 0]),
            (varying[~coarse], blocks[varying[~coarse]]),
        ]
    ids = np.flatnonzero(vals)
    parts = [np.column_stack([ids, vals[ids]]).astype("<u2").tobytes()]
    counts = [len(ids), 0, 0]
    for n, (indices, values) in enumerate(groups, 1):
        counts[n] = len(indices)
        parts.append(np.column_stack([indices, values]).astype("<u2").tobytes())
    data = struct.pack("<3H", *counts) + b"".join(parts)
    return p, counts, solids, zs.ZstdCompressor(1).compress(data), faces


def pack(ix, out_dir):
    jobs = [
        ((i // 480, i // 60 % 8 - 1, i % 60), ix[i], ix[i + 1]) for i in range(38400)
    ]
    chunks = {}
    stats = np.zeros(4, np.int64)
    with ProcessPoolExecutor(10, initializer=setup) as pool:
        for n, result in enumerate(pool.map(build, jobs, chunksize=12)):
            if n % 2000 == 0:
                print(n, len(chunks), flush=True)
            if result:
                p, counts, solids, data, faces = result
                chunks[p] = data, faces
                stats += counts + [solids]
    tiles = Counter()
    blank = bytes(8192)
    compressor = zs.ZstdCompressor(6)
    raw = 0
    with open(out_dir / "fine32.vxf32", "wb") as out:
        out.write(struct.pack("<4sI4Q", b"VXF1", len(chunks), *stats))
        for p, (data, faces) in chunks.items():
            halo = []
            for i in range(6):
                q = list(p)
                q[i // 2] += 1 if i % 2 else -1
                neighbor = chunks.get(tuple(q))
                halo.append(neighbor[1][i ^ 1] if neighbor else blank)
            payload = zs.ZstdDecompressor().decompress(data) + b"".join(halo)
            raw += len(payload)
            packed = compressor.compress(payload)
            tiles[tuple(i // 8 for i in p)] += len(packed)
            out.write(struct.pack("<3iII", *p, len(payload), len(packed)))
            out.write(packed)
    report = dict(
        chunks=len(chunks),
        counts=stats.tolist(),
        raw=raw,
        compressed=sum(tiles.values()),
        tiles=len(tiles),
        peak=tiles.most_common(1),
    )
    print(report)
    data = (out_dir / "fine32.vxf32").read_bytes()
    report.update(
        version=hashlib.sha256(data).hexdigest()[:16],
        bytes=len(data),
        chunk_count=len(chunks),
        format="VXF1",
        chunk_m=8,
    )
    (out_dir / "fine32_manifest.json").write_text(json.dumps(report, indent=2))
