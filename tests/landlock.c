// Run in a private, writable test directory. Exercise Landlock alone as well
// as the production combination, so seccomp cannot mask a missing ruleset.
#include "sandbox.h"
#include <cosmo.h>
#include <errno.h>
#include <libc/calls/landlock.h>
#include <sys/prctl.h>
#include <unistd.h>

int restrict_plan(int);
#include <arpa/inet.h>
#include <assert.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>

#define BLOCKED(operation)                                                     \
  do {                                                                         \
    errno = 0;                                                                 \
    assert((operation) == -1);                                                 \
    assert(errno == EPERM || errno == EACCES);                                 \
  } while (0)

int main(int argc, char **argv) {
  assert(argc == 2 && IsLinux());
  bool alone = !strcmp(argv[1], "landlock-only");
  int abi = landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (alone)
    assert(abi > 0);

  int file = open("existing", O_CREAT | O_WRONLY | O_EXCL, 0600);
  assert(file > 2 && write(file, "ok", 2) == 2);

  // Keep a TCP socket at fd 1 so that even closefrom(3) cannot prevent the
  // attempted connect. Its destination is a loopback listener in this process.
  struct sockaddr_in addr = {.sin_family = AF_INET,
                             .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  socklen_t size = sizeof addr;
  int server = socket(AF_INET, SOCK_STREAM, 0);
  int client = socket(AF_INET, SOCK_STREAM, 0);
  assert(server >= 0 && client >= 0);
  assert(!bind(server, (struct sockaddr *)&addr, size));
  assert(!getsockname(server, (struct sockaddr *)&addr, &size));
  assert(!listen(server, 1));
  assert(dup2(client, STDOUT_FILENO) == STDOUT_FILENO);
  // The listener stays open in the standalone check. In production, a
  // permitted connect to the closed listener would fail with ECONNREFUSED,
  // which never counts as a policy denial.
  if (alone) {
    assert(!prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L));
    assert(!restrict_plan(abi));
  } else {
    const char *mode = sandbox_plan(false);
    assert(mode && !strcmp(mode, argv[1]));
    assert(write(file, "x", 1) == -1 && errno == EBADF);
    BLOCKED(socket(AF_INET, SOCK_STREAM, 0));
    BLOCKED(socket(AF_INET, SOCK_DGRAM, 0));
    BLOCKED(socket(AF_UNIX, SOCK_STREAM, 0));
    BLOCKED(chmod("existing", 0777));
  }
  if (!alone || abi >= 4)
    BLOCKED(connect(STDOUT_FILENO, (struct sockaddr *)&addr, size));
  BLOCKED(open("existing", O_WRONLY));
  BLOCKED(open("new", O_CREAT | O_WRONLY | O_EXCL, 0600));
  BLOCKED(mkdir("newdir", 0700));
  BLOCKED(unlink("existing"));
  BLOCKED(rename("existing", "moved"));
  if (!alone || abi >= 3)
    BLOCKED(truncate("existing", 0));

  int fd = open("existing", O_RDONLY);
  char data[2];
  assert(fd >= 0 && !flock(fd, LOCK_SH | LOCK_NB));
  assert(read(fd, data, 2) == 2 && !memcmp(data, "ok", 2));
  return 0;
}
