#!/usr/bin/env bash
# Runs scripts/advisory-check-ha-components.py against small synthetic Home
# Assistant source trees: how the Platform enum is imported (relative level),
# and that an enum member the generator cannot read fails instead of being
# skipped.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GEN="${REPO_ROOT}/scripts/advisory-check-ha-components.py"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

# make_tree DIR IMPORT_LINE ENUM_BODY: a minimal HA source tree.
make_tree() {
  local d="$1" import_line="$2" enum_body="$3"
  mkdir -p "${d}/homeassistant/generated" "${d}/homeassistant/components/demo"
  cat > "${d}/homeassistant/const.py" <<EOF
${import_line}

MAJOR_VERSION = 2025
MINOR_VERSION = 11
PATCH_VERSION = "3"

Platform = EntityPlatforms
EOF
  cat > "${d}/homeassistant/bootstrap.py" <<'EOF'
CORE_INTEGRATIONS = {"homeassistant"}
DEFAULT_INTEGRATIONS = {"backup"}
EOF
  cat > "${d}/homeassistant/generated/entity_platforms.py" <<EOF
"""Generated."""

from enum import StrEnum


class EntityPlatforms(StrEnum):
    """Available entity platforms."""

${enum_body}
EOF
  printf '{"domain": "demo", "dependencies": ["http"]}\n' > "${d}/homeassistant/components/demo/manifest.json"
}

plain='    SENSOR = "sensor"
    SWITCH = "switch"'

# 1. The import as HA writes it (relative, level 1).
t1="$(mktemp -d)"
make_tree "$t1" "from .generated.entity_platforms import EntityPlatforms" "$plain"
out="$(python3 -I "$GEN" "$t1")" || fail "relative import: generator failed"
[[ "$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(",".join(json.load(sys.stdin)["platforms"]))')" == "sensor,switch" ]] \
  || fail "relative import: wrong platforms: ${out}"

# 2. An absolute import (level 0) resolves from the source root.
t2="$(mktemp -d)"
make_tree "$t2" "from homeassistant.generated.entity_platforms import EntityPlatforms" "$plain"
out="$(python3 -I "$GEN" "$t2" 2>&1)" || fail "absolute import: generator failed: ${out}"
[[ "$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(",".join(json.load(sys.stdin)["platforms"]))')" == "sensor,switch" ]] \
  || fail "absolute import: wrong platforms: ${out}"

# 3. A parent-relative import (level 2) resolves one package up.
t3="$(mktemp -d)"
make_tree "$t3" "from ..homeassistant.generated.entity_platforms import EntityPlatforms" "$plain"
out="$(python3 -I "$GEN" "$t3" 2>&1)" || fail "level-2 import: generator failed: ${out}"
[[ "$(printf '%s' "$out" | python3 -I -c 'import json,sys; print(",".join(json.load(sys.stdin)["platforms"]))')" == "sensor,switch" ]] \
  || fail "level-2 import: wrong platforms: ${out}"

# 4. An annotated member (or any member the generator cannot read) fails.
t4="$(mktemp -d)"
make_tree "$t4" "from .generated.entity_platforms import EntityPlatforms" "${plain}
    WEATHER: str = \"weather\""
if out="$(python3 -I "$GEN" "$t4" 2>&1)"; then
  fail "annotated member: generator succeeded with a partial list: ${out}"
fi
[[ "$out" == *"WEATHER"* ]] || fail "annotated member: message does not name the member: ${out}"

printf 'PASS: all advisory-check-ha-components tests passed\n'
