// This suite is built against the pinned gh source by host-github-credential.nix.
package ghcmd

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestManagedRootCommands(t *testing.T) {
	cmd, err := newManagedRoot()
	require.NoError(t, err)
	cmd.InitDefaultHelpCmd()

	// Review the launcher's token and subprocess handling before adding a name or alias.
	// Map every spelling to its canonical command name.
	// Include hidden commands and help topics in the review.
	reviewed := map[string]string{
		"accessibility": "accessibility",
		"a11y":          "accessibility",
		"actions":       "actions",
		"agent-task":    "agent-task",
		"agent-tasks":   "agent-task",
		"agent":         "agent-task",
		"agents":        "agent-task",
		"alias":         "alias",
		"api":           "api",
		"attestation":   "attestation",
		"at":            "attestation",
		"auth":          "auth",
		"browse":        "browse",
		"cache":         "cache",
		"codespace":     "codespace",
		"cs":            "codespace",
		"completion":    "completion",
		"config":        "config",
		"credits":       "credits",
		"environment":   "environment",
		"exit-codes":    "exit-codes",
		"extension":     "extension",
		"extensions":    "extension",
		"ext":           "extension",
		"formatting":    "formatting",
		"gist":          "gist",
		"gpg-key":       "gpg-key",
		"help":          "help",
		"issue":         "issue",
		"label":         "label",
		"mintty":        "mintty",
		"org":           "org",
		"pr":            "pr",
		"preview":       "preview",
		"project":       "project",
		"reference":     "reference",
		"release":       "release",
		"repo":          "repo",
		"ruleset":       "ruleset",
		"rs":            "ruleset",
		"run":           "run",
		"search":        "search",
		"secret":        "secret",
		"ssh-key":       "ssh-key",
		"status":        "status",
		"variable":      "variable",
		"version":       "version",
		"workflow":      "workflow",
		// New in gh 2.106; each is disabled by the validator until reviewed.
		"aw":             "aw",
		"co":             "co",
		"copilot":        "copilot",
		"discussion":     "discussion",
		"event":          "event",
		"licenses":       "licenses",
		"send-telemetry": "send-telemetry",
		"skill":          "skill",
		"skills":         "skill",
		"stack":          "stack",
		"telemetry":      "telemetry",
		"webhook":        "webhook",
	}
	for _, child := range cmd.Commands() {
		name := child.Name()
		for _, spelling := range append([]string{name}, child.Aliases...) {
			if canonical, ok := reviewed[spelling]; !ok || canonical != name {
				t.Errorf("unreviewed gh root spelling %q for command %q", spelling, name)
			}
		}
	}

	// Cobra adds the hidden completion command and its alias during execution.
	for _, args := range [][]string{
		{"completion", "-s", "bash"},
		{"__complete", "pr", ""},
		{"__completeNoDesc", "pr", ""},
	} {
		t.Run(args[0], func(t *testing.T) {
			_, err := validateManagedArgs(args)
			require.Error(t, err)
		})
	}
}

