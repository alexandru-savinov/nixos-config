package ghcmd

import (
	"encoding/csv"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strconv"
	"strings"
	"unicode"

	"github.com/cli/cli/v2/git"
	"github.com/cli/cli/v2/pkg/cmd/factory"
	"github.com/cli/cli/v2/pkg/cmd/root"
	"github.com/cli/go-gh/v2/pkg/repository"
	"github.com/spf13/pflag"
)

const managedHost = "github.com"

var (
	errManagedHost        = errors.New("the managed gh requires github.com")
	errSelectorWhitespace = errors.New("GitHub selectors must not contain whitespace")
)

// ValidateManagedArgs parses the real gh flags before the launcher reads the PAT.
// It does not run command handlers, completion callbacks, or repository discovery.
func ValidateManagedArgs(args []string) int {
	if err := validateManagedArgs(args); err != nil {
		fmt.Fprintln(os.Stderr, "host-github-credential:", err)
		return 1
	}
	return 0
}

func validateManagedArgs(args []string) error {
	rootCmd, err := root.NewCmdRoot(factory.New(""), "", "")
	if err != nil {
		return err
	}
	rootCmd.InitDefaultHelpCmd()
	cmd, remaining, err := rootCmd.Find(args)
	if err != nil {
		return err
	}
	group := cmd
	for group.HasParent() && group.Parent() != rootCmd {
		group = group.Parent()
	}
	switch group.Name() {
	case "api", "auth":
		return errors.New("put the command before its options")
	case "extension", "alias", "codespace", "gpg-key", "ssh-key", "secret", "variable", "browse":
		return errors.New("this gh command is disabled for the managed account")
	}

	path := cmd.CommandPath()
	if path == "gh config set" {
		return errors.New("gh config set is disabled for the managed account")
	}
	cmd.InitDefaultHelpFlag()
	cmd.InheritedFlags() // Merge flags defined on parent commands, including --repo.
	flags := cmd.Flags()
	if err := flags.ParseAll(remaining, func(flag *pflag.Flag, value string) error {
		if err := validateManagedFlag(path, flag, value); err != nil {
			return err
		}
		return flags.Set(flag.Name, value)
	}); err != nil {
		return err
	}
	return validateManagedPositionals(path, flags.Args())
}

func validateManagedFlag(path string, flag *pflag.Flag, value string) error {
	switch flag.Name {
	case "host", "hostname":
		return validateManagedHost(value)
	case "repo":
		if flag.Value.Type() == "stringSlice" {
			if strings.ContainsFunc(value, unicode.IsSpace) {
				return errSelectorWhitespace
			}
			// pflag uses CSV for repeated or comma-separated search filters.
			selectors, err := csv.NewReader(strings.NewReader(value)).Read()
			if err != nil {
				return errors.New("invalid repository selectors")
			}
			for _, selector := range selectors {
				if err := validateManagedRepo(selector); err != nil {
					return err
				}
			}
			return nil
		}
		return validateManagedRepo(value)
	case "issue-repo", "branch-repo":
		return validateManagedRepo(value)
	}
	switch path + " " + flag.Name {
	case "gh repo sync source":
		return validateManagedRepo(value)
	case "gh repo create template":
		return validateManagedRepoOrName(value)
	case "gh project item-add url":
		return validateManagedURL(value, url.Parse)
	case "gh repo fork clone":
		if clone, err := strconv.ParseBool(value); err != nil || clone {
			return errors.New("gh repo fork --clone is disabled for the managed account")
		}
	}
	return nil
}

