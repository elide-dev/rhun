#include "sandbox.h"
#include <cosmo.h>
#include <errno.h>
#include <libc/calls/landlock.h>
#include <sys/prctl.h>
#include <unistd.h>

// Cosmo 5.0.0 exposes the original Linux attr and filesystem flags up to ABI 3.
// Keep that struct as the exact prefix and pass the network field from ABI 4.
// https://docs.kernel.org/userspace-api/landlock.html
struct Rules {
  struct landlock_ruleset_attr base;
  uint64_t handled_access_net;
};

static int restrict_plan(int abi) {
  struct Rules rules = {0};
  rules.base.handled_access_fs =
      LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE |
      LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE |
      LANDLOCK_ACCESS_FS_MAKE_CHAR | LANDLOCK_ACCESS_FS_MAKE_DIR |
      LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_SOCK |
      LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK |
      LANDLOCK_ACCESS_FS_MAKE_SYM;
  if (abi >= 2)
    rules.base.handled_access_fs |= LANDLOCK_ACCESS_FS_REFER;
  if (abi >= 3)
    rules.base.handled_access_fs |= LANDLOCK_ACCESS_FS_TRUNCATE;
  if (abi >= 4)
    rules.handled_access_net |= 3; // BIND_TCP and CONNECT_TCP
  if (abi >= 5)
    rules.base.handled_access_fs |= 1ULL << 15; // IOCTL_DEV
  if (abi >= 9)
    rules.base.handled_access_fs |= 1ULL << 16; // RESOLVE_UNIX
  if (abi >= 10)
    rules.handled_access_net |= 12; // BIND_UDP and CONNECT_SEND_UDP

  // Empty allowlist. Reading files and listing directories remain unhandled.
  size_t size = abi >= 4 ? sizeof rules : sizeof rules.base;
  int fd = landlock_create_ruleset(&rules.base, size, 0);
  if (fd == -1)
    return -1;
  int rc = landlock_restrict_self(fd, 0);
  close(fd);
  return rc;
}

static bool unavailable(int error) {
  return error == ENOSYS || error == EOPNOTSUPP || error == EPERM ||
         error == EACCES;
}

const char *sandbox_plan(bool require) {
  if (!IsLinux())
    return require ? NULL : "unavailable";
  // A non-null pledge can silently succeed on unsupported hosts. Probe first.
  if (pledge(NULL, NULL))
    return !require && (unavailable(errno) || errno == EINVAL) ? "unavailable"
                                                               : NULL;
  int abi = landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
  if (abi < 1 && (require || !abi || !unavailable(errno)))
    return NULL;

  // The plan only uses stdout and stderr. Landlock cannot revoke writes on
  // files already open, so discard inherited descriptors before confinement.
  closefrom(3);
  close(STDIN_FILENO);
  if (prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L))
    return NULL;
  if (abi > 0 && restrict_plan(abi))
    return NULL;
  // Seccomp via Cosmo pledge also blocks socket creation, connect, chmod and
  // other operations that filesystem access rights do not cover. The profile
  // preflight opens files read-only and takes a nonblocking shared lock.
  __pledge_mode = PLEDGE_PENALTY_RETURN_EPERM;
  if (pledge("stdio rpath flock", NULL))
    return NULL;
  return abi > 0 ? "landlock" : "pledge";
}
