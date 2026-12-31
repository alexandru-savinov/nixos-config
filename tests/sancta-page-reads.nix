{ pkgs, worker }:

pkgs.runCommand "sancta-page-reads"
{
  nativeBuildInputs = [ pkgs.python3 ];
  passthru = { inherit (worker) environment; };
}
  ''
    python3 -I -B ${./sancta-page-reads.py} \
      ${worker.environment.CLAUDE_BIN} \
      ${pkgs.writeText "arguments.json" worker.environment.CLAUDE_ARGS_JSON}
    touch "$out"
  ''
