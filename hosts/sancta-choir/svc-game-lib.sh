# Checks shared by svc-game.sh (the service, which only reads the pin) and svc-game-pin.sh
# (the command, the only writer of the pin). Sourced; needs bash, coreutils and jq.
# EXPECT_OWNER is for the tests; the units never set it, so the owner must be root.

# jq keeps only the last of two equal object keys, so a repeated key could hide a second value.
# This walks the token stream instead (jq --stream -n) and fails on any key seen twice in one object.
no_repeated_keys='
  reduce inputs as $e ({seen: {}, open: {}};
    ($e[0]) as $p
    | if ($e | length) == 2 then
        reduce range(0; $p | length) as $i (.;
          ($p[:$i] | tojson) as $c | $p[$i] as $k
          | if .open[$c] == [$k] then .
            elif (.seen[$c] // {}) | has($k | tostring) then error("repeated key")
            else .seen[$c] += {($k | tostring): true}
              | .open[$c] = (if $i < ($p | length) - 1 then [$k] else null end)
            end)
      else
        ($p[:-1] | tojson) as $c
        | del(.seen[$c]) | del(.open[$c])
        | if ($p | length) > 1 then .open[$p[:-2] | tojson] = null else . end
      end)
  | empty'

# jq definitions for the strict JSON files: exact fields and types, \A..\z so no newline passes.
strict_defs='
  def only($k): type == "object" and keys == ($k | sort);
  def hex($n): type == "string" and test("\\A[0-9a-f]{\($n)}\\z");
  def len: type == "number" and . > 0 and . == floor and . < 1e12;
  def pin: only(["sha256", "length"]) and (.sha256 | hex(64)) and (.length | len);
  def flat: "\(.sha256) \(.length | floor)";'

# strict_json FILTER: read one JSON value from stdin and print FILTER's result. Fails on more
# than 4096 bytes or one value, on a NUL byte (bash would drop it), on a repeated key, and when
# FILTER yields false, null, nothing or an error.
strict_json() {
  local raw json size out
  raw=$(head -c 4097 | base64 -w0) || return 1
  size=$(base64 -d <<< "$raw" | wc -c) || return 1
  [ "$size" -le 4096 ] && [ "$(base64 -d <<< "$raw" | tr -d '\0' | wc -c)" -eq "$size" ] || return 1
  json=$(base64 -d <<< "$raw") || return 1
  jq -n --stream "$no_repeated_keys" <<< "$json" >/dev/null 2>&1 || return 1
  # Captured: jq prints a false before it fails.
  out=$(jq -ser "$strict_defs if length == 1 then .[0] | ($1) else false end" <<< "$json" 2>/dev/null) || return 1
  printf '%s\n' "$out"
}

# The checks set check_error and return 1.
check_error=
check_dir() { # DIR
  local own
  if [ -L "$1" ]; then check_error="directory is a symlink"; return 1; fi
  if ! [ -d "$1" ]; then check_error="directory missing or invalid"; return 1; fi
  own=$(stat -c '%u %a' -- "$1") || { check_error="cannot stat directory"; return 1; }
  [ "$own" = "${EXPECT_OWNER:-0} 700" ] \
    || { check_error="directory must be root-owned mode 0700, is $own"; return 1; }
}
check_file() { # FILE
  local own
  if [ -L "$1" ]; then check_error="file is a symlink"; return 1; fi
  if ! [ -f "$1" ]; then check_error="file missing"; return 1; fi
  own=$(stat -c '%u %a' -- "$1") || { check_error="cannot stat file"; return 1; }
  [ "$own" = "${EXPECT_OWNER:-0} 400" ] \
    || { check_error="file must be root-owned mode 0400, is $own"; return 1; }
}
# check_game DIR SHA LEN: DIR/SHA.html is exactly the pinned file.
check_game() {
  local f="$1/$2.html" size got
  check_dir "$1" && check_file "$f" || return 1
  size=$(stat -c %s -- "$f") || { check_error="cannot stat file"; return 1; }
  [ "$size" = "$3" ] || { check_error="length $size, pinned $3"; return 1; }
  got=$(sha256sum -- "$f" | cut -d' ' -f1) || { check_error="cannot hash file"; return 1; }
  [ "$got" = "$2" ] || { check_error="sha256 differs from the pin"; return 1; }
}
# read_state FILE FILTER: a small root-only JSON file in a root-only directory; prints FILTER's result.
read_state() {
  check_dir "${1%/*}" && check_file "$1" || return 1
  strict_json "$2" < "$1"
}
# read_pin FILE: sets PIN_SHA and PIN_LEN.
read_pin() {
  local out
  PIN_SHA=; PIN_LEN=
  if ! { check_dir "${1%/*}" && check_file "$1"; }; then check_error="pin $check_error"; return 1; fi
  out=$(read_state "$1" 'if pin then flat else false end') || { check_error="pin file is malformed"; return 1; }
  PIN_SHA=${out% *}; PIN_LEN=${out#* }
}
