{ pkgs }:
pkgs.runCommand "unifi-syslog-tests"
{
  nativeBuildInputs = [ pkgs.python3 ];
} ''
  export UNIFI_SYSLOG_SCRIPT=${../hosts/rpi5-full/unifi-syslog.py}
  export UNIFI_SYSLOG_FIXTURES=${./fixtures/unifi-syslog.txt}
  export PYTHONDONTWRITEBYTECODE=1
  python3 -W error::ResourceWarning ${./test_unifi_syslog.py}
  touch "$out"
''
