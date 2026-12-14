#include "skin.h"
#include "tern.h"
#include <pthread.h>
#include <stdatomic.h>
#include <termios.h>
#include <time.h>

// Only the painter writes frames. Workers publish monotonically increasing
// counters without waiting for terminal I/O.
static Frame frame;
static atomic_size_t counter;
static double start, phase_start;
static pthread_t painter;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static bool active, running, tern, ready;
static int lines;

static double seconds(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec * 1e-9;
}

static const char *name(Phase p) {
  const char *names[] = {"Downloading", "Reading", "Verifying", "Extracting",
                         "Installing"};
  return names[p];
}

static void draw(void) {
  double now = seconds();
  frame.elapsed = now - start;
  frame.phase_time = now - phase_start;
  size_t done = atomic_load(&counter);
  if (tern) {
    if (frame.done != done)
      tern_progress(frame.retry ? "Retrying download" : name(frame.phase), done,
                    frame.total);
  } else {
    struct winsize ws = {0};
    if (!tcgetwinsize(STDERR_FILENO, &ws) && ws.ws_col && ws.ws_row) {
      if (lines &&
          (frame.term.width != ws.ws_col || frame.term.height != ws.ws_row)) {
        // After reflow the previous cursor coordinates are no longer safe.
        fputc('\n', stderr);
        lines = 0;
      }
      frame.term.width = ws.ws_col;
      frame.term.height = ws.ws_row;
    }
    frame.done = done;
    if (frame.term.width >= 24)
      lines = paint(&frame, lines);
  }
  frame.done = done;
}

static void *animate(void *unused) {
  (void)unused;
  for (;;) {
    usleep(62500);
    pthread_mutex_lock(&lock);
    if (!running) {
      pthread_mutex_unlock(&lock);
      break;
    }
    if (ready)
      draw();
    pthread_mutex_unlock(&lock);
  }
  return NULL;
}

bool ui_start(Presentation p) {
  frame.app = p;
  frame.skin = choose_skin(p);
  if (p.plain)
    return false;
  frame.term = terminal_detect(STDERR_FILENO);
  if (!frame.term.interactive || frame.term.width < 24)
    return false;
  char title[48];
  snprintf(title, sizeof title, "%s%s", p.release->name,
           p.preview ? " preview" : "");
  tern = tern_open(title, p.release->version, frame.skin.color);
  start = seconds();
  running = true;
  if (pthread_create(&painter, NULL, animate, NULL)) {
    if (tern)
      tern_close(false);
    running = false;
    return false;
  }
  active = true;
  return true;
}

void ui_phase(Phase phase, size_t total) {
  if (!active) {
    fprintf(stderr, "%s%s\n", frame.app.preview ? "Preview | " : "",
            name(phase));
    return;
  }
  pthread_mutex_lock(&lock);
  if (phase == READ_ARCHIVE)
    frame.local = true;
  frame.retry = ready && frame.phase == DOWNLOAD && phase == DOWNLOAD;
  frame.phase = phase;
  frame.total = total;
  frame.done = SIZE_MAX;
  counter = 0;
  phase_start = seconds();
  ready = true;
  draw();
  pthread_mutex_unlock(&lock);
}

void ui_retry(void) {
  if (!active)
    fprintf(stderr, "Retrying as a single HTTPS request\n");
  ui_phase(DOWNLOAD, frame.app.asset->size);
}

void ui_update(size_t done) {
  if (!active)
    return;
  size_t old = atomic_load(&counter);
  while (done > old && !atomic_compare_exchange_weak(&counter, &old, done)) {
  }
}

void ui_finish(bool success) {
  if (!active)
    return;
  pthread_mutex_lock(&lock);
  running = false;
  if (success && ready) {
    frame.complete = true;
    counter = frame.total;
    draw();
  }
  if (tern)
    tern_close(success);
  if (lines)
    fputc('\n', stderr);
  pthread_mutex_unlock(&lock);
  pthread_join(painter, NULL);
  active = false;
}

// No network, payload, or install path is touched by the preview.
void ui_preview(size_t bytes) {
  const int steps[] = {65, 0, 19, 37, 6};
  Phase end = native_asset(frame.app.asset) ? VERIFY : INSTALL;
  for (Phase p = DOWNLOAD; p <= end; p++) {
    if (!steps[p])
      continue;
    size_t total = p == EXTRACT ? 1882 : p == INSTALL ? 1 : bytes;
    ui_phase(p, total);
    if (active)
      for (int i = 1; i <= steps[p]; i++) {
        usleep(32000);
        ui_update(total * i / steps[p]);
      }
  }
  ui_finish(true);
  if (end == VERIFY)
    puts("Preview | Check native publisher and open graphical installer");
  puts("Preview complete. No files installed.");
}
