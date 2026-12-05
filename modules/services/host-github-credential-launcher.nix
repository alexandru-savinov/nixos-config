{ pkgs
, account
, credential
, gh ? null
, id ? pkgs.lib.getExe' pkgs.coreutils "id"
}:

let
  inherit (pkgs) lib;
  # Linux starts the entry point without a dynamic loader or its environment.
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  stdenv = if isLinux then pkgs.pkgsStatic.stdenv else pkgs.stdenv;
  # Build the validator into the same CLI so its parser and flag definitions
  # always match the binary that receives the PAT.
  managedGh = pkgs.gh.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./host-github-credential-git.patch ];
    patchFlags = (old.patchFlags or [ "-p1" ]) ++ [ "--fuzz=0" ];
    preBuild = (old.preBuild or "") + ''
      cp ${./host-github-credential-validate.go} internal/ghcmd/host_github_credential.go
      substituteInPlace cmd/gh/main.go \
        --replace-fail 'code := ghcmd.Main()' \
        'if os.Getenv("HOST_GITHUB_CREDENTIAL_VALIDATE") == "1" {
          os.Exit(ghcmd.ValidateManagedArgs(os.Args[1:]))
        }
        code := ghcmd.Main()'
    '';
  });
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
    GH = if gh == null then lib.getExe managedGh else gh;
    VALIDATOR = lib.getExe managedGh;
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
    "$CC" -std=c11 -Wall -Wextra -Werror ${lib.optionalString isLinux "-static "}${lib.escapeShellArgs (lib.mapAttrsToList (name: value: "-D${name}=${builtins.toJSON value}") bindings)} "-DLAUNCHER_PATH=\"$out/bin/gh\"" "$src" -o gh
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"
    install -m755 gh "$out/bin/gh"
    runHook postInstall
  '';
  passthru = { inherit configDir credential managedGh; gh = bindings.GH; };
  meta.mainProgram = "gh";
}
