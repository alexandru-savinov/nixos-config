{ pkgs
, account
, credential
, gh ? pkgs.lib.getExe pkgs.gh
, id ? pkgs.lib.getExe' pkgs.coreutils "id"
}:

let
  inherit (pkgs) lib;
  # Linux starts the entry point without a dynamic loader or its environment.
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  stdenv = if isLinux then pkgs.pkgsStatic.stdenv else pkgs.stdenv;
  configDir = pkgs.writeTextDir "config.yml" ''
    version: "1"
    git_protocol: https
    prompt: disabled
    pager: cat
    aliases: {}
  '';
  bindings = {
    BASH = lib.getExe pkgs.bash;
    LAUNCHER_SCRIPT = "${./host-github-credential.sh}";
    GH = gh;
    ID = id;
    ACCOUNT = account;
    CREDENTIAL = credential;
    CONFIG_DIR = toString configDir;
    PINNED_PATH = lib.makeBinPath [ pkgs.git pkgs.coreutils ];
    REFUSE_COMMAND = lib.getExe' pkgs.coreutils "false";
  };
in
stdenv.mkDerivation {
  pname = "host-github-credential-launcher";
  version = "1";
  src = ./host-github-credential-launcher.c;
  dontUnpack = true;
  buildPhase = ''
    runHook preBuild
    "$CC" -std=c11 -Wall -Wextra -Werror ${lib.optionalString isLinux "-static "}${lib.escapeShellArgs (lib.mapAttrsToList (name: value: "-D${name}=${builtins.toJSON value}") bindings)} "$src" -o gh
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    install -m755 gh "$out/bin/gh"
    runHook postInstall
  '';
  passthru = { inherit configDir gh credential; };
  meta.mainProgram = "gh";
}
