#!/usr/bin/env python3 -I
"""The committed icon drawings match scripts/make-icon.py (run: python3 -I scripts/test_make_icon.py).

Rerun `python3 scripts/make-icon.py` after changing the drawing, so the .icns and the web PNGs follow."""
import importlib.util, os, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
spec = importlib.util.spec_from_file_location("make_icon", os.path.join(HERE, "make-icon.py"))
mi = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mi)


def committed(rel):
    with open(os.path.join(ROOT, rel)) as f:
        return f.read()


class CommittedIcons(unittest.TestCase):
    def test_drawings_are_current(self):
        self.assertEqual(committed("assets/icon/app.svg"), mi.mac_icon())
        self.assertEqual(committed("assets/icon/app-small.svg"), mi.mac_icon(small=True))
        self.assertEqual(committed("assets/icon/full-bleed.svg"), mi.full_bleed())
        self.assertEqual(committed("web/icon.svg"), mi.favicon())

    def test_rendered_files_exist(self):
        for rel in ("assets/AppIcon.icns", "web/icon-192.png", "web/icon-512.png", "web/apple-touch-icon.png"):
            self.assertGreater(os.path.getsize(os.path.join(ROOT, rel)), 1000, rel)

    def test_shape_is_closed_and_inside_the_body(self):
        d = mi.continuous_rect(0, 0, mi.BODY, mi.BODY, 184)
        self.assertTrue(d.startswith("M") and d.endswith("Z"))
        nums = [float(n) for n in d.replace("M", " ").replace("L", " ").replace("C", " ").replace("Z", " ").split()]
        self.assertGreaterEqual(min(nums), 0)
        self.assertLessEqual(max(nums), mi.BODY)


if __name__ == "__main__":
    unittest.main()
