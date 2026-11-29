#!/usr/bin/env python3
"""Exercise the real Alloy stages with synthetic data and no network sender."""
import argparse
import os
import shutil
import signal
import socket
import subprocess
import tempfile
from pathlib import Path


def check(binary, source):
    stages = source.read_text().split('loki.process "auth" {', 1)[1].split('loki.source.journal "maintenance"', 1)[0]
    assert stages.rstrip().endswith('}')
    stages = 'loki.process "auth" {' + stages
    stages = stages.replace('loki.write.host.receiver', 'loki.echo.test.receiver')
    folder = Path(tempfile.mkdtemp(prefix='alloy-redaction-'))
    folder.chmod(0o755)
    process = None
    try:
        fixtures = folder / 'synthetic.log'
        fixtures.write_text('R13_COMMAND COMMAND=synthetic-command-content --token=synthetic-command-token\n'
                            'R13_SECOND password=synthetic-password token=synthetic-token api_key=synthetic-api-key\n'
                            'R13_AUTH Authorization: Bearer synthetic-bearer\n')
        fixtures.chmod(0o644)
        config = folder / 'test.alloy'
        config.write_text('logging { level = "info" }\n' + stages + '\n' +
                          'loki.echo "test" {}\n' +
                          'loki.source.file "test" {\n  targets = [{__path__ = ' + repr(str(fixtures)).replace("'", '"') + '}]\n  forward_to = [loki.process.auth.receiver]\n}\n')
        config.chmod(0o644)
        storage = folder / 'state'
        storage.mkdir(mode=0o700)
        prefix = []
        if os.geteuid() == 0:
            os.chown(storage, 65534, 65534)
            prefix = ['runuser', '-u', 'nobody', '--']
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            port = listener.getsockname()[1]
        args = [*prefix, str(binary.resolve()), 'run', '--disable-reporting', '--server.http.listen-addr=127.0.0.1:' + str(port), '--storage.path=' + str(storage), str(config)]
        process = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        try:
            output, errors = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            output, errors = process.communicate(timeout=8)
        combined = output + errors
        assert all(marker in combined for marker in [b'R13_COMMAND', b'R13_SECOND', b'R13_AUTH']), 'fixture_markers_missing'
        assert all(word not in combined for word in [b'synthetic-command-content', b'synthetic-command-token', b'synthetic-password', b'synthetic-token', b'synthetic-api-key', b'synthetic-bearer']), 'sensitive_fixture_survived'
        assert b'COMMAND=[redacted]' in combined, 'sudo_mask_missing'
    finally:
        if process is not None and process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        shutil.rmtree(folder)
    print('Real non-root Alloy: sudo command and credential fixtures redacted; no network sender')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--config', type=Path, default=Path(__file__).resolve().parents[1] / 'infra/logging/alloy/host-auth.alloy')
    args = parser.parse_args()
    try:
        check(args.binary, args.config)
    except Exception as error:
        kind = str(error) if isinstance(error, AssertionError) else type(error).__name__
        raise SystemExit('Alloy redaction integration failed: ' + kind + '; raw fixture output withheld') from None