func validateManagedPositionals(path string, args []string) error {
	if len(args) == 0 {
		return nil
	}
	first := args[0]
	switch path {
	case "gh credits", "gh repo credits", "gh repo edit", "gh repo fork", "gh repo set-default", "gh repo sync", "gh label clone":
		return validateManagedRepo(first)
	case "gh repo archive", "gh repo create", "gh repo delete", "gh repo garden", "gh repo unarchive", "gh repo view":
		return validateManagedRepoOrName(first)
	case "gh issue transfer":
		if len(args) > 1 {
			if err := validateManagedRepo(args[1]); err != nil {
				return err
			}
		}
		return validateManagedReference(first)
	case "gh issue edit":
		for _, arg := range args {
			if err := validateManagedReference(arg); err != nil {
				return err
			}
		}
		return nil
	case "gh repo clone", "gh gist clone":
		if err := validateManagedCloneOptions(args[1:]); err != nil {
			return err
		}
		if path == "gh repo clone" {
			// gh clone also accepts scp-style URLs and URLs to pages inside the repo.
			if strings.ContainsRune(first, ':') {
				return validateManagedURL(first, git.ParseURL)
			}
			return validateManagedRepoOrName(first)
		}
		return validateManagedReference(first)
	case "gh agent-task view", "gh gist delete", "gh gist edit", "gh gist rename", "gh gist view",
		"gh issue close", "gh issue comment", "gh issue delete", "gh issue develop", "gh issue lock", "gh issue pin",
		"gh issue reopen", "gh issue unlock", "gh issue unpin", "gh issue view",
		"gh pr checkout", "gh pr checks", "gh pr close", "gh pr comment", "gh pr diff", "gh pr edit",
		"gh pr merge", "gh pr ready", "gh pr reopen", "gh pr revert", "gh pr review", "gh pr update-branch", "gh pr view":
		return validateManagedReference(first)
	}
	return nil
}

func validateManagedHost(host string) error {
	if !strings.EqualFold(host, managedHost) {
		return errManagedHost
	}
	return nil
}

func validateManagedRepo(selector string) error {
	if strings.ContainsFunc(selector, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	repo, err := repository.Parse(selector)
	if err != nil {
		return errors.New("expected a repository in [HOST/]OWNER/REPO or URL form")
	}
	if err := validateManagedHost(repo.Host); err != nil {
		return err
	}
	if git.IsURL(selector) {
		// The repo parser normalizes URL hosts, including stripping www.
		// Enforce the managed host on the original URL authority as well.
		return validateManagedURL(selector, git.ParseURL)
	}
	return nil
}

func validateManagedRepoOrName(selector string) error {
	if !strings.ContainsRune(selector, '/') && !git.IsURL(selector) {
		if strings.ContainsFunc(selector, unicode.IsSpace) {
			return errSelectorWhitespace
		}
		return nil // These subcommands also accept a name under the current account.
	}
	return validateManagedRepo(selector)
}

func validateManagedReference(selector string) error {
	if strings.ContainsFunc(selector, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	if git.IsURL(selector) {
		return validateManagedURL(selector, git.ParseURL)
	}
	if strings.Contains(selector, "://") || strings.HasPrefix(selector, "//") {
		return validateManagedURL(selector, url.Parse)
	}
	return nil // Numbers, IDs and branch names use the selected repository.
}

func validateManagedURL(selector string, parse func(string) (*url.URL, error)) error {
	if strings.ContainsFunc(selector, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	u, err := parse(selector)
	if err != nil {
		return errors.New("invalid GitHub URL")
	}
	if err := validateManagedHost(u.Hostname()); err != nil {
		return err
	}
	if strings.ContainsFunc(u.Path, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	return nil
}

func validateManagedCloneOptions(args []string) error {
	// gh forwards these arguments to Git, including arguments before --.
	for _, arg := range args {
		option, _, _ := strings.Cut(arg, "=")
		short := strings.TrimLeft(strings.TrimPrefix(option, "-"), "vqnls46")
		if strings.HasPrefix(option, "-") && (strings.HasPrefix(short, "c") || strings.HasPrefix(short, "u")) ||
			strings.HasPrefix(option, "--") && len(option) > 2 &&
				(strings.HasPrefix("--config", option) || strings.HasPrefix("--template", option) || strings.HasPrefix("--upload-pack", option)) {
			return errors.New("Git clone program, template and config overrides are disabled")
		}
	}
	return nil
}
