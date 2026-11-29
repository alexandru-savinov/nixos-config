{ pkgs }:
let
  tools = import ../hosts/sancta-choir/sancta-inbox-tools.nix {
    inherit pkgs;
    inbox = "@INBOX@";
    writerInbox = "@INBOX@";
    hookUser = "@HOOK_USER@";
  };
in
pkgs.runCommand "sancta-inbox-tests"
{
  nativeBuildInputs = [ pkgs.python3 pkgs.coreutils pkgs.bash ];
} ''
  PYTHONDONTWRITEBYTECODE=1 python3 ${./sancta-inbox.py} ${../hosts/sancta-choir/sancta-inbox.py} \
    ${../docs/runbooks/sancta-acked-inbox.md} \
    ${pkgs.lib.getExe tools.write} ${pkgs.lib.getExe tools.mark} \
    ${pkgs.lib.getExe tools.hook} ${pkgs.lib.getExe tools.ack} ${pkgs.lib.getExe tools.status} \
    ${pkgs.lib.getExe tools.cleanup}
  PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -v -s ${../scripts/sancta-inbox}
  touch "$out"
''
