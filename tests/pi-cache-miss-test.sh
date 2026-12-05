#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
script="$repo/scripts/pi-cache-miss.sh"
baseline=false
if [[ ${1:-} == --baseline ]]; then
  baseline=true
  script=${2:?pass the original pi-cache-miss.sh}
elif [[ $# -gt 0 ]]; then
  script=$1
fi

work=$(mktemp -d)
trap 'find "$work" -xdev -delete' EXIT
export PI_TEST_WORK=$work
mkdir "$work/bin"
unset PI_CACHE_NIX_WRAP PI_CACHE_TARGET_QUERY PI_CACHE_NARINFO_PROBE

# One graph in both Nix wire formats. Fixed-output path recorded by
# nix eval on a source.tar.gz derivation with this hash and flat mode.
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys

work = Path(sys.argv[1])
names = {
    "top": "nixos-system-rpi5",
    "kernel": "linux_rpi-bcm2712-6.12",
    "fw": "raspberrypi-firmware-1.2",
    "config": "linux-config-6.12",
    "initrd": "initrd-6.12",
    "modules": "linux_rpi-bcm2712-6.12-modules",
    "fetch": "source.tar.gz",
}
drvs, paths = {}, {}
for number, (key, name) in enumerate(names.items(), 1):
    drvs[key] = f"/nix/store/{number:032d}-{name}.drv"
    paths[key] = f"/nix/store/{number + 10:032d}-{name}"
paths.update(
    fetch="/nix/store/zr2xzsz88g5ilxw52v3ihld3cpf7vin1-source.tar.gz",
    dev=f"/nix/store/{30:032d}-{names['kernel']}-dev",
    boot=f"/nix/store/{31:032d}-{names['top']}-boot",
)
inputs = {
    "top": {"kernel": ["out"], "fw": ["out"], "initrd": ["out"], "modules": ["out"]},
    "kernel": {"config": ["out"], "fetch": ["out"]},
    "initrd": {"modules": ["out"]},
    "modules": {"kernel": ["out"]},
}
flat, modern = {}, {}
for key, drv in drvs.items():
    outputs = {"out": {"path": paths[key]}}
    if key == "kernel":
        outputs["dev"] = {"path": paths["dev"]}
    if key == "top":
        outputs["boot"] = {"path": paths["boot"]}
    if key == "fetch":
        outputs["out"].update(
            method="flat", hashAlgo="sha256",
            hash="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        )
    deps = {drvs[k]: wanted for k, wanted in inputs.get(key, {}).items()}
    flat[drv] = {"outputs": outputs, "inputDrvs": deps, "inputSrcs": []}
    modern_outputs = {out: {"path": meta["path"].split("/")[-1]} for out, meta in outputs.items()}
    if key == "fetch":
        modern_outputs["out"] = {
            "method": "flat", "hash": "sha256-ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="
        }
    modern[drv.split("/")[-1]] = {
        "name": names[key], "version": 4, "outputs": modern_outputs,
        "inputs": {"srcs": [], "drvs": {
            d.split("/")[-1]: {"outputs": wanted, "dynamicOutputs": {}}
            for d, wanted in deps.items()
        }},
    }

def save(name, obj):
    (work / name).write_text(json.dumps(obj))

save("flat.json", flat)
save("modern.json", {"version": 4, "derivations": modern})
late = modern[drvs["modules"].split("/")[-1]]["inputs"]["drvs"]
late[drvs["kernel"].split("/")[-1]]["outputs"] = ["dev"]
save("late-output.json", {"version": 4, "derivations": modern})
# Keep the old names as extraneous records so checking the entire JSON map
# instead of the toplevel's reachable closure cannot pass the sentinel case.
for key, replacement in [("kernel", "renamed-kernel"), ("fw", "renamed-firmware")]:
    old = drvs[key].split("/")[-1]
    new = old.replace(names[key], replacement)
    modern[new] = dict(modern[old], name=replacement)
    for consumer in ("top", "modules"):
        deps = modern[drvs[consumer].split("/")[-1]]["inputs"]["drvs"]
        if old in deps:
            deps[new] = deps.pop(old)
save("renamed.json", {"version": 4, "derivations": modern})
(work / "paths.sh").write_text("".join(f"{key}={path}\n" for key, path in paths.items()))
(work / "drvs.sh").write_text("".join(f"{key}_drv={path}\n" for key, path in drvs.items()))
PY
# shellcheck disable=SC1091
source "$work/paths.sh"
# shellcheck disable=SC1091
source "$work/drvs.sh"

# The shim's shebang is the running bash: /usr/bin/env is absent in the Nix sandbox.
printf '#!%s\n' "$BASH" >"$work/bin/stub"
cat >>"$work/bin/stub" <<'EOF_STUB'
set -euo pipefail
work=$PI_TEST_WORK
# shellcheck disable=SC1091
source "$work/drvs.sh"
command=${0##*/}
printf '%s %s\n' "$command" "$*" >>"$work/log"
print_invalid() {
  [[ ${PI_TARGET_FAIL:-0} == 0 ]] || exit 255
  for path in "$@"; do
    if ! grep -Fxq "$path" "$work/valid"; then printf '%s\n' "$path"; fi
  done
}

case "$command ${1:-}" in
  'nix eval')
    case "$*" in
      *config.nix.settings.substituters)
        echo '["https://cache.nixos.org","https://nixos-raspberrypi.cachix.org"]' ;;
      *config.nix.settings\ *)
        echo '{"subs":["https://cache.nixos.org","https://nixos-raspberrypi.cachix.org"],"keys":[]}' ;;
      *config.system.build.toplevel.drvPath) echo "$top_drv" ;;
      *) exit 88 ;;
    esac ;;
  'nix derivation')
    [[ $2 == show ]]
    shift 2
    if [[ $1 == --recursive && $2 == "$top_drv" ]]; then
      cat "$work/$PI_FIXTURE.json"
    else
      jq --arg paths "$*" '. as $all | reduce ($paths | split(" "))[] as $p ({}; .[$p] = $all[$p])' \
        "$work/flat.json"
    fi ;;
  'nix build')
    # The old planner sees the caller's store; the user's vendor cache is
    # ignored by its untrusted daemon. This path is only used by the baseline.
    [[ $2 == --dry-run ]]
    built=("$top_drv" "$initrd_drv" "$modules_drv")
    if [[ $PI_CALLER == cold ]]; then
      built+=("$kernel_drv" "$fetch_drv")
      if [[ $PI_SCENARIO == cached ]]; then built+=("$config_drv"); fi
    fi
    printf 'these %s derivations will be built:\n' "${#built[@]}" >&2
    printf '  %s\n' "${built[@]}" >&2
    ;;
  'nix-store --query')
    [[ $2 == --requisites && $3 == "$top_drv" ]]
    jq -r 'keys[]' "$work/flat.json" ;;
  'ssh -o')
    [[ $# -eq 6 && $2 == BatchMode=yes && $3 == -o && $4 == ConnectTimeout=10 && $5 == root@rpi5 ]]
    read -ra remote <<<"$6"
    [[ ${remote[*]:0:3} == 'nix-store --check-validity --print-invalid' ]]
    print_invalid "${remote[@]:3}" ;;
  target\ *)
    [[ $1 == rpi5 ]]
    shift
    print_invalid "$@" ;;
  curl\ *|probe\ *)
    if [[ $command == curl ]]; then
      url=${!#}
      sub=${url%/*}
      hash=${url##*/}
      hash=${hash%.narinfo}
    else
      hash=${1##*/}
      hash=${hash%%-*}
      sub=$2
    fi
    code=$(awk -v h="$hash" -v s="$sub" '$1 == h && $2 == s { print $3; exit }' "$work/codes")
    [[ $code != timeout ]] || exit 28
    printf '%s\n' "${code:-404}" ;;
  # GNU wc has no leading padding for redirected counts. Match the old
  # script's Linux runner so it reaches the planner on macOS as well.
  'wc -l') awk 'END { print NR }' ;;
  *) echo "unexpected command: $command $*" >&2; exit 89 ;;
