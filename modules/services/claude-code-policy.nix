# Machine-wide rules for every Claude Code session on a host, whatever its
# account or permission mode. They sit in the managed layer, which outranks
# user, project and command-line settings and which a session cannot rewrite.
#
# A drop-in file of its own, so a host can use it with or without
# claude-code-managed-settings.nix (Claude Code merges the two; lists add up).
#
#   - Only the organization's mods and the built-in ones load.
#   - The file tools do not read secret material. Shell commands that name such
#     a path are refused too where Claude Code recognises them; file ownership
#     stays the real boundary for everything else a shell can do.
#
# tests/claude-code-policy-vm.nix runs the real program against these rules.
{ config, lib, ... }:

let
  cfg = config.services.claudeCodePolicy;
in
{
  options.services.claudeCodePolicy = {
    enable = lib.mkEnableOption "the machine-wide Claude Code policy file";

    secretPaths = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "(/|~/).+");
      default = [
        "/run/agenix/**"
        "/run/agenix.d/**"
        "/etc/shadow"
        "/etc/ssh/ssh_host_*_key"
        "~/.ssh/id_*"
        "~/.claude/.credentials.json"
      ];
      description = "Absolute or home-relative paths (gitignore patterns) that Claude Code must not read.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."claude-code/managed-settings.d/20-policy.json".text = builtins.toJSON {
      pluginConfigs."cc-plugin-sec-default@builtin".options.allowManagedModsOnly = true;
      # In a rule, "//" starts an absolute path; one slash would be relative.
      permissions.deny = map (p: "Read(${lib.optionalString (lib.hasPrefix "/" p) "/"}${p})") cfg.secretPaths;
    };
  };
}
