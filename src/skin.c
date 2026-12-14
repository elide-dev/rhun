#include "skin.h"
#include <limits.h>
#include <math.h>
#include <stdarg.h>

static const Skin skins[] = {
    {"aurora", "✦", "💫", {0xa58aff, 0x28bbff, 0x4eebcd}},
    {"ember", "◆", "🔥", {0xff537a, 0xff934a, 0xffdb72}},
    {"tide", "≈", "🌊", {0x4e8dff, 0x16dad6, 0xacf38b}},
};
static const unsigned ansi[] = {0x000000, 0xa00000, 0x008000, 0x808000,
                                0x0000b0, 0x800080, 0x008080, 0xc0c0c0,
                                0x808080, 0xff4040, 0x50ff50, 0xffff40,
                                0x5050ff, 0xff50ff, 0x40ffff, 0xffffff};
static const int levels[] = {0, 95, 135, 175, 215, 255};
static unsigned xterm(unsigned n) {
  if (n < 16)
    return ansi[n];
  if (n >= 232)
    return (8 + (n - 232) * 10) * 0x010101;
  n -= 16;
  return levels[n / 36] << 16 | levels[n / 6 % 6] << 8 | levels[n % 6];
}
Skin choose_skin(Presentation p) {
  const Release *r = p.release;
  const char *name = p.skin ? p.skin : r->skin;
  Skin s = skins[0];
  for (size_t i = 0; i < sizeof skins / sizeof *skins; ++i)
    if (!strcmp(name, skins[i].name))
      s = skins[i];
  if (!p.skin) {
    if (r->palette)
      memcpy(s.color, r->rgb, sizeof s.color);
    else
      s.color[1] = xterm(r->color);
  }
  return s;
}

// Assemble a frame before printing it. Track terminal columns independently
// from UTF-8 byte lengths and zero-width SGR control sequences.
typedef struct {
  char data[16384];
  int used, col, width, depth, last;
  bool unicode;
} Canvas;
__attribute__((format(printf, 3, 4))) static void add(Canvas *c, int cols,
                                                      const char *format, ...) {
  va_list args;
  va_start(args, format);
  size_t left = sizeof c->data - c->used;
  int n = vsnprintf(c->data + c->used, left, format, args);
  va_end(args);
  if (n >= 0 && (size_t)n < left) {
    c->used += n;
    c->col += cols;
  }
}
static void text(Canvas *c, const char *s) { add(c, strlen(s), "%s", s); }
static void glyph(Canvas *c, const char *symbol, const char *ascii) {
  add(c, 1, "%s", c->unicode ? symbol : ascii);
}
static void spaces(Canvas *c, int n) {
  if (n > 0)
    add(c, n, "%*s", n, "");
}
static void reset(Canvas *c) {
  add(c, 0, "\033[0m");
  c->last = -1;
}
static void row(Canvas *c) {
  reset(c);
  add(c, 0, "\r\n\033[2K");
  c->col = 0;
}
static unsigned mix(unsigned a, unsigned b, double t) {
  unsigned result = 0;
  for (int i = 0; i < 24; i += 8)
    result |=
        (unsigned)(((a >> i) & 255) * (1 - t) + ((b >> i) & 255) * t + 0.5)
        << i;
  return result;
}
static unsigned gradient(const Skin *s, double t) {
  if (t <= 0)
    return s->color[0];
  if (t >= 1)
    return s->color[2];
  return t < .5 ? mix(s->color[0], s->color[1], 2 * t)
                : mix(s->color[1], s->color[2], 2 * t - 1);
}
static int nearest(int n) {
  return n < 48 ? 0 : n < 115 ? 1 : n < 155 ? 2 : n < 195 ? 3 : n < 235 ? 4 : 5;
}
static void ink(Canvas *c, unsigned rgb) {
  int r = rgb >> 16, g = rgb >> 8 & 255, b = rgb & 255, index = rgb;
  if (c->depth == 16) {
    int delta = INT_MAX;
    for (int i = 0; i < 16; i++) {
      int dr = r - (int)(ansi[i] >> 16), dg = g - (int)(ansi[i] >> 8 & 255),
          db = b - (int)(ansi[i] & 255);
      int d = dr * dr + dg * dg + db * db;
      if (d < delta) {
        delta = d;
        index = i;
      }
    }
  } else if (c->depth == 256)
    index = 16 + 36 * nearest(r) + 6 * nearest(g) + nearest(b);
  if (c->last == index)
    return;
  c->last = index;
  if (c->depth == 16)
    add(c, 0, "\033[%dm", index < 8 ? 30 + index : 90 + index - 8);
  else if (c->depth == 256)
    add(c, 0, "\033[38;5;%dm", index);
  else
    add(c, 0, "\033[38;2;%d;%d;%dm", r, g, b);
}

void accent(FILE *out, Terminal term, unsigned rgb) {
  if (!term.interactive)
    return;
  Canvas c = {.depth = term.colors, .last = -1};
  ink(&c, rgb);
  fputs(c.data, out);
}

