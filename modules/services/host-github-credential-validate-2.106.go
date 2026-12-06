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
	"github.com/cli/cli/v2/internal/config"
	"github.com/cli/cli/v2/internal/telemetry"
	"github.com/cli/cli/v2/pkg/cmd/factory"
	"github.com/cli/cli/v2/pkg/cmd/root"
	"github.com/cli/cli/v2/pkg/iostreams"
	"github.com/cli/go-gh/v2/pkg/repository"
	"github.com/google/go-containerregistry/pkg/name"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

const managedHost = "github.com"

var (
	errManagedHost        = errors.New("the managed gh requires github.com")
	errSelectorWhitespace = errors.New("GitHub selectors must not contain whitespace")
	errTokenConfig        = errors.New("token configuration is disabled for the managed account")
)

// ValidateManagedArgs parses the real gh flags before the launcher reads the PAT.
// It does not run command handlers, completion callbacks, or repository discovery.
func ValidateManagedArgs(args []string) int {
	group, err := validateManagedArgs(args)
	if err != nil {
		fmt.Fprintln(os.Stderr, "host-github-credential:", err)
		return 1
	}
	if group == "config" {
		fmt.Fprintln(os.Stdout, "config")
	}
	return 0
}

func validateManagedArgs(args []string) (string, error) {
	rootCmd, err := newManagedRoot()
	if err != nil {
		return "", err
	}
	rootCmd.InitDefaultHelpCmd()
	cmd, remaining, err := rootCmd.Find(args)
	if err != nil {
		return "", err
	}
	group := cmd
	for group.HasParent() && group.Parent() != rootCmd {
		group = group.Parent()
	}
	switch group.Name() {
	case "api", "auth":
		return "", errors.New("put the command before its options")
	case "extension", "alias", "codespace", "gpg-key", "ssh-key", "secret", "variable", "browse",
		"completion", "__complete", "__completeNoDesc":
		return "", errors.New("this gh command is disabled for the managed account")
	// Root commands new in gh 2.106 that the launcher's token and subprocess
	// handling has not been reviewed for. Disabled until reviewed.
	case "aw", "co", "copilot", "discussion", "event", "licenses", "send-telemetry", "skill", "stack",
		"telemetry", "webhook":
		return "", errors.New("this gh command is disabled for the managed account")
	}

	path := cmd.CommandPath()
	if path == "gh config set" {
		return "", errors.New("gh config set is disabled for the managed account")
	}
	// Subcommands new in gh 2.106 under reviewed groups. Their operands are not
	// covered by the selector checks below (read-file and read-dir take
	// repository-relative paths), so they stay disabled until reviewed.
	for _, disabled := range []string{"gh repo read-file", "gh repo read-dir", "gh issue artifact"} {
		if path == disabled || strings.HasPrefix(path, disabled+" ") {
			return "", errors.New("this gh command is disabled for the managed account")
		}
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
		return "", err
	}
	if err := validateManagedPositionals(path, flags.Args()); err != nil {
		return "", err
	}
	return group.Name(), nil
}

