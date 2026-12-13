#!/usr/bin/env bash
set -euo pipefail

# Sync docker/9router-models.json from live upstream 9Router/OpenCode free model list.
# Adapted from https://github.com/gitricko/.minions/blob/main/scripts/sync-9router-models.sh
#
# Modes:
#   bash scripts/sync-9router-models.sh              # --check (default)
#   bash scripts/sync-9router-models.sh --dry-run    # show diff, don't write
#   bash scripts/sync-9router-models.sh --check      # exit non-zero if drift
#   bash scripts/sync-9router-models.sh --write      # regenerate from upstream

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."

JSON_FILE="docker/9router-models.json"
UPSTREAM_URL="https://opencode.ai/zen/v1/models"

TMPFILE="$(mktemp /tmp/9router-upstream.XXXXXX.json)"
trap 'rm -f "$TMPFILE"' EXIT

if curl -fsS "$UPSTREAM_URL" -o "$TMPFILE" 2>/dev/null; then
  FETCHED=1
else
  FETCHED=0
  echo "ERROR: Could not fetch upstream model list from $UPSTREAM_URL" >&2
  exit 2
fi

MODE="${1:---check}"

python3 - "$JSON_FILE" "$TMPFILE" "$MODE" <<'PY'
import json, sys

json_file, tmpfile, mode = sys.argv[1], sys.argv[2], sys.argv[3]

with open(json_file) as f:
    current = json.load(f)
with open(tmpfile) as f:
    upstream = json.load(f)

upstream_ids = [
    m['id'] for m in upstream.get('data', [])
    if m.get('id', '').endswith('-free') or m.get('id', '').endswith('-contributor-free')
]

excluded = current.get('excluded', [])
excluded_ids = set()
for e in excluded:
    eid = e['id']
    excluded_ids.add(eid)
    excluded_ids.add(eid.replace('oc/', ''))
    excluded_ids.add('oc/' + eid)

def is_excluded(bare):
    return bare in excluded_ids or ('oc/' + bare) in excluded_ids

new_models = ['oc/' + i for i in upstream_ids if not is_excluded(i)]

current_models = current.get('models', [])
current_set, new_set = set(current_models), set(new_models)
dead = [m for m in current_models if m not in new_set]
missing = [m for m in new_models if m not in current_set]

if mode in ('--dry-run','dry-run'):
    print(f'Current:  {len(current_models)}')
    print(f'Upstream: {len(new_models)} (after exclusions)')
    print('Dead (remove):')
    for m in dead: print(f'  - {m}')
    print('Missing (add):')
    for m in missing: print(f'  + {m}')
    sys.exit(0)

if mode in ('--check','check'):
    if not dead and not missing:
        print(f'OK: {json_file} in sync ({len(current_models)} models, {len(excluded)} excluded)')
        sys.exit(0)
    print(f'DRIFT: {json_file} ({len(current_models)} -> {len(new_models)})')
    for m in dead: print(f'  - {m}')
    for m in missing: print(f'  + {m}')
    print('Run: bash scripts/sync-9router-models.sh --write')
    sys.exit(1)

if mode in ('--write','write'):
    new_data = dict(current)
    new_data['models'] = new_models
    with open(json_file, 'w') as f:
        json.dump(new_data, f, indent=2)
        f.write('\n')
    print(f'OK: wrote {json_file} ({len(new_models)} models)')
    for m in dead: print(f'  - {m}')
    for m in missing: print(f'  + {m}')
    sys.exit(0)

print(f'Unknown mode: {mode}', file=sys.stderr)
sys.exit(2)
PY
