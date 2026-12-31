# Machine-wide rules for every Claude Code session on a host, whatever its
# account or permission mode. They sit in the managed layer, which outranks
# user, project and command-line settings and which a session that is not root
# cannot rewrite.
#
# A drop-in file of its own, so a host can use it with or without
# claude-code-managed-settings.nix (Claude Code merges the two; lists add up).
#
#   - Only the organization's mods and the built-in ones load.
#   - The file tools refuse the listed paths. Shell commands that name such a
#     path are refused too where Claude Code recognises them; file ownership
#     stays the real boundary for everything else a shell can do.
#   - The file tools do not change the files a host lists as protected.
#
# tests/claude-code-policy-vm.nix runs the real program against these rules.
{ config, lib, ... }:

let
  cfg = config.services.claudeCodePolicy;

  # On every host: secrets as deployed, the copies units make of them at run
  # time, what a process was started with, and the files Claude Code keeps its
  # own logins and server settings in, with their backups. What belongs to an
  # account is named in any folder, so it holds for the other accounts too. A new unit that writes a secret outside its
  # own state directory belongs here too; the VM test then asks for a probe.
  basePaths = [
    "/run/agenix/**"
    "/run/agenix.d/**"
    "/run/credentials/**"
    "/run/gatus/**"
    "/run/n8n/**"
    "/run/n8n-setup/**"
    "/run/open-webui/**"
    "/run/open-webui-setup/**"
    "/run/sancta-worker/**"
    "/run/unifi-mcp/**"
    "/run/vigil-contracts/**"
    "/tmp/n8n-community-packages-cookies.*"
    "/var/lib/crowdsec/state/local_api_credentials.yaml*"
    "/proc/**/environ"
    "/proc/**/cmdline"
    "/etc/shadow"
    "/etc/ssh/ssh_host_*_key"
    # Public halves (.pub) included: the rules cannot leave them out. A session
    # that needs one can ask `ssh-add -L` or `ssh-keygen -y`.
    "/**/.ssh/id_*"
    "/**/.local/state/agt-zmx/**"
    "/**/.claude.json*"
    "/**/.credentials.json*"
    "/**/.claude/backups/**"
  ];
in
{
  options.services.claudeCodePolicy = {
    enable = lib.mkEnableOption "the machine-wide Claude Code policy file";

    extraSecretPaths = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "(/|~/).+");
      default = [ ];
      description = "Absolute or home-relative paths (gitignore patterns) that Claude Code must not read, on top of the module's own list.";
    };

    protectedFiles = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/.+");
      default = [ ];
      description = "Absolute paths (gitignore patterns) that Claude Code must not change.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."claude-code/managed-settings.d/20-policy.json".text = builtins.toJSON {
      pluginConfigs."cc-plugin-sec-default@builtin".options.allowManagedModsOnly = true;
      # In a rule, "//" starts an absolute path; one slash would be relative.
      permissions.deny =
        map (p: "Read(${lib.optionalString (lib.hasPrefix "/" p) "/"}${p})") (basePaths ++ cfg.extraSecretPaths)
        ++ map (p: "Edit(/${p})") cfg.protectedFiles;
    };
  };
}