static const char *blocks[] = {" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"};
static void pixel(Canvas *c, unsigned codepoint) {
  add(c, 1, "%c%c%c", 0xe0 | (codepoint >> 12), 0x80 | ((codepoint >> 6) & 63),
      0x80 | (codepoint & 63));
}

// Three rows of art. Aurora uses a pair of 2x4 dot curves per cell, Ember
// stacks rising sparks, and Tide draws a continuous wave at eighth-cell height.
static void landscape(Canvas *c, const Frame *f, int y, int width) {
  static const unsigned dots[] = {1, 2, 4, 64, 8, 16, 32, 128};
  const Skin *s = &f->skin;
  double t = f->elapsed;
  for (int x = 0; x < width; x++) {
    double u = (double)x / (width - 1), a = u * 8;
    double strength = sin(3.14159 * u);
    double v = sin(a - 2.5 * t) + 0.5 * sin(2 * a + t * 1.5);
    unsigned color = gradient(s, .5 + .48 * sin(4 * u - .7 * t - .35 * y));
    if (!strcmp(s->name, "aurora")) {
      int mask = 0;
      for (int side = 0; side < 2; side++) {
        double q = a + side * 4.0 / (width - 1);
        for (int k = 0; k < 3; k++) {
          double wave =
              sin(q - t * 1.8 + k * .62) + .38 * sin(q * 1.9 + t - k * .45);
          int dy = (int)(6 + 3.9 * strength * wave) - 4 * y;
          if (dy >= 0 && dy < 4)
            mask |= dots[side * 4 + dy];
        }
      }
      bool star = (x + 11 * y) % 19 == 4 && sin(t * 2 + x) > .2;
      if (mask || star)
        ink(c, color);
      if (mask && c->unicode)
        pixel(c, 0x2800 + mask);
      else if (mask)
        text(c, y == 1 ? "=" : "~");
      else if (star)
        glyph(c, "✧", "*");
      else
        text(c, " ");
    } else if (!strcmp(s->name, "ember")) {
      double noise = .5 + .5 * sin(x * 12.43 + sin(t * 4 + x) * 2.0 + t * 1.7);
      int h = (int)(strength * (12 + 4 * v + 6 * noise)) - (2 - y) * 8;
      if (h > 0 || (noise > .86 && strength > .2))
        ink(c, gradient(s, .26 * y + .42 * noise));
      if (h > 0)
        glyph(c,
              h > 7   ? "▓"
              : h > 4 ? "▒"
                      : "░",
              h > 7   ? "#"
              : h > 4 ? "+"
                      : ".");
      else if (noise > .86 && strength > .2)
        glyph(c, "·", ".");
      else
        text(c, " ");
    } else {
      int h = (int)(strength * (13 + 6 * v)) - (2 - y) * 8;
      if (h > -3)
        ink(c, color);
      if (h > 0)
        glyph(c, blocks[h > 8 ? 8 : h], h > 7 ? "#" : "~");
      else if (h > -3)
        glyph(c, "·", ".");
      else
        text(c, " ");
    }
  }
}

static void heading(Canvas *c, const Frame *f) {
  const Skin *s = &f->skin;
  const Presentation *a = &f->app;
  char title[120], host[96];
  snprintf(title, sizeof title, "%s  %s", a->release->name,
           a->release->version);
  snprintf(host, sizeof host, "%s-%s  /  %s", a->asset->os, a->asset->arch,
           a->asset->flavor);
  const char *status = a->preview        ? "PREVIEW   /   simulated"
                       : a->signed_stage ? "OpenPGP verified"
                                         : "Unsigned development build";
  const char *label[] = {title, host, status};
  int art = (c->width - 34) < 38 ? c->width - 34 : 38;
  for (int i = 0; i < 3; i++) {
    int available = c->width - (int)strlen(label[i]) - 6;
    if (art > available)
      art = available;
  }
  if (art < 16)
    art = 0;
  for (int y = 0; y < 3; y++) {
    if (y)
      row(c);
    if (!y) {
      ink(c, s->color[1]);
      if (f->term.emoji)
        add(c, 2, "%s", s->emoji);
      else {
        glyph(c, s->symbol, "*");
        spaces(c, 1);
      }
      spaces(c, 2);
      add(c, 0, "\033[1m");
    } else {
      spaces(c, 4);
      if (y == 2)
        ink(c, a->preview || !a->signed_stage ? s->color[0] : s->color[2]);
    }
    int n = strlen(label[y]);
    if (n > c->width - 4) {
      n = c->width - 7;
      add(c, n, "%.*s", n, label[y]);
      text(c, "...");
    } else
      text(c, label[y]);
    reset(c);
    if (art) {
      spaces(c, c->width - art - c->col);
      landscape(c, f, y, art);
    }
  }
}

