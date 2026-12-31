/* Only linked on Linux x86-64. The child receives one full-duplex stdio
 * socket, no environment and no other IDE descriptors. Bubblewrap consumes
 * fd 3 (filter) and 4 (pinned executable) before entering the agent. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <spawn.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#define ALLOW(n) BPF_JUMP(BPF_JMP|BPF_JEQ|BPF_K, SYS_##n, 0, 1), \
                 BPF_STMT(BPF_RET|BPF_K, SECCOMP_RET_ALLOW)
static const struct sock_filter policy[] = {
  BPF_STMT(BPF_LD|BPF_W|BPF_ABS, offsetof(struct seccomp_data, arch)),
  BPF_JUMP(BPF_JMP|BPF_JEQ|BPF_K, AUDIT_ARCH_X86_64, 1, 0),
  BPF_STMT(BPF_RET|BPF_K, SECCOMP_RET_KILL_PROCESS),
  BPF_STMT(BPF_LD|BPF_W|BPF_ABS, offsetof(struct seccomp_data, nr)),
  /* execve is needed to enter /agent. Only the agent and glibc runtime
   * exist in the read-only root. No fork, clone, sockets or mount calls. */
  ALLOW(execve), ALLOW(exit), ALLOW(exit_group), ALLOW(read), ALLOW(write),
  ALLOW(readv), ALLOW(writev), ALLOW(close), ALLOW(fstat), ALLOW(newfstatat),
  ALLOW(openat), ALLOW(pread64), ALLOW(lseek), ALLOW(access), ALLOW(readlink),
  ALLOW(getcwd), ALLOW(mmap), ALLOW(munmap), ALLOW(mprotect), ALLOW(mremap),
  ALLOW(madvise), ALLOW(brk), ALLOW(arch_prctl), ALLOW(set_tid_address),
  ALLOW(set_robust_list), ALLOW(rseq), ALLOW(futex), ALLOW(prlimit64),
  ALLOW(rt_sigaction), ALLOW(rt_sigprocmask), ALLOW(rt_sigreturn), ALLOW(sigaltstack),
  ALLOW(clock_gettime), ALLOW(clock_nanosleep), ALLOW(nanosleep), ALLOW(getrandom),
  ALLOW(getpid), ALLOW(gettid), ALLOW(getuid), ALLOW(geteuid), ALLOW(getgid),
  ALLOW(getegid), ALLOW(poll), ALLOW(ppoll), ALLOW(fcntl), ALLOW(uname),
  BPF_STMT(BPF_RET|BPF_K, SECCOMP_RET_ERRNO | EPERM)
};

int acp_spawn(const char *path, char **argv, int *socket_fd) {
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34))
  int pair[2], filter = -1, binary = -1;
  pid_t pid = -1;
  struct stat st;
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attr;
  char *env[] = {NULL};
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair)) return -1;
  filter = memfd_create("acp", MFD_CLOEXEC);
  binary = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
  if (pair[0] < 3 || filter < 5 || binary < 5 || fstat(binary, &st) ||
      !S_ISREG(st.st_mode) || !(st.st_mode & 0111) ||
      write(filter, policy, sizeof policy) != sizeof policy ||
      lseek(filter, 0, SEEK_SET) || posix_spawn_file_actions_init(&actions))
    goto cleanup;
  if (posix_spawnattr_init(&attr)) {
    posix_spawn_file_actions_destroy(&actions);
    goto cleanup;
  }
  /* Own the whole group even before bubblewrap arms its parent-death signal. */
  if (!posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID) &&
      !posix_spawn_file_actions_adddup2(&actions, pair[1], 0) &&
      !posix_spawn_file_actions_adddup2(&actions, pair[1], 1) &&
      !posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) &&
      !posix_spawn_file_actions_adddup2(&actions, filter, 3) &&
      !posix_spawn_file_actions_adddup2(&actions, binary, 4) &&
      !posix_spawn_file_actions_addclosefrom_np(&actions, 5) &&
      !posix_spawn_file_actions_addchdir_np(&actions, "/") &&
      !posix_spawn(&pid, "/usr/bin/prlimit", &actions, &attr, argv, env))
    *socket_fd = pair[0];
  else pid = -1;
  posix_spawnattr_destroy(&attr);
  posix_spawn_file_actions_destroy(&actions);
cleanup:
  if (pid < 0) close(pair[0]);
  close(pair[1]);
  if (filter >= 0) close(filter);
  if (binary >= 0) close(binary);
  return pid;
#else
  return -1;
#endif
}
