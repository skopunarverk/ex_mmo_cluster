"""逐块验收生产 FPack::Load 和 Mesh 的 VXF1 布局，不依赖运行中客户端。"""

import hashlib
import json
import struct
from pathlib import Path

import numpy as np
import zstandard as zs


def verify(root):
    manifest = json.loads((root / "fine32_manifest.json").read_text())
    raw = (root / "fine32.vxf32").read_bytes()
    assert len(raw) == manifest["bytes"]
    assert hashlib.sha256(raw).hexdigest()[:16] == manifest["version"]
    magic, count, *stats = struct.unpack_from("<4sI4Q", raw)
    assert magic == b"VXF1" and count == manifest["chunk_count"] > 0
    blocks = set()
    decoder = zs.ZstdDecompressor()
    cursor = 40
    totals = np.zeros(4, np.int64)
    for _ in range(count):
        x, y, z, size, length = struct.unpack_from("<3iII", raw, cursor)
        assert (x, y, z) not in blocks
        blocks.add((x, y, z))
        cursor += 20
        data = decoder.decompress(raw[cursor : cursor + length])
        cursor += length
        assert 49158 <= size == len(data) <= 49158 + 4096 * 8194
        counts = struct.unpack_from("<3H", data)
        assert sum(counts) <= 4096
        offset = 6
        ids = []
        for i, (n, width) in enumerate(zip(counts, (1, 64, 4096))):
            cells = np.frombuffer(data, "<u2", n * (width + 1), offset).reshape(
                n, width + 1
            )
            offset += cells.nbytes
            ids.extend(cells[:, 0].tolist())
            totals[i] += n
            totals[3] += np.count_nonzero(cells[:, 1:]) * (4096 // width)
        assert (
            size - offset == 6 * 8192 and len(set(ids)) == len(ids) and max(ids) < 4096
        )
    assert totals.tolist() == stats == manifest["counts"] and cursor == len(raw)
    groups = {(x // 2, y // 2, z // 2) for x, y, z in blocks}
    print("VXF1 OK", manifest["version"], len(raw), count, "16m groups", len(groups))


if __name__ == "__main__":
    verify(Path(".demo/observe/ortutol-fine32/world_data"))
