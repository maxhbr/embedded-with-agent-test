#!/usr/bin/env bash
# Fetch the Espressif HAL binary blobs (WiFi/BT radio libraries).
#
# `west blobs fetch hal_espressif` is the canonical way to do this, but
# it fails in this environment with
#   ValueError: unknown fetcher for scheme "https"
# because the west build here has no git/https fetcher registered. The
# blobs are plain HTTP downloads listed in the HAL module's module.yml,
# so fetch them directly and verify each against its recorded sha256.
#
# Only needed once per workspace (the files live in modules/hal/espressif,
# which west manages and which is not tracked by this repo).
#
# Usage: scripts/fetch-wifi-blobs.sh [series ...]
#        scripts/fetch-wifi-blobs.sh esp32c6     # just this series
#        scripts/fetch-wifi-blobs.sh             # everything listed
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HAL="$REPO_ROOT/modules/hal/espressif"
MANIFEST="$HAL/zephyr/module.yml"

if [[ ! -f "$MANIFEST" ]]; then
	echo "fetch-wifi-blobs: $MANIFEST not found (run 'west update' first)" >&2
	exit 1
fi

python3 - "$MANIFEST" "$HAL" "$@" <<'PY'
import hashlib
import os
import re
import subprocess
import sys

manifest, hal = sys.argv[1], sys.argv[2]
series = set(sys.argv[3:])

blobs, cur = [], None
for line in open(manifest):
    m = re.match(r'\s*- path: *(.*)', line)
    if m:
        if cur:
            blobs.append(cur)
        cur = {'path': m.group(1).strip()}
        continue
    if cur is None:
        continue
    m = re.match(r'\s*url: *(.*)', line)
    if m:
        cur['url'] = m.group(1).strip()
    m = re.match(r'\s*sha256: *(.*)', line)
    if m:
        cur['sha256'] = m.group(1).strip()
if cur:
    blobs.append(cur)

todo = [b for b in blobs if b.get('url') and b.get('sha256')]
if series:
    todo = [b for b in todo
            if any(f'/{s}/' in b['path'] for s in series)]

print(f'{len(todo)} blobs to consider')
ok = skip = fail = 0
for b in todo:
    dest = os.path.join(hal, 'zephyr/blobs', b['path'])
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    if os.path.exists(dest):
        digest = hashlib.sha256(open(dest, 'rb').read()).hexdigest()
        if digest == b['sha256']:
            skip += 1
            continue
    subprocess.run(['curl', '-sL', '--max-time', '180', '-o', dest, b['url']],
                   check=False)
    digest = (hashlib.sha256(open(dest, 'rb').read()).hexdigest()
              if os.path.exists(dest) else '')
    if digest == b['sha256']:
        ok += 1
    else:
        fail += 1
        print(f'  FAILED {b["path"]}')

print(f'fetched={ok} already-present={skip} failed={fail}')
sys.exit(1 if fail else 0)
PY
