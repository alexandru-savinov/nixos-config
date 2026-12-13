# Write the sancta-soc-page outcome stamp for vigil's file `age` contract.
# mtime = now after a clean run, epoch + 1s after any other outcome.
#
# Same shape as sancta-doctrine-guard-stamp.sh (see its header): the stamp is
# touched in place, and success is the conjunction of all three systemd
# variables; anything else, including an unset value, counts as failure.
set -euo pipefail

stamp="${SANCTA_SOC_STAMP:?SANCTA_SOC_STAMP is required}"

# Whatever else happens, an earlier green stamp must not outlive a run that
# did not stamp (full disk or inodes): if the new mtime cannot be written, the
# stamp is invalidated (epoch + 1s), and if even that fails it is removed
# (vigil reads a missing file as unreadable, never as green). The script
# still exits non-zero.
invalidate() {
  touch -d @1 -- "$stamp" && return 0
  rm -f -- "$stamp" || true
  return 1
}

if [ "${SERVICE_RESULT:-}" = success ] && [ "${EXIT_CODE:-}" = exited ] && [ "${EXIT_STATUS:-}" = 0 ]; then
  if ! touch -- "$stamp"; then
    invalidate || true
    exit 1
  fi
else
  invalidate || exit 1
fi
