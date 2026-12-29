"""WSL 离线作者入口。读取原始 VCTY、VXPD 和三个地标的 X 游程。"""

import argparse
import hashlib
import json
import struct
import subprocess
from pathlib import Path
import numpy as np
import vxpd

ROOT = Path(".demo/observe/ortutol-fine32")
ROOF = (48, 52, 24)


def slope(at):
    axes = ((1, 0), (-1, 0), (0, 1), (0, -1))
    if at(0, 1, 0):
        return None
    for dx, dz in axes:
        if at(dx, 1, dz) in ROOF:
            return dx, dz
    for dx, dz in axes:
        if at(dx, -1, dz) in ROOF and not at(dx, 0, dz):
            return -dx, -dz


def roof_steps(dx, dz):
    return {
        x + 8 * y + 64 * z
        for z in range(8)
        for x in range(8)
        for y in range(1 + dx * x + dz * z + (7 if dx + dz < 0 else 0))
    }


def city(folder):
    data = (folder / "city.vxcity").read_bytes()
    magic, ver, w, d, b, t, n = struct.unpack_from("<4sI5i", data)
    assert (magic, ver, w, d, b, t) == (b"VCTY", 1, 640, 480, -8, 56)
    grid = np.zeros((644, 76, 484), np.uint8)
    for x, z, lo, hi, m in struct.iter_unpack("<4hH", data[28 : 28 + 10 * n]):
        grid[x + 2, lo + 10 : hi + 10, z + 2] = m
    terrain = grid[2:-2, 2:66, 2:-2].copy()
    catalog = vxpd.PrefabCatalog()
    for p in sorted((folder / "prefabs").glob("*.vxpd")):
        raw = p.read_bytes()
        assert hashlib.sha256(raw).hexdigest() == p.stem
        dec = vxpd.decode_vxpd(raw)
        dec.pop("version")
        catalog.register(vxpd.PrefabDef(p.stem, "city", sha256_hex=p.stem, **dec))
    (count,) = struct.unpack_from("<I", data, 28 + 10 * n)
    records = data[32 + 10 * n :]
    assert len(records) == 45 * count and count == 1460
    micro = []
    for sha, x, y, z, o in struct.iter_unpack("<32siiiB", records):
        cells, mac = catalog.expand(catalog.by_hex[sha.hex()], (x, y, z), o)
        for (i, j, k), m in mac.items():
            grid[i + 2, j + 10, k + 2] = m
        micro.extend(
            (i // 8, j // 8, k // 8, i % 8 + 8 * (j % 8) + 64 * (k % 8), m)
            for (i, j, k), m in cells.items()
        )
    print(
        "placements",
        count,
        "micro",
        len(micro),
        "spawn",
        np.flatnonzero(grid[366, :, 202]) - 10,
    )
    return grid, np.array(micro, dtype=np.int32), terrain


def fine(grid, micro, runs, out):
    import encode_fine32

    np.save(ROOT / "macro", grid)
    np.save(ROOT / "hero", np.fromfile(runs, "<u2").reshape(-1, 5))
    key = (micro[:, 0] // 8 * 8 + micro[:, 1] // 8 + 1) * 60 + micro[:, 2] // 8
    order = key.argsort(kind="stable")
    np.save(ROOT / "micro", micro[order])
    encode_fine32.pack(np.searchsorted(key[order], np.arange(38401)), out)


def landscape(terrain):
    # 延拓原海岸地表，北侧入海，另外三侧平滑接入草坡。
    x, z = np.ogrid[-192:832, -256:768]
    ix, iz = np.clip(x, 0, 639), np.clip(z, 0, 479)
    dist = np.hypot(x - ix, z - iz)
    blend = np.clip(dist / 56, 0, 1)
    blend = blend**2 * (3 - 2 * blend)
    solid = (terrain != 0) & (terrain != 21)
    height = 55 - np.argmax(solid[:, ::-1, :], axis=1)
    edge = height[ix, iz]
    hills = 7 + 2.5 * np.sin(x / 33) + 2 * np.cos(z / 39) + 1.5 * np.cos((x + z) / 21)
    sea = -5 + np.cos(x / 33) + np.sin(z / 26)
    target = np.where(z < -10, sea, hills)
    h = np.rint(edge + (target - edge) * blend).astype(int)
    grid = np.zeros((1024, 128, 1024), np.uint8)
    for y in range(-8, h.max() + 1):
        cover = np.where(h <= 2, 10, np.where(h == y, 1, 7))
        grid[:, 64 + y, :] = np.where(
            h >= y, np.where(h - y >= 3, 11, cover), 21 if y <= 0 else 0
        )
    return grid


def canonical(grid, micro, terrain, out):
    volume = landscape(terrain)
    volume[192:832, 56:120, 256:736] = grid[2:-2, 2:66, 2:-2]
    # 仅在空宏格中补斜面，保留原屋顶实心基座及既有门窗。
    details = {}
    for x, y, z, u, m in micro.tolist():
        details.setdefault((x, y, z), {})[u] = m
    slopes = 0
    for a, b, c in np.argwhere(np.isin(grid, ROOF)).tolist():
        key = (a - 2, b - 9, c - 2)
        if grid[a, b + 1, c] or key in details:
            continue
        direction = slope(lambda i, j, k: grid[a + i, b + j, c + k])
        if direction:
            details[key] = dict.fromkeys(roof_steps(*direction), int(grid[a, b, c]))
            slopes += 1
    print("roof slopes", slopes, "refined cells", len(details))
    assert slopes > 0 and volume[556, 73, 456] != 0 and not volume[556, 74:, 456].any()
    regions = {}
    for (x, y, z), slots in sorted(details.items()):
        assert not volume[x + 192, y + 64, z + 256]
        region = x // 64, y // 64, z // 64
        i = 1 + x % 64 + 66 * (1 + y % 64 + 66 * (1 + z % 64))
        row = (
            struct.pack("<IH", i, len(slots))
            + np.array(sorted(slots.items()), "<u2").tobytes()
        )
        regions.setdefault(region, bytearray()).extend(row)
    stamp = hashlib.sha256(volume.tobytes())
    staging = ROOT / "bake"
    staging.mkdir(exist_ok=True)
    with (staging / "details").open("wb") as f:
        for p, data in sorted(regions.items()):
            row = struct.pack("<3iI", *p, len(data)) + data
            stamp.update(row)
            f.write(row)
    (staging / "stats.json").write_text(
        json.dumps(
            dict(
                version=stamp.hexdigest()[:16],
                roof_slopes=slopes,
                refined_cells=len(details),
                city_tiles=160,
                placements=1460,
            )
        )
    )
    # ZYX 连续布局。跨区 halo 直接从同一全局数组取，世界外按有界契约填充。
    arr = volume.transpose(2, 1, 0).copy()
    for level in range(6):
        origin = np.array([-256, -64, -192]) // (2**level)
        low = origin // 64
        high = (origin + arr.shape + 63) // 64
        padded = np.pad(
            arr,
            np.stack(
                [origin - low * 64 + 1, high * 64 - origin - arr.shape + 1], axis=1
            ),
        )
        with (staging / f"L{level}").open("wb") as f:
            for coord in np.ndindex(tuple(high - low)):
                z, y, x = low + coord
                f.write(struct.pack("<3i", x, y, z))
                block = padded[tuple(slice(i * 64, i * 64 + 66) for i in coord)]
                f.write(block.astype("<u4" if level else "<u2").tobytes())
        print("L", level, high - low)
        if level == 5:
            break
        # 相同八元组只请求一次 Reducer，下一层存字典下标，零下标固定为空气。
        z, y, x = np.array(arr.shape) // 2
        groups = (
            arr.reshape(z, 2, y, 2, x, 2).transpose(0, 2, 4, 1, 3, 5).reshape(-1, 8)
        )
        keys = np.ascontiguousarray(groups).view(f"V{8*arr.itemsize}").ravel()
        table, index = np.unique(keys, return_inverse=True)
        assert not table[0].tobytes().strip(b"\0")
        table.view(arr.dtype).astype("<u4").tofile(staging / f"octants{level+1}")
        arr = index.reshape(z, y, x).astype("<u4")
    subprocess.run(
        ["mix", "run", "--no-start", str(Path(__file__).with_name("bake.exs"))],
        check=True,
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--city",
        type=Path,
        default=Path("/mnt/d/hemifuture/Voxim/Content/TestOnly/CapitalCity/Ortutol"),
    )
    parser.add_argument(
        "--runs",
        type=Path,
        default=Path(
            "../../Voxim/voxel-highdetail-showcase/Saved/Tests/VoxelHighDetailShowcase/orig_ultra/runs.bin"
        ),
    )
    parser.add_argument("--part", choices=["fine", "world", "both"], default="both")
    args = parser.parse_args()
    out = ROOT / "world_data"
    out.mkdir(parents=True, exist_ok=True)
    grid, micro, terrain = city(args.city)
    if args.part != "world":
        fine(grid, micro, args.runs, out)
    if args.part != "fine":
        canonical(grid, micro, terrain, out)