esac
EOF_STUB
chmod +x "$work/bin/stub"
for name in nix nix-store ssh curl probe target wc; do ln -s stub "$work/bin/$name"; done
export PATH="$work/bin:$PATH"
public=https://cache.nixos.org
vendor=https://nixos-raspberrypi.cachix.org

code() {
  local basename=${1##*/}
  printf '%s %s %s\n' "${basename%%-*}" "$2" "$3" >>"$work/codes"
}

scenario() {
  export PI_FIXTURE=$1 PI_SCENARIO=$2 PI_CALLER=$3
  : >"$work/codes"
  : >"$work/valid"
  code "$boot" "$public" 200
  code "$fw" "$public" 200
  if [[ $PI_SCENARIO == cached ]]; then
    code "$kernel" "$vendor" 200
    code "$dev" "$vendor" 200
  else
    code "$config" "$public" 200
  fi
}

invoke() {
  local host=$1
  shift
  rm -f "$work/md" "$work/gh"
  : >"$work/log"
  rc=0
  bash "$script" --markdown "$work/md" --github-output "$work/gh" "$host" "$@" \
    >"$work/stdout" 2>"$work/stderr" || rc=$?
}

fail() {
  echo "FAIL: $*" >&2
  cat "$work/stderr" "$work/md" "$work/gh" "$work/log" >&2
  exit 1
}

verdict() {
  if grep -Fxq 'failed=true' "$work/gh"; then echo INCOMPLETE
  elif grep -Fxq 'miss=true' "$work/gh"; then echo MISS
  else echo OK
  fi
}

assert_result() {
  local expected=$1 headline=$2 exit_code
  case "$expected" in OK) exit_code=0 ;; MISS) exit_code=1 ;; INCOMPLETE) exit_code=2 ;; esac
  [[ $rc == "$exit_code" && $(verdict) == "$expected" ]] || fail "expected $expected/$exit_code, got $(verdict)/$rc"
  grep -Fxq "### Raspberry Pi cache check ($headline)" "$work/md" || fail "expected mode headline $headline"
  grep -Eq "^\\*\\*$expected\\*\\* — " "$work/md" || fail "expected overall $expected"
  if [[ $expected == INCOMPLETE ]]; then
    grep -Fxq 'miss=false' "$work/gh" || fail "incomplete result emitted a miss"
  fi
  if grep -Eq '^(nix (build|path-info|store)|nix-store )' "$work/log"; then
    fail "consulted the caller store for output validity or a build plan"
  fi
  if [[ $headline == "$fresh" ]] && grep -Eq '^(ssh|target) ' "$work/log"; then
    fail "fresh mode consulted a target store"
  fi
}

