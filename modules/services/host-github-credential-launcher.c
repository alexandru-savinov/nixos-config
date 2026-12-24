#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

static int start_failed(int argc, char *argv[])
{
    fputs("host-github-credential: could not start the launcher\n", stderr);
    if (argc >= 4 && strcmp(argv[1], "auth") == 0 &&
        strcmp(argv[2], "git-credential") == 0 && strcmp(argv[3], "get") == 0)
        fputs("quit=true\n\n", stdout);
    return 1;
}

int main(int argc, char *argv[])
{
    if (argc < 1)
        return start_failed(argc, argv);

    const struct passwd *account = getpwuid(geteuid());
    if (account == NULL || account->pw_dir == NULL || account->pw_dir[0] != '/')
        return start_failed(argc, argv);
    const size_t home_len = sizeof("HOME=") + strlen(account->pw_dir);
    char *home = malloc(home_len);
    if (home == NULL)
        return start_failed(argc, argv);
    snprintf(home, home_len, "HOME=%s", account->pw_dir);

    char *const prefix[] = { BASH, "-p", LAUNCHER_SCRIPT, GH, VALIDATOR, ID, ACCOUNT, CREDENTIAL };
    char *const fixed_env[] = {
        "PATH=" PINNED_PATH,
        home,
        "HOST_GITHUB_CREDENTIAL_LAUNCHER=" LAUNCHER_PATH,
        "GH_CONFIG_DIR=" CONFIG_DIR,
        "XDG_DATA_HOME=" CONFIG_DIR,
        "GH_HOST=github.com",
        "GH_NO_UPDATE_NOTIFIER=1",
        "GH_NO_EXTENSION_UPDATE_NOTIFIER=1",
        "GH_PROMPT_DISABLED=1",
        /* Telemetry off: gh would spawn an upload process that inherits GH_TOKEN. */
        "GH_TELEMETRY=0",
        "GH_PAGER=cat",
        "PAGER=cat",
        "GH_EDITOR=" REFUSE_COMMAND,
        "GIT_EDITOR=" REFUSE_COMMAND,
        "EDITOR=" REFUSE_COMMAND,
        "BROWSER=" REFUSE_COMMAND,
    };
    const char *const allowed_env[] = { "TERM=", "COLORTERM=", "NO_COLOR=", "LANG=" };
    const size_t fixed_env_len = sizeof(fixed_env) / sizeof(fixed_env[0]);
    const size_t allowed_env_len = sizeof(allowed_env) / sizeof(allowed_env[0]);
    char *clean_env[sizeof(fixed_env) / sizeof(fixed_env[0]) +
                    sizeof(allowed_env) / sizeof(allowed_env[0]) + 1];
    memcpy(clean_env, fixed_env, sizeof(fixed_env));
    size_t env_len = fixed_env_len;
    for (size_t i = 0; i < allowed_env_len; i++) {
        const size_t len = strlen(allowed_env[i]);
        for (char **entry = environ; *entry != NULL; entry++) {
            if (strncmp(*entry, allowed_env[i], len) == 0) {
                clean_env[env_len++] = *entry;
                break;
            }
        }
    }
    clean_env[env_len] = NULL;

    const size_t prefix_len = sizeof(prefix) / sizeof(prefix[0]);
    char **args = calloc(prefix_len + (size_t)argc, sizeof(*args));
    if (args != NULL) {
        memcpy(args, prefix, sizeof(prefix));
        memcpy(args + prefix_len, argv + 1, (size_t)(argc - 1) * sizeof(*argv));
        execve(BASH, args, clean_env);
        free(args);
    }

    free(home);
    return start_failed(argc, argv);
}