func validateManagedFlag(path string, flag *pflag.Flag, value string) error {
	if path == "gh repo fork" && flag.Name == "clone" {
		if clone, err := strconv.ParseBool(value); err != nil || clone {
			return errors.New("gh repo fork --clone is disabled for the managed account")
		}
	}
	validate := managedFlagValidator(path, flag)
	if validate == nil {
		return nil
	}
	if flag.Value.Type() != "stringSlice" {
		return validate(value)
	}

	// pflag uses CSV for repeated or comma-separated selectors.
	if strings.ContainsFunc(value, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	selectors, err := csv.NewReader(strings.NewReader(value)).Read()
	if err != nil {
		return errors.New("invalid GitHub selectors")
	}
	for _, selector := range selectors {
		if err := validate(selector); err != nil {
			return err
		}
	}
	return nil
}

func managedFlagValidator(path string, flag *pflag.Flag) func(string) error {
	switch path + " " + flag.Name {
	case "gh repo create homepage", "gh repo edit homepage", "gh attestation verify signer-repo":
		// Homepage URLs are saved as metadata. Signer repo names are signature predicates.
		return nil
	case "gh repo create template":
		return validateManagedRepoOrName
	}
	switch flag.Value.Type() {
	case "string", "stringArray", "stringSlice":
	default:
		return nil
	}

	// gh declares selectors as string flags. Use their names, help metavariables
	// and selector descriptions so new commands can reuse the same conventions.
	metavar, usage := pflag.UnquoteUsage(flag)
	name := flag.Name[strings.LastIndexByte(flag.Name, '-')+1:]
	metavar = strings.ToLower(metavar)
	usage = strings.ToLower(usage)
	switch {
	case name == "host", name == "hostname", metavar == "host", metavar == "hostname",
		strings.HasPrefix(usage, "github host "), strings.HasPrefix(usage, "github hostname "):
		return validateManagedHost
	case name == "repo", name == "repos", name == "repository", name == "repositories",
		metavar == "repo", metavar == "repository", metavar == "repositories",
		strings.HasPrefix(usage, "source repository"), strings.HasPrefix(usage, "destination repository"):
		return validateManagedRepo
	case name == "url", metavar == "url", strings.HasPrefix(usage, "url "):
		return func(value string) error { return validateManagedURL(value, url.Parse) }
	default:
		return nil // Titles, bodies, local paths and other non-selector values.
	}
}

func validateManagedPositionals(path string, args []string) error {
	if path == "gh config get" || path == "gh config list" {
		for _, key := range args {
			if strings.EqualFold(key, "oauth_token") {
				return errTokenConfig
			}
		}
		if path == "gh config list" {
			// The list handler prints every option, so check the same catalog.
			for _, option := range config.Options {
				if strings.EqualFold(option.Key, "oauth_token") {
					return errTokenConfig
				}
			}
		}
	}
	if len(args) == 0 {
		return nil
	}
	// The shell launcher already validates api, auth status and auth git-credential.
	// These remaining exemptions are query text, metadata, local paths or help topics.
	switch path {
	case "gh search code", "gh search commits", "gh search issues", "gh search prs", "gh search repos",
		"gh agent-task create", "gh label create", "gh label delete", "gh label edit", "gh repo autolink create",
		"gh workflow disable", "gh workflow enable", "gh workflow run", "gh workflow view",
		"gh attestation inspect", "gh gist create", "gh repo deploy-key add",
		"gh help", "gh version":
		return nil
	}

	validateFirst := validateManagedReference
	switch path {
	case "gh credits", "gh repo credits", "gh repo edit", "gh repo fork", "gh repo set-default", "gh repo sync", "gh label clone":
		validateFirst = validateManagedRepo
	case "gh repo archive", "gh repo create", "gh repo delete", "gh repo garden", "gh repo unarchive", "gh repo view":
		validateFirst = validateManagedRepoOrName
	case "gh cache delete", "gh attestation download", "gh attestation verify":
		// A cache key or local artifact path may look like OWNER/REPO or HOST/OWNER/REPO.
		validateFirst = validateManagedURLReference
	case "gh repo clone", "gh gist clone":
		// Trailing operands are the local checkout path and Git clone options.
		if err := validateManagedCloneOptions(args[1:]); err != nil {
			return err
		}
		args = args[:1]
		if path == "gh repo clone" {
			// gh clone also accepts scp-style URLs and URLs to pages inside the repo.
			if strings.ContainsRune(args[0], ':') {
				return validateManagedURL(args[0], git.ParseURL)
			}
			validateFirst = validateManagedRepoOrName
		}
	case "gh gist edit", "gh gist rename", "gh release create", "gh release upload", "gh release delete-asset":
		// Trailing operands are filenames, globs or asset names.
		args = args[:1]
	case "gh release verify-asset":
		// The last operand is a local filename. The tag is optional.
		args = args[:len(args)-1]
	}

	for i, arg := range args {
		validate := validateManagedReference
		switch {
		case i == 0:
			validate = validateFirst
		case i == 1 && path == "gh issue transfer":
			validate = validateManagedRepo
		}
		if err := validate(arg); err != nil {
			return err
		}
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
	if git.IsURL(selector) || isSCPReference(selector) {
		// The repo parser normalizes URL hosts, including stripping www.
		// It can also treat a bare host:owner/repo as a relative selector.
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

func validateManagedReference(arg string) error {
	parts := strings.SplitN(arg, "/", 4)
	if len(parts) == 3 && parts[0] != "" && parts[1] != "" && parts[2] != "" &&
		parts[0] != "." && parts[0] != ".." && !strings.ContainsRune(parts[0], ':') {
		// A three-part repo selector names a host. Two-part selectors use the managed host.
		return validateManagedHost(parts[0])
	}
	return validateManagedURLReference(arg)
}

func isSCPReference(arg string) bool {
	prefix, path, hasColon := strings.Cut(arg, ":")
	// A bare colon can separate a cache key, local filename, or PR branch
	// selector. Look for a repository path or an explicit SSH username.
	return hasColon && prefix != "" && !strings.ContainsAny(prefix, `/\`) &&
		!strings.ContainsFunc(prefix, unicode.IsSpace) &&
		(strings.ContainsRune(path, '/') || strings.ContainsRune(prefix, '@'))
}

func validateManagedURLReference(arg string) error {
	var parse func(string) (*url.URL, error)
	switch {
	case strings.Contains(arg, "://"), strings.HasPrefix(arg, "//"):
		parse = url.Parse
	case git.IsURL(arg), isSCPReference(arg):
		parse = git.ParseURL // Includes scp-style host:path and user@host:path.
	default:
		return nil
	}
	u, err := parse(arg)
	if err != nil {
		return errors.New("invalid GitHub URL")
	}
	if u.Scheme == "file" && (u.Host == "" || strings.EqualFold(u.Host, "localhost")) {
		return nil
	}
	if err := validateManagedURLDestination(u); err != nil {
		return err
	}
	if image, ok := strings.CutPrefix(arg, "oci://"); ok {
		// Match the registry parser used by attestation. A reference without an
		// explicit registry can otherwise resolve to Docker Hub.
		ref, err := name.ParseReference(image)
		if err != nil {
			return errors.New("invalid OCI image reference")
		}
		if ref.Context().RegistryStr() != u.Host {
			return errManagedHost
		}
	}
	return nil
}

func validateManagedURL(selector string, parse func(string) (*url.URL, error)) error {
	if strings.ContainsFunc(selector, unicode.IsSpace) {
		return errSelectorWhitespace
	}
	u, err := parse(selector)
	if err != nil {
		return errors.New("invalid GitHub URL")
	}
	return validateManagedURLDestination(u)
}

func validateManagedURLDestination(u *url.URL) error {
	if err := validateManagedHost(u.Hostname()); err != nil {
		return err
	}
	// net/url decodes percent escapes in Path before this check.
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

// newManagedRoot builds the root command the way gh 2.106 does, with
// telemetry off, so the validator sees the same command tree.
func newManagedRoot() (*cobra.Command, error) {
	noTelemetry := &telemetry.NoOpService{}
	f := factory.New("", "", config.NewConfig, iostreams.System(), "", noTelemetry)
	return root.NewCmdRoot(f, noTelemetry, "", "")
}