func TestManagedSelectors(t *testing.T) {
	for _, tt := range []struct {
		name string
		args []string
		want error
	}{
		{"cache key with colon", []string{"cache", "delete", "build:debug"}, nil},
		{"local artifact with colon", []string{"attestation", "verify", "build:debug.bin", "--repo", "owner/repo"}, nil},
		{"local download path with colon", []string{"attestation", "download", "./build:debug/file.bin", "--repo", "owner/repo"}, nil},
		{"local file URL with encoded space", []string{"attestation", "verify", "file:///tmp/a%20b", "--repo", "owner/repo"}, nil},
		{"PR branch with colon", []string{"pr", "diff", "alice:feature"}, nil},
		{"PR diff URL", []string{"pr", "diff", "https://github.com/owner/repo/pull/1"}, nil},
		{"PR diff URL with raw space", []string{"pr", "diff", "https://github.com/owner/re po/pull/1"}, errSelectorWhitespace},
		{"PR diff URL with encoded space", []string{"pr", "diff", "https://github.com/owner/re%20po/pull/1"}, errSelectorWhitespace},
		{"PR diff URL with encoded tab", []string{"pr", "diff", "https://github.com/owner/re%09po/pull/1"}, errSelectorWhitespace},
		{"PR diff URL with encoded Unicode whitespace", []string{"pr", "diff", "https://github.com/owner/re%C2%A0po/pull/1"}, errSelectorWhitespace},
		{"repo view URL with raw space", []string{"repo", "view", "https://github.com/owner/re po"}, errSelectorWhitespace},
		{"repo view URL with encoded space", []string{"repo", "view", "https://github.com/owner/re%20po"}, errSelectorWhitespace},
		{"repo clone URL with encoded space", []string{"repo", "clone", "https://github.com/owner/re%20po"}, errSelectorWhitespace},
		{"repo flag URL with encoded space", []string{"issue", "list", "--repo", "https://github.com/owner/re%20po"}, errSelectorWhitespace},
		{"URL flag with encoded space", []string{"attestation", "trusted-root", "--tuf-url", "https://github.com/owner/re%20po"}, errSelectorWhitespace},
		{"PR diff with other SCP host", []string{"pr", "diff", "other.example:owner/repo"}, errManagedHost},
		{"attestation with other SCP host", []string{"attestation", "verify", "other.example:owner/repo", "--repo", "owner/repo"}, errManagedHost},
		{"repo view with other SCP host", []string{"repo", "view", "other.example:owner/repo"}, errManagedHost},
		{"repo view with other single-label SCP host", []string{"repo", "view", "intranet:owner/repo"}, errManagedHost},
		{"repo fork with other SCP host", []string{"repo", "fork", "other.example:owner/repo"}, errManagedHost},
		{"repo flag with other SCP host", []string{"issue", "list", "--repo", "other.example:owner/repo"}, errManagedHost},
		{"repo view with managed SCP host", []string{"repo", "view", "github.com:owner/repo"}, nil},
		{"repo view with managed SCP host and encoded space", []string{"repo", "view", "github.com:owner/re%20po"}, errSelectorWhitespace},
	} {
		t.Run(tt.name, func(t *testing.T) {
			_, err := validateManagedArgs(tt.args)
			if tt.want == nil {
				require.NoError(t, err)
			} else {
				require.ErrorIs(t, err, tt.want)
			}
		})
	}
}

// The root commands new in gh 2.106 are refused under every spelling until
// the launcher's token and subprocess handling is reviewed for them.
func TestManagedNewCommandsDisabled(t *testing.T) {
	for _, spelling := range []string{"aw", "co", "copilot", "discussion", "event", "licenses",
		"send-telemetry", "skill", "skills", "stack", "telemetry", "webhook"} {
		t.Run(spelling, func(t *testing.T) {
			_, err := validateManagedArgs([]string{spelling})
			// Some spellings are registered only on some platforms (`co`
			// exists on Darwin but not on Linux). Where gh registers one, the
			// validator must refuse it as disabled; where it does not, gh
			// rejects it as unknown.
			root, rootErr := newManagedRoot()
			require.NoError(t, rootErr)
			if cmd, _, findErr := root.Find([]string{spelling}); findErr == nil && cmd != root {
				require.EqualError(t, err, "this gh command is disabled for the managed account")
			} else {
				require.ErrorContains(t, err, "unknown command")
			}
		})
	}
}

// Subcommands new in gh 2.106 under reviewed groups are refused too.
func TestManagedNewSubcommandsDisabled(t *testing.T) {
	for _, args := range [][]string{
		{"repo", "read-file", "src/lib/file.go"},
		{"repo", "read-dir", "src/lib"},
		{"issue", "artifact"},
		{"issue", "artifact", "list"},
	} {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			_, err := validateManagedArgs(args)
			require.EqualError(t, err, "this gh command is disabled for the managed account")
		})
	}
}
