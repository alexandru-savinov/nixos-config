{ runCommandCC, python3, cacert }:

let
  python = python3.withPackages (ps: [ ps.pycurl ]);
in
runCommandCC "errorflow-alert" { } ''
  mkdir -p "$out/bin"
  "$CC" -std=c11 -Wall -Wextra -Werror -D_GNU_SOURCE -D_DARWIN_C_SOURCE \
    -DSUBMIT="\"$out/bin/errorflow-alert-submit\"" ${./gate.c} \
    -o "$out/bin/errorflow-alert-gate"
  substitute ${./relay.py} relay.py --replace-fail '@caBundle@' '${cacert}/etc/ssl/certs/ca-bundle.crt'
  for name in errorflow-alert-submit errorflow-alert-send; do
    {
      printf '%s\n' '#!${python}/bin/python3 -I'
      cat relay.py
    } > "$out/bin/$name"
    chmod 0555 "$out/bin/$name"
  done
''
