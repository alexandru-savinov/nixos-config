{ config
, lib
, pkgs
, ...
}:

let
  cfg = config.services.host-github-credential;
  launcher = import ./host-github-credential-launcher.nix {
    inherit pkgs;
    account = cfg.user;
    credential = config.age.secrets.${cfg.secretName}.path;
  };
  etcPath = "host-github-credential/${cfg.user}/gh";
  gitInclude = pkgs.writeText "host-github-credential.gitconfig" ''
    # ~/.gitconfig and repository-local config can add helpers after this reset.
    [credential "https://github.com"]
      helper =
      helper = ${cfg.launcherPath} auth git-credential
  '';
in
{
  options.services.host-github-credential = {
    enable = lib.mkEnableOption "an agenix-backed GitHub credential for one account";

    user = lib.mkOption {
      type = lib.types.str;
      description = "Local account that owns and uses the credential.";
    };

    secretName = lib.mkOption {
      type = lib.types.str;
      description = "Name of the agenix secret.";
    };

    file = lib.mkOption {
      type = lib.types.path;
      description = "Path to the age-encrypted GitHub credential.";
    };

    launcherPath = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.*");
      readOnly = true;
      default = if cfg.enable then "/etc/${etcPath}" else null;
      defaultText = lib.literalExpression "null";
      description = "Stable absolute path for the I-22 probe, timers, and other noninteractive managed gh calls.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.user != "root" && builtins.hasAttr cfg.user config.users.users;
        message = "services.host-github-credential.user must name a declared non-root user.";
      }
    ];

    age.secrets.${cfg.secretName} = {
      inherit (cfg) file;
      owner = cfg.user;
      group = config.users.users.${cfg.user}.group;
      mode = "0400";
    };

    environment.etc.${etcPath}.source = lib.getExe launcher;

    home-manager.users.${cfg.user} = {
      home.packages = [ (lib.hiPrio launcher) ];
      programs.git = {
        enable = true;
        includes = lib.mkAfter [{ path = gitInclude; }];
      };
    };
  };
}