probe_count() {
  local basename=${1##*/}
  awk -v hash="${basename%%-*}" '$1 ~ /^(curl|probe)$/ && index($0, hash) { count++ }
    END { print count+0 }' "$work/log"
}

emit_red() {
  local observed=$1 expected=$2 row=$3
  [[ $observed != "$expected" ]] || fail "baseline unexpectedly passed row $row"
  printf 'RED row %s (origin/main): expected %s, observed %s\n' "$row" "$expected" "$observed"
}

fresh='fresh: blank Pi from caches'
target_mode='target: rpi5 store'

# 1. A warm caller's local kernel cannot hide a fresh miss. A missing
# fixed-output source is planned as a cheap fetch, even in version 4 JSON.
scenario modern miss warm
invoke rpi5
if $baseline; then
  emit_red "$(verdict)" MISS 1
else
  assert_result MISS "$fresh"
  grep -Fq '1 heavy, 3 other, 1 fetch.' "$work/md" || fail "wrong heavy/cheap/fetch counts"
  [[ $(probe_count "$fetch") == 2 ]] || fail "fixed-output path was not reconstructed"
  echo 'PASS row 1: warm caller, uncached kernel'
fi

# 2. linux-config can be 404 on every cache because the cached kernel
# consumer prunes it. The dev output also is not wanted by any consumer.
scenario flat cached cold
invoke rpi5
if $baseline; then
  emit_red "$(verdict)" OK 2
  grep -Fq "${config_drv##*/}" "$work/md" || fail "baseline did not flag linux-config"
else
  assert_result OK "$fresh"
  [[ $(probe_count "$config") == 0 && $(probe_count "$dev") == 0 ]] || fail "probed a pruned input or unwanted output"
  echo 'PASS row 2: cached kernel prunes linux-config'
fi

if ! $baseline; then
  # 3. Only target mode uses the Pi's validity result. Exercise both the
  # injected command and the default read-only SSH command with stubs.
  scenario modern miss warm
  printf '%s\n' "$kernel" >"$work/valid"
  PI_CACHE_TARGET_QUERY="$work/bin/target" invoke rpi5-full --mode target
  assert_result OK "$target_mode"
  grep -q '^target rpi5 ' "$work/log" || fail "target validity override was not used"
  [[ $(probe_count "$kernel") == 0 ]] || fail "probed an already valid path"
  invoke rpi5 --mode target
  assert_result OK "$target_mode"
  grep -q '^ssh -o BatchMode=yes .* root@rpi5 nix-store --check-validity --print-invalid ' "$work/log" || fail "expected read-only SSH"
  PI_TARGET_FAIL=1 PI_CACHE_TARGET_QUERY="$work/bin/target" invoke rpi5 --mode target
  assert_result INCOMPLETE "$target_mode"
  code "$top" "$public" 200
  PI_TARGET_FAIL=1 PI_CACHE_TARGET_QUERY="$work/bin/target" invoke rpi5 --mode target
  assert_result OK "$target_mode"
  scenario modern miss warm
  printf '%s\n' "$kernel" >"$work/valid"
  PI_CACHE_TARGET_QUERY="$work/bin/target" invoke rpi5-full
  assert_result MISS "$fresh"
  echo 'PASS row 3: target has the kernel, fresh does not'

  # 4. A transient error on a needed path never becomes a miss. A
  # different wanted output can still require a known build and descent.
  for error in 503 timeout; do
    scenario modern miss cold
    code "$kernel" "$vendor" "$error"
    PI_CACHE_NARINFO_PROBE="$work/bin/probe" invoke rpi5
    assert_result INCOMPLETE "$fresh"
    [[ $(probe_count "$kernel") == 2 && $(probe_count "$config") == 0 ]] || fail "unknown output did not prune inputs"
  done
  scenario modern cached cold
  code "$kernel" "$public" 503
  invoke rpi5
  assert_result OK "$fresh"
  scenario modern miss cold
  : >"$work/codes"
  code "$boot" "$vendor" 503
  invoke rpi5
  assert_result INCOMPLETE "$fresh"
  [[ $(probe_count "$kernel") == 2 ]] || fail "missing sibling output should still cause descent"
  echo 'PASS row 4: HTTP 503, timeout, and unknown alongside confirmed builds'

  # 5. The guard still runs when the toplevel can be substituted.
  scenario renamed cached warm
  code "$top" "$public" 200
  invoke rpi5
  assert_result INCOMPLETE "$fresh"
  grep -Fq 'No kernel derivation matched' "$work/md" || fail "missing kernel sentinel diagnostic"
  grep -Fq 'No firmware derivation matched' "$work/md" || fail "missing firmware sentinel diagnostic"
  echo 'PASS row 5: missing kernel and firmware names in the reachable closure'

  # 6. Cheap kernel modules and initrd can be built. The shared kernel
  # output is probed once, including when a later consumer wants dev.
  scenario modern cached cold
  invoke rpi5
  assert_result OK "$fresh"
  grep -Fq '3 planned build(s), 0 heavy, 3 other, 0 fetch.' "$work/md" || fail "expected only toplevel, initrd and modules"
  [[ $(probe_count "$kernel") == 2 && $(probe_count "$modules") == 2 ]] || fail "shared outputs were probed twice"
  PI_FIXTURE=late-output invoke rpi5
  assert_result OK "$fresh"
  [[ $(probe_count "$dev") == 2 && $(probe_count "$kernel") == 2 ]] || fail "later wanted output was ignored or repeated"
  : >"$work/codes"
  code "$boot" "$public" 200
  code "$fw" "$public" 200
  code "$kernel" "$vendor" 200
  code "$config" "$public" 200
  PI_FIXTURE=late-output invoke rpi5
  assert_result MISS "$fresh"
  [[ $(probe_count "$config") == 1 ]] || fail "later missing output did not cause descent"
  echo 'PASS row 6: only cheap assembly builds, with shared and late wanted outputs'
fi

# 7. Hold every input constant while changing only the caller's store.
scenario modern miss warm
invoke rpi5
warm=$(verdict)
cp "$work/md" "$work/warm.md"
export PI_CALLER=cold
invoke rpi5
cold=$(verdict)
if $baseline; then
  [[ $warm == OK && $cold == MISS ]] || fail "expected baseline warm OK / cold MISS, got $warm / $cold"
  emit_red "$warm / $cold" 'identical verdicts' 7
else
  assert_result MISS "$fresh"
  [[ $warm == "$cold" ]] && cmp -s "$work/md" "$work/warm.md" || fail "caller warmth changed the result"
  echo 'PASS row 7: warm and cold callers get identical results'
fi
