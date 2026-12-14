"""Exercise AppKit offscreen. Only this fixture can be a child process."""

import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory


HARNESS = r"""
#import "src/macos/gui.m"
#import <QuartzCore/QuartzCore.h>
#include <assert.h>

// Replace both CLI actions with deterministic replies in this test executable.
// Nothing gets installed, opened, mounted, elevated or downloaded.
static int reply(NSArray *args) {
  NSData *record = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil];
  FILE *trace = fopen("trace", "a");
  fwrite(record.bytes, 1, record.length, trace);
  fputc('\n', trace);
  fclose(trace);
  if (![args containsObject:@"--plan"]) {
    if ([args containsObject:@"--slow"]) {
      puts("SHA-256 verified");
      fflush(stdout);
      sleep(10);
    }
    if ([args containsObject:@"--failure"]) {
      fprintf(stderr, "Simulated failure");
      return 1;
    }
    return 0;
  }
  NSString *variant = [args[1] substringFromIndex:2];
  BOOL native = [variant isEqual:@"graphical"];
  BOOL path = [args containsObject:@"--add-path"];
  BOOL share = [args containsObject:@"--telemetry"] && ![variant isEqual:@"private"];
  NSDictionary *plan = @{
    @"variant":variant, @"format":native ? @"dmg" : @"zip",
    @"bytes":@68401533, @"transport":@"Direct HTTPS",
    @"signed":@(![variant isEqual:@"unsigned"]), @"trusted_attestation":@YES,
    @"source":@"example/widget", @"commit":@"f717d61f0cb6d5d690c1395bd77943874aecee16",
    @"sha256":@"8fc11be16641816bc605ea67718af123d224b044fa54992d5dcde385729df267",
    @"url":@"https://example.invalid/releases/1.0/Widget-macos.zip",
    @"destination":@"/Users/jane/.Widget-1.0-default",
    @"manifest":[variant isEqual:@"private"] ? @".widget-manifest" : NSNull.null,
    @"add_path":@(path), @"integration":@"Append /Users/jane/.Widget-1.0-default/bin to PATH in /Users/jane/.zshrc",
    @"inventory":@{@"entries":@213, @"expanded_bytes":@162011234, @"roots":@[@"bin", @"lib"]},
    @"telemetry":@{@"endpoint":@"https://reports.invalid", @"success":@(share)},
    @"native":native ? @{@"action":@"Mount read-only, verify and open the named installer, then eject",
                         @"publisher":@"A23456789Z", @"member":@"Setup.app"} : NSNull.null,
  };
  NSData *data = [NSJSONSerialization dataWithJSONObject:plan options:0 error:nil];
  fprintf(stderr, "Fixture signature check\n");
  fwrite(data.bytes, 1, data.length, stdout);
  return 0;
}

static void waitFor(BOOL (^ready)(void)) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:6];
  while (!ready()) {
    assert(deadline.timeIntervalSinceNow > 0);
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
}

static void waitForChild(Installer *ui) {
  waitFor(^BOOL { return !ui.task; });
  [ui.window.contentView layoutSubtreeIfNeeded];
  assert(!ui.window.visible);
}

static void selectVariant(Installer *ui, NSString *variant) {
  [ui.variant selectItemWithTitle:variant];
  [ui refresh:nil];
  assert(!ui.proceed.enabled && !ui.variant.enabled);
  waitForChild(ui);
}

static void capture(Installer *ui) {
  NSView *view = ui.window.contentView;
  NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
  // Include layer-backed buttons as well as the TextKit review document.
  [view displayIfNeeded];
  [NSGraphicsContext saveGraphicsState];
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
  [NSColor.windowBackgroundColor setFill];
  NSRectFill(view.bounds);
  [view.layer renderInContext:NSGraphicsContext.currentContext.CGContext];
  NSScrollView *scroll = ui.details.enclosingScrollView;
  NSRect rect = [scroll convertRect:scroll.bounds toView:view];
  NSRectClip(rect);
  [view displayRectIgnoringOpacity:rect inContext:NSGraphicsContext.currentContext];
  [NSGraphicsContext restoreGraphicsState];
  assert(rep.pixelsWide > 0);
  if (getenv("RHUN_GUI_PREVIEW"))
    assert([[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:@(getenv("RHUN_GUI_PREVIEW")) atomically:YES]);
}

#if __arm64__
#define ARCH "arm64"
#else
#define ARCH "amd64"
#endif

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc > 1)
      return reply([NSProcessInfo.processInfo.arguments subarrayWithRange:NSMakeRange(1, argc - 1)]);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    Release release = {.name="Widget", .version="1.0", .endpoint="https://reports.invalid",
      .palette=true, .rgb={0x7254db, 0x475beb, 0x42dbe2}, .count=8,
      .assets={{"linux",ARCH,"base","linux","zip"},
               {"macos",ARCH,"base","graphical","dmg"},
               {"macos",ARCH,"base","default","zip"},
               {"macos",ARCH,"base","default","store"},
               {"macos",ARCH,"base","failure","zip"},
               {"macos",ARCH,"base","slow","zip"},
               {"macos",ARCH,"base","unsigned","zip"},
               {"macos",ARCH,"base","private","zip"}}};
    Installer *ui = [[Installer alloc] initWithRelease:&release];
    [ui approve:nil];
    assert(!ui.task && !ui.planJSON);
    [ui refresh:nil];
    waitForChild(ui);
    assert(ui.proceed.enabled && ui.variant.numberOfItems == 6);
    assert([ui.variant.titleOfSelectedItem isEqual:@"default"]);
    assert([ui.details.string containsString:@"Install in a new folder"]);
    assert([ui.details.string containsString:@"8fc11be1"] && [ui.details.string containsString:@"bin, lib"]);
    assert([ui.planJSON containsString:@"8fc11be1"]);
    capture(ui);
    [ui.path performClick:nil];
    waitForChild(ui);
    assert([ui.details.string containsString:@".zshrc"]);
    [ui.share performClick:nil];
    waitForChild(ui);
    assert([ui.details.string containsString:@"reports.invalid"]);
    [ui.proceed performClick:nil];
    waitForChild(ui);
    assert(ui.finished && !ui.variant.enabled && ui.proceed.hidden);

    ui = [[Installer alloc] initWithRelease:&release];
    [ui.window setContentSize:ui.window.contentMinSize];
    [ui.window setAppearance:[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]];
    selectVariant(ui, @"unsigned");
    assert(!ui.proceed.enabled && !ui.planJSON);
    selectVariant(ui, @"private");
    assert([ui.details.string containsString:@"Install or update in"]);
    assert([ui.details.string containsString:@".widget-manifest"]);
    [ui.share performClick:nil];
    waitForChild(ui);
    assert(ui.share.hidden && [ui.reviewed containsObject:@"--no-telemetry"]);
    selectVariant(ui, @"failure");
    [ui.proceed performClick:nil];
    waitForChild(ui);
    assert(!ui.finished && ui.variant.enabled && [ui.details.string containsString:@"Simulated failure"]);
    assert(!ui.reviewed && !ui.planJSON);
    [ui.proceed performClick:nil];  // Review again, never retry the install automatically.
    waitForChild(ui);
    assert(ui.reviewed && [ui.details.string containsString:@"8fc11be1"]);
    selectVariant(ui, @"slow");
    [ui statusMessage:@"Downloading"];
    [ui progress:@"OpenPGP signature and stage SHA-256 verified\n"];
    assert([ui.status.stringValue containsString:@"Downloading"]);
    [ui.proceed performClick:nil];
    waitFor(^BOOL { return [ui.status.stringValue containsString:@"Extracting"]; });
    assert(![ui windowShouldClose:ui.window]);
    waitForChild(ui);
    assert(!ui.finished && ui.variant.enabled && [ui.status.stringValue containsString:@"Cancelled"]);
    selectVariant(ui, @"graphical");
    assert(ui.path.hidden && [ui.details.string containsString:@"A23456789Z"]);
    assert([ui.details.string containsString:@"Setup.app"] && [ui.details.string containsString:@"approval"]);
    [ui.proceed performClick:nil];
    waitForChild(ui);
    assert(ui.finished && [ui.status.stringValue containsString:@"Installer closed"]);

    strcpy(release.launcher, "widget");
    ui = [[Installer alloc] initWithRelease:&release];
    [ui refresh:nil];
    waitForChild(ui);
    assert([ui.reviewed containsObject:@"--add-path"]);
    [ui.path performClick:nil];
    waitForChild(ui);
    assert([ui.reviewed containsObject:@"--no-path"]);

    release.count = 1;
    ui = [[Installer alloc] initWithRelease:&release];
    [ui refresh:nil];
    assert(!ui.task && !ui.proceed.enabled && !ui.variant.enabled);
  }
  return 0;
}
"""


