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
  # gh 2.106 (NixOS 26.11) builds the Git command with exec.CommandContext
  # where earlier releases used a commandContext helper; the patch context
  # differs only in that line. --fuzz=0 below fails the build on any other
  # drift.
  # gh 2.106 also changed factory.New and root.NewCmdRoot, so the validator
  # has a 2.106 variant that builds the root command the new way.
  ghBefore2106 = lib.versionOlder pkgs.gh.version "2.106.0";
  gitPatch =
    if ghBefore2106
    then ./host-github-credential-git.patch
    else ./host-github-credential-git-2.106.patch;
  validator =
    if ghBefore2106
    then ./host-github-credential-validate.go
    else ./host-github-credential-validate-2.106.go;
  managedGh = pkgs.gh.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ gitPatch ];
    patchFlags = (old.patchFlags or [ "-p1" ]) ++ [ "--fuzz=0" ];
    preBuild = (old.preBuild or "") + ''
      cp ${validator} internal/ghcmd/host_github_credential.go
      substituteInPlace cmd/gh/main.go \
        --replace-fail 'code := ghcmd.Main()' \
        'if os.Getenv("HOST_GITHUB_CREDENTIAL_VALIDATE") == "1" {
          os.Exit(ghcmd.ValidateManagedArgs(os.Args[1:]))
        }
        code := ghcmd.Main()'
    '';
  } // lib.optionalAttrs (!ghBefore2106) {
    # gh 2.106's package runs the upstream test suite (25.11's did not).
    # Running it here would compile and test gh on the deploy host itself,
    # where this patched gh is never cached; the suite runs in CI instead,
    # through upstreamTests below.
    doCheck = false;
  });
  # The upstream gh test suite for the patched binary, built by the
  # host-github-credential check in CI, never on a deploy host. The patch
  # makes AuthenticatedCommand require the managed launcher, so the suite
  # runs with an absolute launcher path set. The seven upstream tests that
  # assert the stock `gh auth git-credential` helper, which the patch
  # replaces, are skipped by exact name and replaced by managed counterparts
  # (tests/host-github-credential-git-policy-2.106_test.go); every other test
  # runs.
  upstreamTests = if ghBefore2106 then null else
  managedGh.overrideAttrs (_: {
    pname = "gh-upstream-tests";
    outputs = [ "out" ];
    doCheck = true;
    checkPhase = ''
      runHook preCheck
      export HOST_GITHUB_CREDENTIAL_LAUNCHER=/nonexistent/host-github-credential
      # Managed counterparts of the skipped tests (helper reset and scoping).
      cp ${../../tests/host-github-credential-git-policy-2.106_test.go} git/host_github_credential_policy_test.go
      go test -p "$NIX_BUILD_CORES" ./... -skip '^(${lib.concatStringsSep "|" [
        "TestClientAuthenticatedCommandScopesCredentialHelperToAllHosts"
        "TestClientAuthenticatedCommandScopesCredentialHelperToPattern"
        "TestClientAuthenticatedCommandDefaultsToGhOnPath"
        "TestClientFetchUsesAuthenticatedCommand"
        "TestClientPullUsesAuthenticatedFastForwardOnlyCommand"
        "TestClientPushUsesAuthenticatedUpstreamCommand"
        "TestClientCloneUsesHostScopedAuthenticatedCommand"
      ]})$'
      runHook postCheck
    '';
    installPhase = ''touch "$out"'';
    doInstallCheck = false;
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
  passthru = { inherit configDir credential managedGh upstreamTests; gh = bindings.GH; };
  meta.mainProgram = "gh";
}
