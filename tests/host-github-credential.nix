{ pkgs }:
let
  inherit (pkgs) lib;
  buildLauncher = args: import ../modules/services/host-github-credential-launcher.nix ({
    inherit pkgs;
    account = "fixture-account";
    credential = "./fixture-pat";
    id = fixtureId;
  } // args);
  fixtureId = pkgs.writeShellScript "host-github-credential-fixture-id" ''
    set -euo pipefail
    [[ $# == 3 && $1 == -u && $2 == -- && $3 == fixture-account ]]
    if [[ -e wrong-uid ]]; then
      printf '%s\n' "$((EUID + 1))"
    else
      printf '%s\n' "$EUID"
    fi
  '';
  mockGh = pkgs.writeShellScript "host-github-credential-mock-gh" ''
    set -euo pipefail
    check() {
      if ! "$@"; then
        printf 'mock gh assertion failed\n' > mock-error
        exit 97
      fi
    }

    read -r expected_home < passwd-home
    read -r expected_cwd < expected-cwd
    check test "$(pwd -P)" = "$expected_cwd"
    if [[ -e inspect-config ]]; then
      if [[ -v GH_TOKEN ]]; then
        printf 'present\n' > config-token
      else
        printf 'absent\n' > config-token
      fi
      exit 0
    fi
    if [[ -e inspect-helper-path ]]; then
      printf '%s\n' "''${HOST_GITHUB_CREDENTIAL_LAUNCHER-}" > helper-path
      exit 0
    fi
    if [[ ''${1-} == config || ( ''${1-} == --help=false && ''${2-} == config ) ]]; then
      check test ! -v GH_TOKEN
    else
      check test "''${GH_TOKEN-}" = fixture-token
    fi
    check test "''${GH_HOST-}" = github.com
    check test "$PATH" = ${lib.makeBinPath [ pkgs.git pkgs.coreutils ]}
    check test "$(command -v git)" = ${lib.getExe pkgs.git}
    check test "$(command -v cat)" = ${lib.getExe' pkgs.coreutils "cat"}
    check test "''${HOME-}" = "$expected_home"
    check test "''${GH_CONFIG_DIR-}" = ${realLauncher.configDir}
    check test "''${XDG_DATA_HOME-}" = "$GH_CONFIG_DIR"
    check test ! -w "$GH_CONFIG_DIR"
    check test ! -e "$GH_CONFIG_DIR/hosts.yml"
    check test ! -e "$XDG_DATA_HOME/gh/extensions"
    check test "''${TERM-}" = xterm-256color
    check test "''${COLORTERM-}" = truecolor
    check test "''${NO_COLOR-}" = 1
    check test "''${LANG-}" = POSIX
    check test "''${GH_PROMPT_DISABLED-}" = 1
    check test "''${GH_TELEMETRY-}" = 0
    check test "''${GH_PAGER-}" = cat
    check test "''${PAGER-}" = cat
    for var in BASH_ENV ENV GH_DEBUG GH_REPO GITHUB_TOKEN GIT_CONFIG_COUNT HTTPS_PROXY \
      GH_BROWSER VISUAL XDG_CONFIG_HOME LC_ALL HOST_GITHUB_CREDENTIAL_VALIDATE; do
      check test ! -v "$var"
    done

    if [[ -e expected-argv ]]; then
      mapfile -d "" -t expected < expected-argv
      check test "$#" = "''${#expected[@]}"
      for arg; do
        check test "$arg" = "''${expected[0]}"
        expected=("''${expected[@]:1}")
      done
      touch passed-argv
      exit 0
    fi

    case "$*" in
      'api user'|'api -i user'|'api --method=POST --input=- graphql'|\
      'auth status --hostname github.com'|\
      '--help=false pr view https://github.com/owner/repo/pull/1'|\
      'issue list -Rgithub.com/owner/repo'|'repo view owner/repo'|\
      'repo clone owner/repo -- --depth=1'|'run list'|\
      'workflow list'|'workflow view ci.yml'|'release view v1.2.3'|\
      'search repos fixture'|'config get git_protocol')
        printf '%s\n' "$*" >> calls
        ;;
      'pr create --title Fix the launcher --body-file pr-body.md')
        check test "$#" = 6
        check test "$4" = 'Fix the launcher'
        for var in GH_EDITOR GIT_EDITOR EDITOR BROWSER; do
          check test "''${!var}" = ${lib.getExe' pkgs.coreutils "false"}
          status=0
          "''${!var}" fixture-argument || status=$?
          check test "$status" = 1
        done
        check test ! -e ambient-program-ran
        printf '%s\n' "$*" >> calls
        ;;
      'auth git-credential get')
        printf '%s\n' "$*" >> calls
        mapfile -t request
        check test "''${#request[@]}" = 3
        check test "''${request[0]}" = protocol=https
        check test "''${request[1]}" = host=github.com
        check test -z "''${request[2]}"
        mode=valid
        if [[ -f gh-mode ]]; then read -r mode < gh-mode; fi
        case $mode in
          wrong-host) printf 'protocol=https\nhost=other.example\nusername=x-access-token\npassword=%s\n' "$GH_TOKEN" ;;
          missing-password) printf 'protocol=https\nhost=github.com\nusername=x-access-token\n' ;;
          wrong-password) printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=unexpected\n' ;;
          nul-byte) printf 'protocol=https\nhost=github.com\nusername=x-access-token\npass\0word=%s\n' "$GH_TOKEN" ;;
          valid|failed)
            printf 'protocol=https\nhost=github.com\nusername=x-access-token\npassword=%s\n' "$GH_TOKEN"
            if [[ $mode == failed ]]; then
              printf 'mock upstream diagnostic must be discarded\n' >&2
              exit 42
            fi
            ;;
          *) check false ;;
        esac
        ;;
      *) check false ;;
    esac
  '';
  mockLauncher = buildLauncher { gh = mockGh; };
  realLauncher = buildLauncher { };
  gitProbe = pkgs.writeShellScript "host-github-credential-git-probe" (builtins.readFile ./host-github-credential-git.sh);
  gitTests = realLauncher.managedGh.overrideAttrs (_: {
    outputs = [ "out" ];
    # The output is a marker file, not a gh binary, so gh 2.106's
    # versionCheckHook has nothing to run.
    doInstallCheck = false;
    buildPhase = ''
      runHook preBuild
      cp ${if lib.versionOlder pkgs.gh.version "2.106.0" then ./host-github-credential-git_test.go else ./host-github-credential-git-2.106_test.go} internal/ghcmd/host_github_credential_git_test.go
      cp ${if lib.versionOlder pkgs.gh.version "2.106.0" then ./host-github-credential-validate_test.go else ./host-github-credential-validate-2.106_test.go} internal/ghcmd/host_github_credential_validate_test.go
      export FIXTURE_LAUNCHER=${lib.getExe realLauncher}
      export FIXTURE_PINNED_GH=${lib.getExe realLauncher.managedGh}
      export FIXTURE_GIT_PROBE=${gitProbe}
      export FIXTURE_GIT=${lib.getExe pkgs.git}
      export FIXTURE_SHELL=${lib.getExe pkgs.bash}
      # go-gh caches config for the process. Use the launcher's alias-free
      # config and extension directory from the start.
      export GH_CONFIG_DIR=${realLauncher.configDir}
      export XDG_DATA_HOME="$GH_CONFIG_DIR"
      export GH_HOST=github.com
      go test -v ./internal/ghcmd -run '^TestManaged(GitCredential|RootCommands|Selectors|NewCommandsDisabled|NewSubcommandsDisabled)$'
      runHook postBuild
    '';
    installPhase = ''touch "$out"'';
  });
