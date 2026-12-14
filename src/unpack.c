#include "work.h"
#include <libc/zip.h>
#ifdef RHUN_MACOS
#include <zlib.h>
#else
#include <third_party/zlib/zlib.h>
#endif

typedef struct {
  char path[1024];
  unsigned char *data;
  uint32_t size, packed, crc;
  int method, mode;
} Entry;
static Entry *entries;
static atomic_uint cursor, completed;
static atomic_bool failed;
static char problem[1200];
static unsigned count;

static bool safe(char *p) {
  if (!*p || strspn(p, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ012"
                       "3456789._-+ ()/") != strlen(p))
    return false;
  for (char *q = p;;) {
    size_t n = strcspn(q, "/");
    if (!n || q[n - 1] == '.' || q[n - 1] == ' ')
      return false;
    size_t stem = strcspn(q, "./");
    if ((stem == 3 &&
         (!strncasecmp(q, "con", 3) || !strncasecmp(q, "aux", 3) ||
          !strncasecmp(q, "prn", 3) || !strncasecmp(q, "nul", 3))) ||
        (stem == 4 &&
         (!strncasecmp(q, "com", 3) || !strncasecmp(q, "lpt", 3)) &&
         q[3] >= '0' && q[3] <= '9'))
      return false;
    if (!q[n])
      return true;
    q += n + 1;
  }
}

// Serialize descriptor reuse on XNU. Writes and inflation stay parallel.
static pthread_mutex_t handles = PTHREAD_MUTEX_INITIALIZER;
static bool extract(Entry *e) {
  pthread_mutex_lock(&handles);
  int fd =
      open(e->path, O_WRONLY | O_CREAT | O_EXCL, e->mode & 0111 ? 0755 : 0644);
  pthread_mutex_unlock(&handles);
  if (fd < 0)
    return false;
  unsigned char buf[65536];
  z_stream z = {0};
  z.next_in = e->data;
  z.avail_in = e->packed;
  bool ok = false;
  unsigned crc = 0, total = 0;
  if (e->method && inflateInit2(&z, -15) != Z_OK) {
    close(fd);
    return false;
  }
  while (!interrupted) {
    unsigned char *p = e->data;
    unsigned len = e->packed;
    int rc = Z_STREAM_END;
    if (e->method) {
      z.next_out = p = buf;
      z.avail_out = sizeof buf;
      rc = inflate(&z, Z_NO_FLUSH);
      if (rc != Z_OK && rc != Z_STREAM_END)
        break;
      len = sizeof buf - z.avail_out;
    }
    if (len > e->size - total || write(fd, p, len) != len)
      break;
    crc = crc32(crc, p, len);
    total += len;
    if (rc == Z_STREAM_END) {
      ok = total == e->size && crc == e->crc && (!e->method || !z.avail_in);
      break;
    }
  }
  if (e->method)
    inflateEnd(&z);
  pthread_mutex_lock(&handles);
  int result = close(fd);
  pthread_mutex_unlock(&handles);
  return result == 0 && ok;
}
static void *worker(void *unused) {
  (void)unused;
  while (!failed && !interrupted) {
    unsigned i = atomic_fetch_add(&cursor, 1);
    if (i >= count)
      break;
    Entry *e = &entries[i];
    if (!S_ISDIR(e->mode) && !S_ISLNK(e->mode) && !extract(e)) {

      if (!atomic_exchange(&failed, true))
        snprintf(problem, sizeof problem, "Failed to extract %s", e->path);
      break;
    }
    unsigned n = atomic_fetch_add(&completed, 1) + 1;
    ui_update(n);
  }
  return NULL;
}

// Resolve relative links against existing non-link targets before creating any
// links.
static bool link_entry(Entry *e, const char *root, bool create) {
  char target[512], path[1024];
  if (IsWindows() || e->method || !e->size || e->size >= sizeof target ||
      e->size != e->packed || memchr(e->data, 0, e->size) ||
      crc32(0, e->data, e->size) != e->crc)
    return false;
  memcpy(target, e->data, e->size);
  target[e->size] = 0;
  strcpy(path, e->path);
  *strrchr(path, '/') = 0;
  char *p = target;
  while (!strncmp(p, "../", 3)) {
    if (strlen(path) <= strlen(root))
      return false;
    *strrchr(path, '/') = 0;
    p += 3;
  }
  if (!safe(p) || strlen(path) + strlen(p) + 2 > sizeof path)
    return false;
  strcat(path, "/");
  strcat(path, p);
  if (create)
    return symlink(target, e->path) == 0;
  if (!*root) {
    for (unsigned i = 0; i < count; i++)
      if (!strcmp(entries[i].path, path))
        return true;
    return false;
  }
  struct stat st;
  if (!lstat(path, &st))
    return true;
  // Elide's clang++ aliases may refer to another sibling alias.
  return !strchr(target, '/') && errno == ENOENT;
}

