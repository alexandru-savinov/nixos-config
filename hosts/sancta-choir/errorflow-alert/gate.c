#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    static char submit[] = SUBMIT;
    if (argc == 3 && strcmp(argv[1], "-c") == 0 &&
        strcmp(argv[2], submit) == 0) {
        char *args[] = {submit, NULL};
        char *env[] = {NULL, NULL};
        const char *command = getenv("SSH_ORIGINAL_COMMAND");
        if (command && asprintf(&env[0], "SSH_ORIGINAL_COMMAND=%s", command) < 0)
            return 75;
        close(STDIN_FILENO);
        execve(submit, args, env);
        fputs("errorflow alert temporarily unavailable\n", stderr);
        return 75;
    }
    fputs("errorflow alert rejected\n", stderr);
    return 2;
}
