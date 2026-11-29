import importlib.util
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

spec = importlib.util.spec_from_file_location('coverage_probe', Path(__file__).resolve().parents[1] / 'check-kuma-coverage.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class CoverageTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 11, 29, 20, tzinfo=timezone.utc)
        self.boot = (self.now - timedelta(seconds=60)).timestamp()

    def row(self, seconds, status=1):
        return {'time': (self.now - timedelta(seconds=seconds)).replace(tzinfo=None).isoformat(), 'status': status}

    def test_current_success_passes(self):
        module.validate([self.row(10)], self.now, self.boot, 90)

    def test_stale_success_does_not_bridge_a_monitoring_gap(self):
        with self.assertRaises(ValueError):
            module.validate([self.row(100)], self.now, self.boot - 1000, 90)

    def test_success_before_reboot_is_not_post_boot_evidence(self):
        with self.assertRaises(ValueError):
            module.validate([self.row(70)], self.now, self.boot, 90)

    def test_down_and_future_rows_fail(self):
        for row in [self.row(10, 0), self.row(-10)]:
            with self.assertRaises(ValueError):
                module.validate([row], self.now, self.boot, 90)
