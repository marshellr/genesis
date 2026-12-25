#!/usr/bin/env python3
"""Accept only a digest-pinned, same-major upgrade of the Prometheus service."""

import re
import sys
from pathlib import Path


IMAGE = re.compile(
    r"(?m)^  prometheus:\n"
    r"    image: (prom/prometheus:v(\d+)\.(\d+)\.(\d+)@sha256:[0-9a-f]{64})$"
)


def candidate_image(before, after):
    previous = list(IMAGE.finditer(before))
    candidate = list(IMAGE.finditer(after))
    if len(previous) != 1 or len(candidate) != 1:
        raise ValueError("Expected exactly one pinned Prometheus service image in each manifest")
    old, new = previous[0], candidate[0]
    if before[:old.start(1)] != after[:new.start(1)] or before[old.end(1):] != after[new.end(1):]:
        raise ValueError("The Prometheus image reference must be the only manifest change")
    old_version, new_version = (tuple(map(int, match.groups()[1:])) for match in (old, new))
    if old_version[0] != new_version[0] or new_version <= old_version:
        raise ValueError("The candidate must be a newer patch or minor release")
    if old.group(1).partition("@")[2] == new.group(1).partition("@")[2]:
        raise ValueError("The candidate must pin the new image digest")
    return new.group(1)


def main():
    if len(sys.argv) != 3:
        sys.exit("Usage: check-prometheus-update.py BASE_COMPOSE CANDIDATE_COMPOSE")
    try:
        print(candidate_image(*(Path(name).read_text(encoding="utf-8") for name in sys.argv[1:])))
    except (OSError, ValueError) as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
