# Write the sancta-soc-page outcome stamp for vigil's file `age` contract.
# mtime = now after a clean run, epoch + 1s after any other outcome.
set -euo pipefail

stamp="${SANCTA_SOC_STAMP:?SANCTA_SOC_STAMP is required}"
tmp="$(mktemp "${stamp}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
chmod 0644 "$tmp"

if [[ "${SERVICE_RESULT:-}" == "success" && "${EXIT_CODE:-}" == "exited" && "${EXIT_STATUS:-}" == "0" ]]; then
  touch "$tmp"
else
  touch -d "@1" "$tmp"
fi

mv -f "$tmp" "$stamp"
