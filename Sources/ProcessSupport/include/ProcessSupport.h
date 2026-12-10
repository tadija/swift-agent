#ifndef SWIFT_AGENT_PROCESS_SUPPORT_H
#define SWIFT_AGENT_PROCESS_SUPPORT_H
#include <stdint.h>
#include <sys/types.h>
// Returns a POSIX error number, or zero and the child PID on success.
int swift_agent_spawn(const char *executable, char *const argv[], char *const envp[],
              const char *cwd, int input_fd, int stdout_fd, int stderr_fd, pid_t *child);
void swift_agent_install_signals(void);
int32_t swift_agent_signal_requested(void);
void swift_agent_set_signal_requested(int32_t value);
#endif
