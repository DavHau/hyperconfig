import os
import unittest

import numpy as np

from dub_stages import accent_shift


class AccentShift(unittest.TestCase):
    def test_german_vector_ships(self):
        v = accent_shift.vector("de")
        self.assertIsNotNone(v, "accent_shift_de.npy is packaged")
        self.assertEqual(v.shape, (1280,), "one value per T2S model dimension")
        self.assertTrue(np.all(np.isfinite(v)))
        self.assertGreater(float(np.linalg.norm(v)), 1.0, "not an empty vector")

    def test_unknown_language(self):
        self.assertIsNone(accent_shift.vector("xx"))
        self.assertFalse(os.path.exists(accent_shift.path("xx")))

    def test_build_is_the_mean_difference(self):
        class M:
            def semantic(self, p):
                return p

            def condition(self, s):
                import types
                a = np.array(s, np.float64)
                return types.SimpleNamespace(reshape=lambda *_: types.SimpleNamespace(
                    cpu=lambda: types.SimpleNamespace(numpy=lambda: a)))
        v = accent_shift.build(M(), [[2.0, 4.0], [4.0, 6.0]], [[1.0, 1.0]])
        self.assertEqual(v.tolist(), [2.0, 4.0])
        self.assertEqual(v.dtype, np.float32)


if __name__ == "__main__":
    unittest.main()