static void tracker(Canvas *c, const Frame *f) {
  const char *labels[] = {f->local ? "Read" : "Download", "Verify", "Extract",
                          "Install"};
  int count = native_asset(f->app.asset) ? 2 : 4;
  int active = f->phase == DOWNLOAD ? 0 : f->phase - 1;
  int extra = c->width - 2 * count;
  for (int i = 0; i < count; i++)
    extra -= strlen(labels[i]);
  for (int i = 0; i < count; i++) {
    if (i) {
      int gap = extra / (count - 1) + (i <= extra % (count - 1));
      spaces(c, 1);
      if (i <= active)
        ink(c, f->skin.color[2]);
      else
        add(c, 0, "\033[2m");
      for (int j = 2; j < gap; j++)
        glyph(c, "─", "-");
      reset(c);
      spaces(c, 1);
    }
    if (i < active || f->complete) {
      ink(c, f->skin.color[2]);
      glyph(c, "✓", "+");
    } else if (i == active) {
      ink(c, f->skin.color[1]);
      add(c, 0, "\033[1m");
      glyph(c, "●", ">");
    } else {
      add(c, 0, "\033[2m");
      glyph(c, "○", "o");
    }
    spaces(c, 1);
    text(c, labels[i]);
    reset(c);
  }
}

static void meter(Canvas *c, const Frame *f) {
  static const char *fractions[] = {" ", "▏", "▎", "▍", "▌", "▋", "▊", "▉"};
  double p = f->total ? (double)f->done / f->total : 0;
  int width = c->width - c->col - 6;
  double glint = fmod(f->elapsed * .55, 1.35) - .15;
  bool empty = false;
  for (int i = 0; i < width; i++) {
    double u = (i + .5) / width;
    int fill = (int)((p * width - i) * 8);
    if (fill <= 0) {
      if (!empty) {
        reset(c);
        add(c, 0, "\033[2m");
        empty = true;
      }
      glyph(c, "─", "-");
    } else {
      unsigned rgb = gradient(&f->skin, u);
      double d = fabs(u - glint);
      if (!f->complete && d < .10)
        rgb = mix(rgb, 0xffffff, .55 * (1 - 10 * d));
      ink(c, rgb);
      if (fill < 8)
        glyph(c, fractions[fill], ">");
      else if (!strcmp(f->skin.name, "ember"))
        glyph(c, "▰", "#");
      else if (!strcmp(f->skin.name, "tide"))
        glyph(c, "━", "=");
      else
        glyph(c, "█", "#");
    }
  }
  reset(c);
  ink(c, f->skin.color[2]);
  add(c, 6, "  %3d%%", (int)(p * 100));
  reset(c);
}

static void stats(Canvas *c, const Frame *f) {
  char left[96], right[80];
  if (f->phase == INSTALL) {
    strcpy(left, f->complete ? "Complete" : "Publishing files");
  } else if (f->phase == EXTRACT) {
    snprintf(left, sizeof left, "%zu / %zu entries", f->done, f->total);
  } else {
    const char *label = f->phase == VERIFY ? "SHA-256  " : "";
    if (f->total < 100000)
      snprintf(left, sizeof left, "%s%zu / %zu B", label, f->done, f->total);
    else
      snprintf(left, sizeof left, "%s%.1f / %.1f MB", label, f->done / 1e6,
               f->total / 1e6);
  }
  if (f->phase == DOWNLOAD && f->retry)
    strcpy(right, "Retrying with one request");
  else if (f->phase == DOWNLOAD && f->phase_time > .25 && f->done) {
    double speed = f->done / f->phase_time;
    double remaining = (f->total - f->done) / speed;
    if (remaining < 1.0)
      snprintf(right, sizeof right, "%.1f MB/s  <1s left", speed / 1e6);
    else
      snprintf(right, sizeof right, "%.1f MB/s  ~%.0fs left", speed / 1e6,
               remaining);
  } else
    snprintf(right, sizeof right, "%d worker%s  /  %.1fs", f->app.jobs,
             f->app.jobs == 1 ? "" : "s", f->elapsed);
  text(c, left);
  int right_width = (int)strlen(right);
  if (right_width + 2 + c->col <= c->width) {
    spaces(c, c->width - right_width - c->col);
    text(c, right);
  }
}

int paint(const Frame *f, int previous) {
  Canvas c = {.width = f->term.width > 98 ? 96 : f->term.width - 2,
              .depth = f->term.colors,
              .last = -1,
              .unicode = f->term.unicode};
  bool compact = c.width < 52 || f->term.height < 9;
  int lines = compact ? 1 : 7;
  add(&c, 0, "\r");
  if (previous > 1)
    add(&c, 0, "\033[%dA", previous - 1);
  add(&c, 0, "\033[2K");
  if (compact) {
    const char *names[] = {"Download", "Read", "Verify", "Extract", "Install"};
    ink(&c, f->skin.color[1]);
    if (f->app.preview)
      text(&c, "~");
    text(&c, names[f->phase]);
    spaces(&c, 1);
    meter(&c, f);
  } else {
    heading(&c, f);
    row(&c);
    row(&c);
    tracker(&c, f);
    row(&c);
    meter(&c, f);
    row(&c);
    stats(&c, f);
  }
  reset(&c);
  fwrite(c.data, 1, c.used, stderr);
  return lines;
}