static bool unpack_archive(unsigned char *z, size_t len, const char *root,
                           const Asset *asset, bool list) {
  bool inspect_only = !root;
  if (inspect_only)
    root = "";
  bool store = !strcmp(asset->format, "store");
  if (len < 22)
    return false;
  unsigned char *end = z + len - 22;
  if (memcmp(end, "PK\005\006", 4) || ZIP_CDIR_DISK(end) ||
      ZIP_CDIR_STARTINGDISK(end) || ZIP_CDIR_COMMENTSIZE(end))
    return false;
  count = ZIP_CDIR_RECORDS(end);
  size_t off = ZIP_CDIR_OFFSET(end);
  // Every file needs a central header and at least one byte of name. Bound
  // the entry allocation by the actual directory before trusting its count.
  if (!count || count > 30000 || count > ZIP_CDIR_SIZE(end) / 47 ||
      off + ZIP_CDIR_SIZE(end) != len - 22 ||
      count != ZIP_CDIR_RECORDSONDISK(end))
    return false;
  if (asset->entries && count != asset->entries)
    return false;
  if (!inspect_only)
    ui_phase(EXTRACT, count);
  bool seen[sizeof asset->roots] = {0};
  char names[sizeof asset->roots + 1] = {0};
  strcpy(names, asset->roots);
  size_t missing = 0;
  for (char *p = names, *part; (part = strsep(&p, ","));)
    if (*part)
      missing++;
  entries = calloc(count, sizeof *entries);
  if (!entries)
    return false;
  uint64_t total = 0;
  unsigned char *c = z + off;
  for (unsigned i = 0; i < count; i++) {
    Entry *e = &entries[i];
    if (interrupted || end - c < 46 || memcmp(c, "PK\001\002", 4) ||
        ZIP_CFILE_HDRSIZE(c) > end - c)
      return false;
    size_t n = ZIP_CFILE_NAMESIZE(c), local = ZIP_CFILE_OFFSET(c);
    if (!n || n > 512 || memchr(ZIP_CFILE_NAME(c), 0, n) || local + 30 > off)
      return false;
    unsigned char *h = z + local;
    e->method = ZIP_CFILE_COMPRESSIONMETHOD(c);
    e->mode = ZIP_CFILE_EXTERNALATTRIBUTES(c) >> 16;
    e->packed = ZIP_CFILE_COMPRESSEDSIZE(c);
    e->size = ZIP_CFILE_UNCOMPRESSEDSIZE(c);
    e->crc = ZIP_CFILE_CRC32(c);
    if ((total += e->size) > ((uint64_t)8 << 30) ||
        memcmp(h, "PK\003\004", 4) ||
        local + ZIP_LFILE_HDRSIZE(h) + e->packed > off ||
        ZIP_LFILE_NAMESIZE(h) != n ||
        memcmp(ZIP_LFILE_NAME(h), ZIP_CFILE_NAME(c), n) ||
        ZIP_LFILE_COMPRESSIONMETHOD(h) != e->method ||
        (ZIP_CFILE_GENERALFLAG(c) & 1) ||
        (e->method && (store || e->method != 8)))
      return false;
    e->data = ZIP_LFILE_CONTENT(h);
    bool dir = ZIP_CFILE_NAME(c)[n - 1] == '/';
    if (dir)
      e->mode = S_IFDIR;
    else if ((e->mode & S_IFMT) && !S_ISREG(e->mode) && !S_ISLNK(e->mode))
      return false;
    if ((size_t)snprintf(e->path, sizeof e->path, "%s/%.*s", root,
                         (int)(n - dir), ZIP_CFILE_NAME(c)) >= sizeof e->path ||
        !safe(e->path + strlen(root) + 1))
      return false;
    if (asset->entries) {
      const char *name = e->path + strlen(root) + 1;
      size_t root_len = strcspn(name, "/");
      const char *part = names;
      for (; *part; part += strlen(part) + 1)
        if (strlen(part) == root_len && !memcmp(part, name, root_len))
          break;
      if (!*part)
        return false;
      if (!seen[part - names]) {
        seen[part - names] = true;
        missing--;
      }
    }
    c += ZIP_CFILE_HDRSIZE(c);
  }
  if (c != end || missing || (asset->entries && total != asset->expanded))
    return false;
  if (inspect_only) {
    for (unsigned i = 0; i < count; i++)
      if (S_ISLNK(entries[i].mode) && !link_entry(&entries[i], root, false))
        return false;
    if (list)
      for (unsigned i = 0; i < count; i++) {
        Entry *e = entries + i;
        printf("%s\t%u\t%s\n",
               S_ISDIR(e->mode)   ? "dir"
               : S_ISLNK(e->mode) ? "link"
                                  : "file",
               e->size, e->path + 1);
      }
    return true;
  }
  for (unsigned i = 0; i < count; i++) {
    Entry *e = entries + i;
    bool dir = S_ISDIR(e->mode);
    char *slash = strrchr(e->path, '/');
    if (!dir)
      *slash = 0;
#ifdef RHUN_MACOS
    int error = mkpath_np(e->path, 0700);
    if (interrupted || (error && error != EEXIST))
#else
    if (interrupted || (makedirs(e->path, 0700) && errno != EEXIST))
#endif
      return false;
    if (!dir)
      *slash = '/';
  }
  if (!parallel(worker, jobs) || interrupted)
    return false;
  if (failed) {
    ui_finish(false);
    fprintf(stderr, "%s\n", problem);
    return false;
  }
  for (int pass = 0; pass < 2; pass++)
    for (unsigned i = 0; i < count; i++)
      if (S_ISLNK(entries[i].mode) && !link_entry(&entries[i], root, pass))
        return false;
  return true;
}

bool unpack(unsigned char *z, size_t len, const char *root, const Asset *asset,
            bool list) {
  // Workers share one table. parallel() joins them before returning, even
  // when thread creation or extraction fails.
  cursor = 0;
  completed = 0;
  failed = false;
  bool ok = unpack_archive(z, len, root, asset, list);
  free(entries);
  entries = NULL;
  return ok;
}