def main():
    if sys.platform != "darwin":
        raise SystemExit("This test requires macOS")
    with TemporaryDirectory() as work:
        test = Path(work, "gui-test")
        skin = Path(work, "gui.o")
        subprocess.run(["sh", "scripts/compile.sh", "gui", skin], check=True)
        subprocess.run(
            [
                "/usr/bin/clang",
                "-fobjc-arc",
                "-mmacosx-version-min=12.0",
                "-Isrc/macos/include",
                "-I.",
                "-framework",
                "AppKit",
                skin,
                "src/runtime_abi.c",
                "-x",
                "objective-c",
                "-",
                "-o",
                test,
            ],
            check=True,
            text=True,
            input=HARNESS,
        )
        env = dict(os.environ, HOME=work, CFFIXED_USER_HOME=work)
        if "RHUN_GUI_PREVIEW" in env:
            env["RHUN_GUI_PREVIEW"] = str(Path(env["RHUN_GUI_PREVIEW"]).resolve())
        subprocess.run([test], check=True, env=env, cwd=work, timeout=45)
        commands = [
            json.loads(row) for row in Path(work, "trace").read_text().splitlines()
        ]
        for command in commands:
            assert command[0] == "--plain"
            assert ("--plan" in command) == ("--json" in command)
            assert "--plan" not in command or "--allow-native" not in command
        assert commands[0] == [
            "--plain",
            "--default",
            "--no-telemetry",
            "--mbps",
            "100",
            "--plan",
            "--json",
        ]
        assert [args for args in commands if "--plan" not in args] == [
            ["--plain", "--default", "--telemetry", "--mbps", "100", "--add-path"],
            ["--plain", "--failure", "--no-telemetry", "--mbps", "100"],
            ["--plain", "--slow", "--no-telemetry", "--mbps", "100"],
            ["--plain", "--graphical", "--no-telemetry", "--allow-native"],
        ]
    print("AppKit plan, consent, selection, cancellation and handoff checks passed")


if __name__ == "__main__":
    main()
