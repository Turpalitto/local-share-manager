#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/*
 * LocalShareAgent <project-folder> <command> <pid-file>
 *
 * Runs the project command in its own process group and forwards termination
 * signals to that group, so `launchctl bootout` also stops the server.
 *
 * Signals are blocked across fork()/setpgid()/sigaction() on purpose: with the
 * old ordering, a SIGTERM arriving in that window was handled by the default
 * action, the supervisor died, and the child kept the port bound (the next
 * start then failed with EADDRINUSE). Blocking makes the window unobservable.
 */

static volatile sig_atomic_t child_pid = -1;

static void forward_term(int sig) {
    (void)sig;
    if (child_pid > 0) kill(-child_pid, SIGTERM);
    alarm(4); /* escalate to SIGKILL if the child ignores SIGTERM */
}

static void force_kill(int sig) {
    (void)sig;
    if (child_pid > 0) kill(-child_pid, SIGKILL);
}

static void install_handlers(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sigemptyset(&sa.sa_mask);
    sa.sa_handler = forward_term;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    sa.sa_handler = force_kill;
    sigaction(SIGALRM, &sa, NULL);
}

/* Atomic pid file: a reader never sees a partially written value. */
static void write_pid_file(const char *path, pid_t pid) {
    char temporary[PATH_MAX];
    if (snprintf(temporary, sizeof(temporary), "%s.tmp", path) >= (int)sizeof(temporary)) return;
    FILE *file = fopen(temporary, "w");
    if (!file) {
        fprintf(stderr, "pid file: %s\n", strerror(errno));
        return;
    }
    fprintf(file, "%d\n", (int)pid);
    if (fclose(file) != 0 || rename(temporary, path) != 0) {
        unlink(temporary);
        fprintf(stderr, "pid file: %s\n", strerror(errno));
    }
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "Usage: LocalShareAgent <project-folder> <command> <pid-file>\n");
        return 64;
    }

    sigset_t blocked, previous;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGTERM);
    sigaddset(&blocked, SIGINT);
    sigaddset(&blocked, SIGHUP);
    sigaddset(&blocked, SIGALRM);
    if (sigprocmask(SIG_BLOCK, &blocked, &previous) != 0) {
        perror("sigprocmask");
        return 71;
    }

    if (chdir(argv[1]) != 0) {
        perror("project folder");
        unlink(argv[3]); /* a pid file from a previous run must not survive */
        return 66;
    }

    install_handlers();

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        unlink(argv[3]);
        return 71;
    }

    if (pid == 0) {
        setpgid(0, 0);
        /* The child must not inherit the supervisor's handlers: after exec it
           would keep the parent's signal disposition for ignored signals. */
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGALRM, SIG_DFL);
        sigprocmask(SIG_SETMASK, &previous, NULL);
        execl("/bin/zsh", "zsh", "-lc", argv[2], (char *)NULL);
        perror("start command");
        _exit(72);
    }

    child_pid = pid;
    setpgid(pid, pid); /* also set here: the child may not have run yet */
    write_pid_file(argv[3], pid);
    sigprocmask(SIG_SETMASK, &previous, NULL);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            perror("waitpid");
            unlink(argv[3]);
            return 71;
        }
    }
    alarm(0);
    unlink(argv[3]);

    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}
