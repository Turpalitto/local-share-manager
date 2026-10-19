#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile sig_atomic_t child_pid = -1;
static void forward_term(int sig) {
    (void)sig;
    if (child_pid > 0) kill(-child_pid, SIGTERM);
    alarm(4);
}
static void force_kill(int sig) {
    (void)sig;
    if (child_pid > 0) kill(-child_pid, SIGKILL);
}

int main(int argc, char **argv) {
    if (argc != 4) { fprintf(stderr, "Usage: LocalShareAgent <project-folder> <command> <pid-file>\n"); return 64; }
    if (chdir(argv[1]) != 0) { perror("project folder"); return 66; }
    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 71; }
    if (pid == 0) {
        setpgid(0, 0);
        execl("/bin/zsh", "zsh", "-lc", argv[2], (char *)NULL);
        perror("start command"); _exit(72);
    }
    child_pid = pid;
    setpgid(pid, pid);
    FILE *f = fopen(argv[3], "w");
    if (f) { fprintf(f, "%d\n", (int)pid); fclose(f); }
    struct sigaction sa; memset(&sa, 0, sizeof(sa)); sa.sa_handler = forward_term; sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
    sa.sa_handler = force_kill; sigaction(SIGALRM, &sa, NULL);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) { if (errno != EINTR) { perror("waitpid"); return 71; } }
    alarm(0);
    unlink(argv[3]);
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}
