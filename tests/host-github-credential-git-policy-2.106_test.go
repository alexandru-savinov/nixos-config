// Managed counterparts of the seven upstream gh 2.106 git/client tests that
// the upstreamTests derivation skips by name. Those tests expect the stock
// `gh auth git-credential` helper; with the managed patch the helper is the
// launcher from HOST_GITHUB_CREDENTIAL_LAUNCHER. These keep the policy the
// upstream tests check: existing helpers are cleared first, the replacement
// is scoped to all hosts or to the repository host, and the Git arguments
// that follow are unchanged.
// Copied into git/ by host-github-credential-launcher.nix (upstreamTests).
package git

import (
	"os"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func managedHelper(t *testing.T) string {
	launcher := os.Getenv("HOST_GITHUB_CREDENTIAL_LAUNCHER")
	require.NotEmpty(t, launcher, "the managed suite sets HOST_GITHUB_CREDENTIAL_LAUNCHER")
	return `!"` + launcher + `" auth git-credential`
}

func TestManagedHelperPolicyAllHosts(t *testing.T) {
	// GhPath is ignored: the helper is always the managed launcher.
	client := Client{GhPath: "path/to/gh", GitPath: "path/to/git"}
	cmd, err := client.AuthenticatedCommand(t.Context(), AllMatchingCredentialsPattern, "fetch")
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.helper=", "-c", "credential.helper=" + managedHelper(t), "fetch"}, cmd.Args)
}

func TestManagedHelperPolicyPattern(t *testing.T) {
	client := Client{GhPath: "path/to/gh", GitPath: "path/to/git"}
	cmd, err := client.AuthenticatedCommand(t.Context(), CredentialPattern{pattern: "https://github.com"}, "fetch")
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.https://github.com.helper=", "-c", "credential.https://github.com.helper=" + managedHelper(t), "fetch"}, cmd.Args)
}

func TestManagedHelperPolicyIgnoresGhOnPath(t *testing.T) {
	client := Client{GitPath: "path/to/git"}
	cmd, err := client.AuthenticatedCommand(t.Context(), AllMatchingCredentialsPattern, "fetch")
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.helper=", "-c", "credential.helper=" + managedHelper(t), "fetch"}, cmd.Args)
}

func TestManagedHelperPolicyRejectsEmptyPattern(t *testing.T) {
	client := Client{GitPath: "path/to/git"}
	cmd, err := client.AuthenticatedCommand(t.Context(), CredentialPattern{}, "fetch")
	require.EqualError(t, err, "empty credential pattern is not allowed unless provided explicitly")
	assert.Nil(t, cmd)
}

func TestManagedHelperPolicyRequiresAbsoluteLauncher(t *testing.T) {
	t.Setenv("HOST_GITHUB_CREDENTIAL_LAUNCHER", "relative/launcher")
	client := Client{GitPath: "path/to/git"}
	cmd, err := client.AuthenticatedCommand(t.Context(), AllMatchingCredentialsPattern, "fetch")
	require.EqualError(t, err, "managed Git operations require an absolute credential launcher path")
	assert.Nil(t, cmd)
}

func TestManagedHelperPolicyFetch(t *testing.T) {
	var gotArgs []string
	client := Client{GitPath: "path/to/git"}
	err := client.Fetch(t.Context(), "origin", "trunk", recordCommandArgs(t, &gotArgs))
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.helper=", "-c", "credential.helper=" + managedHelper(t), "fetch", "origin", "trunk"}, gotArgs)
}

func TestManagedHelperPolicyPull(t *testing.T) {
	var gotArgs []string
	client := Client{GitPath: "path/to/git"}
	err := client.Pull(t.Context(), "origin", "trunk", recordCommandArgs(t, &gotArgs))
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.helper=", "-c", "credential.helper=" + managedHelper(t), "pull", "--ff-only", "origin", "trunk"}, gotArgs)
}

func TestManagedHelperPolicyPush(t *testing.T) {
	var gotArgs []string
	client := Client{GitPath: "path/to/git"}
	err := client.Push(t.Context(), "origin", "trunk", recordCommandArgs(t, &gotArgs))
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.helper=", "-c", "credential.helper=" + managedHelper(t), "push", "--set-upstream", "origin", "trunk"}, gotArgs)
}

func TestManagedHelperPolicyCloneHostScoped(t *testing.T) {
	var gotArgs []string
	client := Client{GitPath: "path/to/git"}
	_, err := client.Clone(t.Context(), "https://github.com/cli/cli", nil, recordCommandArgs(t, &gotArgs))
	require.NoError(t, err)
	assert.Equal(t, []string{"path/to/git", "-c", "credential.https://github.com.helper=", "-c", "credential.https://github.com.helper=" + managedHelper(t), "clone", "https://github.com/cli/cli"}, gotArgs)
}
