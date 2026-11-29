import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class MonitoringRollbackTests(unittest.TestCase):
    def test_release_backup_excludes_private_state_and_rollback_preserves_it(self):
        source = (Path(__file__).resolve().parents[1] / "deploy.sh").read_text()
        functions = source.split("trap cleanup EXIT", 1)[0]
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            snippets = base / "live/infra/nginx/snippets"
            (snippets / "local").mkdir(parents=True)
            (snippets / "managed.conf").write_text("previous")
            private = snippets / "local/credential.conf"
            private.write_text("synthetic-private-state")
            private.chmod(0)
            script = functions + '''
ROOT_DIR="$TEST_BASE/live"
BACKUP_DIR="$TEST_BASE/backup"
backup_item infra/nginx/snippets
printf changed > "$ROOT_DIR/infra/nginx/snippets/managed.conf"
restore_item infra/nginx/snippets
'''
            try:
                result = subprocess.run(["bash", "-c", script], capture_output=True,
                                        env={**os.environ, "TEST_BASE": directory})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((snippets / "managed.conf").read_text(), "previous")
                self.assertTrue(private.is_file())
                self.assertFalse((base / "backup/infra/nginx/snippets/local").exists())
            finally:
                private.chmod(0o600)
            self.assertEqual(private.read_text(), "synthetic-private-state")

    def test_platform_replacement_refreshes_upstreams_after_healthy_services(self):
        source = (Path(__file__).resolve().parents[1] / "deploy.sh").read_text()
        functions = source.split("trap cleanup EXIT", 1)[0]
        with tempfile.TemporaryDirectory() as directory:
            calls = Path(directory) / "calls"
            script = functions + '''
PLATFORM_CONFIG_CHANGED=1
docker() { printf '%s\\n' "$*" >> "$CALLS"; }
restart_platform_services
'''
            result = subprocess.run(["bash", "-c", script], capture_output=True,
                                    env={**os.environ, "CALLS": str(calls)})
            self.assertEqual(result.returncode, 0, result.stderr)
            recorded = calls.read_text().splitlines()
            self.assertIn("--wait loki alloy", recorded[-3])
            self.assertTrue(recorded[-2].endswith("exec -T nginx nginx -t"))
            self.assertTrue(recorded[-1].endswith("exec -T nginx nginx -s reload"))

    def test_upstream_refresh_does_not_reload_invalid_configuration(self):
        source = (Path(__file__).resolve().parents[1] / "deploy.sh").read_text()
        functions = source.split("trap cleanup EXIT", 1)[0]
        script = functions + '''
PLATFORM_CONFIG_CHANGED=1
docker() {
  case "$*" in
    *"nginx nginx -t") return 9;;
    *"nginx nginx -s reload") echo unexpected-reload;;
  esac
}
if restart_platform_services; then exit 23; fi
'''
        result = subprocess.run(["bash", "-c", script], capture_output=True)
        self.assertEqual(result.returncode, 0)
        self.assertNotIn(b"unexpected-reload", result.stdout)

    def run_rollback(self, result):
        source = (Path(__file__).resolve().parents[1] / "deploy.sh").read_text()
        functions = source.split("trap cleanup EXIT", 1)[0]
        with tempfile.TemporaryDirectory() as directory:
            calls = Path(directory) / "calls"
            script = functions + '''
BACKUP_ITEMS=(first second)
restore_item() { printf 'restore %s\\n' "$1" >> "$CALLS"; }
docker() { :; }
restart_platform_services() { printf 'platform\\n' >> "$CALLS"; return "$PLATFORM_RESULT"; }
healthcheck() { printf 'health\\n' >> "$CALLS"; }
if rollback; then exit 0; else exit 23; fi
'''
            process = subprocess.run(
                ["bash", "-c", script], capture_output=True,
                env={**os.environ, "CALLS": str(calls), "PLATFORM_RESULT": str(result),
                     "GENESIS_INSTALL_HOST_INTEGRATION": "0"},
            )
            return process.returncode, calls.read_text().splitlines()

    def test_restores_monitoring_after_files_and_before_health(self):
        status, calls = self.run_rollback(0)
        self.assertEqual(status, 0)
        self.assertEqual(calls, ["restore first", "restore second", "platform", "health"])

    def test_platform_failure_prevents_successful_rollback(self):
        status, calls = self.run_rollback(1)
        self.assertEqual(status, 23)
        self.assertEqual(calls, ["restore first", "restore second", "platform"])
