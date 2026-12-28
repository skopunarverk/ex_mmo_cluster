import unittest
import numpy as np
import encode_fine32
from build_ortutol_world import roof_steps


class RoofTest(unittest.TestCase):
    def test_eight_steps(self):
        for dx, dz in [(1, 0), (0, 1), (-1, 0), (0, -1)]:
            slots = roof_steps(dx, dz)
            heights = [
                sum(
                    (i if dx else 0) + 8 * y + 64 * (0 if dx else i) in slots
                    for y in range(8)
                )
                for i in range(8)
            ]
            self.assertEqual(
                heights, list(range(1, 9) if dx + dz > 0 else range(8, 0, -1))
            )


    def test_fine_surface(self):
        # 模拟一米独立坡段，包含瓦垄，逐列与真实细化体素的最高面比较。
        for material in (24, 48, 52):
            grid = np.zeros((64, 96, 64), np.uint8)
            area = np.zeros((4, 4, 4), np.uint8)
            area[1, 1, 1] = material
            world = np.zeros((6, 14, 6), np.uint8)
            world[3, 11, 2] = material
            encode_fine32.world = world
            encode_fine32.refine(grid, area, (0, 0, 0), np.empty((0, 5), np.int32))
            heights = (grid[:32, :, :32] == material).sum(axis=1) - 32
            expected = 4 * (np.arange(32) // 4 + 1)
            self.assertLess(np.max(np.abs(heights - expected[:, None])) / 32, 0.06)


if __name__ == "__main__":
    unittest.main()
