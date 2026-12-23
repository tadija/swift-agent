#define _GNU_SOURCE
#include "ProcessSupport.h"
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t swift_agent_stop_signal = 0;

static void swift_agent_handle_signal(int signal_number) {
    swift_agent_stop_signal = signal_number ? signal_number : 1;
}

void swift_agent_install_signals(void) {
    swift_agent_stop_signal = 0;
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = swift_agent_handle_signal;
    sigemptyset(&action.sa_mask);
    // Match BSD/glibc signal() semantics: restart interrupted syscalls instead of surfacing EINTR.
    action.sa_flags = SA_RESTART;
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
}

int32_t swift_agent_signal_requested(void) {
    return (int32_t)swift_agent_stop_signal;
}

void swift_agent_set_signal_requested(int32_t value) {
    swift_agent_stop_signal = value;
}

int swift_agent_spawn(const char *executable, char *const argv[], char *const envp[],
              const char *cwd, int input_fd, int stdout_fd, int stderr_fd, pid_t *child) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) return error;
    error = posix_spawnattr_init(&attributes);
    if (error) { posix_spawn_file_actions_destroy(&actions); return error; }
    sigset_t defaults;
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGTERM);
    short flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    // Apple-only: close every inherited descriptor except the dup2'd stdio. glibc has no equivalent flag.
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    if (!(error = posix_spawn_file_actions_adddup2(&actions, input_fd, STDIN_FILENO)) &&
        !(error = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO)) &&
        !(error = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO)) &&
        !(error = posix_spawn_file_actions_addchdir_np(&actions, cwd)) &&
        !(error = posix_spawnattr_setsigdefault(&attributes, &defaults)) &&
        !(error = posix_spawnattr_setflags(&attributes, flags)) &&
        !(error = posix_spawnattr_setpgroup(&attributes, 0))) {
        error = posix_spawn(child, executable, &actions, &attributes, argv, envp);
    }
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    return error;
}
