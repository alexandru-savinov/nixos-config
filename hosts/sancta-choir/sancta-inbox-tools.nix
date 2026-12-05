{ pkgs, inbox, writerInbox, hookUser ? "sancta" }:
let
  mkTool = action: directory: pkgs.writeScriptBin "sancta-inbox-${action}" ''
    #!${pkgs.python3}/bin/python3 -I
    ${builtins.readFile ./sancta-inbox.py}

    if __name__ == "__main__":
        sys.exit(main(Path(${builtins.toJSON directory}), "${action}", sys.argv[1:], ${builtins.toJSON hookUser}))
  '';
in
{
  write = mkTool "write" writerInbox;
  mark = mkTool "mark" inbox;
  cleanup = mkTool "cleanup" inbox;
  hook = mkTool "hook" inbox;
  ack = mkTool "ack" inbox;
  status = mkTool "status" inbox;
}
