// This suite is built against the pinned gh source by host-github-credential.nix.
package ghcmd

import (
	"context"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"testing"

	ghcontext "github.com/cli/cli/v2/context"
	"github.com/cli/cli/v2/git"
	"github.com/cli/cli/v2/internal/config"
	"github.com/cli/cli/v2/internal/gh"
	"github.com/cli/cli/v2/internal/ghrepo"
	"github.com/cli/cli/v2/pkg/cmd/pr/checkout"
	"github.com/cli/cli/v2/pkg/cmd/repo/clone"
	"github.com/cli/cli/v2/pkg/cmdutil"
	"github.com/cli/cli/v2/pkg/httpmock"
	"github.com/cli/cli/v2/pkg/iostreams"
	"github.com/stretchr/testify/require"
)

func TestManagedGitCredential(t *testing.T) {
	launcher := os.Getenv("FIXTURE_LAUNCHER")
	require.FileExists(t, launcher)
	setup := func(t *testing.T) *git.Client {
		t.Helper()
		t.Chdir(t.TempDir())
		require.NoError(t, os.WriteFile("fixture-pat", []byte("fixture-token\n"), 0600))
		t.Setenv("GH_CONFIG_DIR", t.TempDir())
		t.Setenv("GH_HOST", "github.com")
		t.Setenv("HOST_GITHUB_CREDENTIAL_LAUNCHER", launcher)
		t.Setenv("GH_TOKEN", "fixture-token")
		t.Setenv("GITHUB_TOKEN", "other-fixture-token")
		t.Setenv("GH_ENTERPRISE_TOKEN", "enterprise-fixture-token")
		t.Setenv("GITHUB_ENTERPRISE_TOKEN", "other-enterprise-fixture-token")
		return &git.Client{
			GhPath:  os.Getenv("FIXTURE_PINNED_GH"),
			GitPath: os.Getenv("FIXTURE_GIT_PROBE"),
			Stderr:  os.Stderr,
		}
	}
	assertNoGitTokenVars := func(t *testing.T) {
		t.Helper()
		names, err := os.ReadFile("git-token-vars")
		require.NoError(t, err)
		require.Empty(t, strings.Fields(string(names)), "Git inherited token variables")
	}

	t.Run("git_child_environment", func(t *testing.T) {
		client := setup(t)
		cmd, err := client.Command(context.Background(), "version")
		require.NoError(t, err)
		require.NoError(t, cmd.Run())
		require.FileExists(t, "git-args")
		assertNoGitTokenVars(t)
	})

	t.Run("registered_helper", func(t *testing.T) {
		client := setup(t)
		cmd, err := client.AuthenticatedCommand(context.Background(), git.AllMatchingCredentialsPattern, "fetch", "origin")
		require.NoError(t, err)
		require.Contains(t, cmd.Args, "credential.helper=!\""+launcher+"\" auth git-credential")
	})

	t.Run("registered_helper_refuses_other_host", func(t *testing.T) {
		client := setup(t)
		cmd, err := client.AuthenticatedCommand(context.Background(), git.AllMatchingCredentialsPattern, "fetch", "origin")
		require.NoError(t, err)
		for _, arg := range cmd.Args {
			helper, ok := strings.CutPrefix(arg, "credential.helper=!")
			if !ok {
				continue
			}
			probe := exec.Command(os.Getenv("FIXTURE_SHELL"), "-c", helper+" get")
			probe.Stdin = strings.NewReader("protocol=https\nhost=other.example\n\n")
			out, err := probe.Output()
			require.Error(t, err)
			require.Equal(t, "quit=true", strings.TrimSpace(string(out)))
			return
		}
		t.Fatal("gh did not register a Git helper")
	})

	for _, flow := range []string{"checkout", "clone"} {
		t.Run(flow, func(t *testing.T) {
			client := setup(t)
			reg := &httpmock.Registry{}
			if flow == "checkout" {
				reg.Register(httpmock.GraphQL("PullRequestByNumber"), httpmock.StringResponse(
					`{"data":{"repository":{"pullRequest":{"number":1,"headRefName":"feature","headRepository":{"name":"repo"},"headRepositoryOwner":{"login":"owner"}}}}}`,
				))
			} else {
				reg.Register(httpmock.GraphQL("RepositoryInfo"), httpmock.StringResponse(
					`{"data":{"repository":{"name":"repo","owner":{"login":"owner"},"defaultBranchRef":{"name":"main"}}}}`,
				))
			}

			repo := ghrepo.New("owner", "repo")
			remote := git.NewRemote("origin", "https://github.com/owner/repo.git")
			ios, _, _, _ := iostreams.Test()
			factory := &cmdutil.Factory{
				IOStreams: ios,
				Config: func() (gh.Config, error) {
					return config.NewBlankConfig(), nil
				},
				HttpClient: func() (*http.Client, error) { return &http.Client{Transport: reg}, nil },
				GitClient:  client,
				BaseRepo:   func() (ghrepo.Interface, error) { return repo, nil },
				Remotes: func() (ghcontext.Remotes, error) {
					return ghcontext.Remotes{&ghcontext.Remote{Remote: remote, Repo: repo}}, nil
				},
			}

			operation := "clone"
			if flow == "checkout" {
				operation = "fetch"
				cmd := checkout.NewCmdCheckout(factory, nil)
				cmd.SetArgs([]string{"--detach", "1"})
				require.NoError(t, cmd.Execute())
			} else {
				cmd := clone.NewCmdClone(factory, nil)
				cmd.SetArgs([]string{"owner/repo"})
				require.NoError(t, cmd.Execute())
			}
			reg.Verify(t)

			args, err := os.ReadFile("git-args")
			require.NoError(t, err)
			require.Contains(t, string(args), "!\""+launcher+"\" auth git-credential\n")
			credential, err := os.ReadFile("credential-" + operation)
			require.NoError(t, err)
			require.Equal(t, "protocol=https\nhost=github.com\nusername=x-access-token\npassword=fixture-token\n", string(credential))
			assertNoGitTokenVars(t)
		})
	}
}
