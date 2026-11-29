#!/usr/bin/env python3
"""Require fresh successful comparison probes, never infer uptime across a stale row."""
import argparse
import json
import os
import re
import sqlite3
import stat
import subprocess
from datetime import datetime, timezone
from pathlib import Path


def validate(rows, now, boot_epoch, maximum_age):
    if not rows:
        raise ValueError('Missing comparison probe')
    for row in rows:
        when = datetime.fromisoformat(row['time']).replace(tzinfo=timezone.utc)
        age = now.timestamp() - when.timestamp()
        if row['status'] != 1 or not 0 <= age <= maximum_age or when.timestamp() < boot_epoch:
            raise ValueError('Comparison probe is not fresh and healthy after this boot')


def data_directory(mount, volume=None):
    if mount['Type'] == 'volume':
        options = (volume or {}).get('Options') or {}
        if not volume or volume.get('Name') != mount.get('Name') or volume.get('Driver') != 'local' or options.get('type') != 'none' or options.get('o') != 'bind' or volume.get('Mountpoint') != mount['Source']:
            raise ValueError('Unexpected comparison volume')
        source = Path(options['device']).resolve(strict=True)
    elif mount['Type'] == 'bind':
        source = Path(mount['Source']).resolve(strict=True)
    else:
        raise ValueError('Unexpected comparison mount type')
    if not source.is_relative_to(Path('/projects')) or not source.is_dir():
        raise ValueError('Unexpected comparison data directory')
    return source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True)
    args = parser.parse_args()
    info = args.config.stat()
    if os.geteuid() != 0 or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 4096 or args.config.is_symlink():
        raise ValueError('Invalid private comparison configuration')
    config = json.loads(args.config.read_text())
    container = config['container']
    ids = config['monitor_ids']
    maximum_age = config.get('maximum_age_seconds', 90)
    if not re.fullmatch(r'[a-zA-Z0-9_.-]{1,100}', container) or not ids or len(ids) > 16 or len(set(ids)) != len(ids) or any(type(i) is not int or i < 1 for i in ids) or not 60 <= maximum_age <= 120:
        raise ValueError('Invalid comparison mapping')
    result = subprocess.run(['docker', 'inspect', container], capture_output=True, timeout=5, check=True)
    obj = json.loads(result.stdout)[0]
    mount = next(m for m in obj['Mounts'] if m['Destination'] == '/app/data')
    volume = None
    if mount['Type'] == 'volume':
        result = subprocess.run(['docker', 'volume', 'inspect', mount['Name']], capture_output=True, timeout=5, check=True)
        volume = json.loads(result.stdout)[0]
    source = data_directory(mount, volume)
    with sqlite3.connect('file:' + str(source / 'kuma.db') + '?mode=ro', uri=True) as db:
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA query_only=ON')
        db.execute('BEGIN')
        rows = [db.execute('SELECT time,status FROM heartbeat WHERE monitor_id=? ORDER BY time DESC LIMIT 1', (ident,)).fetchone() for ident in ids]
        if any(row is None for row in rows):
            raise ValueError('Missing comparison heartbeat')
        boot_epoch = float(next(line.split()[1] for line in Path('/proc/stat').read_text().splitlines() if line.startswith('btime ')))
        validate(rows, datetime.now(timezone.utc), boot_epoch, maximum_age)
    print(json.dumps({'fresh_successful_comparison_probes': len(rows), 'no_event_messages_read': True}))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, StopIteration, sqlite3.Error, subprocess.SubprocessError):
        raise SystemExit('Kuma comparison probes not yet fresh and healthy') from None