in
pkgs.runCommandCC "host-github-credential-tests"
{
  nativeBuildInputs = with pkgs; [ bash coreutils diffutils git gnugrep shellcheck ];
  passthru = { inherit mockLauncher realLauncher gitTests; };
} ''
  test -e ${gitTests}
  ${lib.optionalString (realLauncher.upstreamTests != null) "test -e ${realLauncher.upstreamTests}"}
  # Call main directly because the kernel may normalize an empty argv.
  cat > zero-argc.c <<'EOF'
  #define main launcher_main
  #include "${../modules/services/host-github-credential-launcher.c}"
  #undef main

  int main(void)
  {
      char *argv[] = { NULL };
      return launcher_main(0, argv);
  }
  EOF
  "$CC" -std=c11 -Wall -Wextra -Werror -DBASH='"/dev/null"' \
    -DLAUNCHER_SCRIPT='""' -DGH='""' -DVALIDATOR='""' -DID='""' -DACCOUNT='""' \
    -DCREDENTIAL='""' -DPINNED_PATH='""' -DLAUNCHER_PATH='""' -DCONFIG_DIR='""' \
    -DREFUSE_COMMAND='""' zero-argc.c -o zero-argc
  shellcheck ${./host-github-credential.sh} ${./host-github-credential-git.sh} ${../modules/services/host-github-credential.sh}
  bash ${./host-github-credential.sh} ${lib.getExe mockLauncher} ${lib.getExe realLauncher} "$PWD/zero-argc"
  touch "$out"
''
