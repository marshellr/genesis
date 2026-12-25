import runpy
import unittest
from pathlib import Path


candidate_image = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-prometheus-update.py"))["candidate_image"]


class PrometheusUpdateTests(unittest.TestCase):
    def setUp(self):
        self.old = "prom/prometheus:v3.13.5@sha256:" + "a" * 64
        self.new = "prom/prometheus:v3.17.0@sha256:" + "b" * 64
        self.before = f"services:\n  prometheus:\n    image: {self.old}\n    restart: unless-stopped\n"
        self.after = self.before.replace(self.old, self.new)

    def test_accepts_a_pinned_minor_update(self):
        self.assertEqual(candidate_image(self.before, self.after), self.new)

    def test_rejects_changes_to_other_settings(self):
        with self.assertRaisesRegex(ValueError, "only manifest change"):
            candidate_image(self.before, self.after.replace("unless-stopped", "always"))

    def test_rejects_a_major_update_downgrade_and_unpinned_version(self):
        for replacement in ("v4.0.0@sha256:" + "b" * 64, "v3.9.0@sha256:" + "b" * 64, "v3.17.0"):
            with self.subTest(replacement=replacement), self.assertRaises(ValueError):
                candidate_image(self.before, self.before.replace(self.old, "prom/prometheus:" + replacement))
