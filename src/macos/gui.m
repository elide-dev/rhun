// Keep installation and verification in the signed CLI. A window only owns
// the reviewed arguments, the current child and its presentation.
#include "payload.h"
#include "../skin.h"
#import <AppKit/AppKit.h>

static NSColor *color(unsigned rgb) {
  return [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.
                             green:((rgb >> 8) & 255) / 255.
                              blue:(rgb & 255) / 255.
                             alpha:1];
}

@interface PackageIcon : NSImageView
@property(strong) NSGradient *gradient;
@end

@implementation PackageIcon
- (NSEdgeInsets)alignmentRectInsets {
  return NSEdgeInsetsZero;
}
- (void)drawRect:(NSRect)dirty {
  [NSGraphicsContext saveGraphicsState];
  [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:13 yRadius:13] addClip];
  [self.gradient drawInRect:self.bounds angle:-34];
  [[NSColor colorWithWhite:0 alpha:0.24] setFill];
  NSRectFillUsingOperation(self.bounds, NSCompositingOperationSourceOver);
  [super drawRect:dirty];
  [NSGraphicsContext restoreGraphicsState];
}
@end

static NSTextField *label(NSString *text) {
  NSTextField *field = [NSTextField labelWithString:text];
  field.lineBreakMode = NSLineBreakByTruncatingTail;
  [field setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
  return field;
}

static NSStackView *row(NSArray<NSView *> *views) {
  NSStackView *stack = [NSStackView stackViewWithViews:views];
  stack.alignment = NSLayoutAttributeCenterY;
  stack.spacing = 10;
  return stack;
}

static NSString *bytes(NSNumber *count) {
  return [NSByteCountFormatter stringFromByteCount:count.longLongValue
                                        countStyle:NSByteCountFormatterCountStyleFile];
}

// Present paths, digests and publisher IDs as selectable text. No interpreted
// markup, clickable URLs or executable instructions from the descriptor.
static NSAttributedString *review(NSDictionary *plan) {
  NSMutableAttributedString *text = [[NSMutableAttributedString alloc] init];
  void (^section)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
    NSString *title = text.length ? [@"\n\n" stringByAppendingString:name] : name;
    [text appendAttributedString:[[NSAttributedString alloc]
                                     initWithString:title
                                         attributes:@{
                                           NSFontAttributeName :
                                               [NSFont systemFontOfSize:12
                                                                 weight:NSFontWeightSemibold],
                                           NSForegroundColorAttributeName :
                                               NSColor.secondaryLabelColor
                                         }]];
    [text appendAttributedString:[[NSAttributedString alloc]
                                     initWithString:[NSString stringWithFormat:@"\n%@", value]
                                         attributes:@{
                                           NSFontAttributeName : [NSFont systemFontOfSize:13],
                                           NSForegroundColorAttributeName : NSColor.labelColor
                                         }]];
  };
  NSDictionary *native = plan[@"native"];
  if ([native isKindOfClass:NSDictionary.class]) {
    section(@"System installer",
            [NSString stringWithFormat:@"%@. Administrator approval may be required.",
                                       native[@"action"]]);
    section(@"Required Apple Team ID", native[@"publisher"]);
    if ([native[@"member"] isKindOfClass:NSString.class])
      section(@"Installer inside the disk image", native[@"member"]);
  } else {
    NSString *manifest = plan[@"manifest"];
    if ([manifest isKindOfClass:NSString.class]) {
      section(@"Install or update in", plan[@"destination"]);
      section(@"Existing files",
              [NSString stringWithFormat:@"Replace or remove files listed in %@. Keep other files.",
                                         manifest]);
    } else {
      section(@"Install in a new folder", plan[@"destination"]);
    }
    if ([plan[@"add_path"] boolValue])
      section(@"PATH changes", plan[@"integration"]);
    NSDictionary *inventory = plan[@"inventory"];
    if ([inventory isKindOfClass:NSDictionary.class]) {
      section([NSString stringWithFormat:@"%@ entries  ·  %@ on disk", inventory[@"entries"],
                                         bytes(inventory[@"expanded_bytes"])],
              [inventory[@"roots"] componentsJoinedByString:@", "]);
    }
  }
  NSDictionary *telemetry = plan[@"telemetry"];
  if ([telemetry isKindOfClass:NSDictionary.class] && [telemetry[@"success"] boolValue])
    section(@"Report results, OS, version and timings to", telemetry[@"endpoint"]);
  section([NSString stringWithFormat:@"%@ download  ·  %@", bytes(plan[@"bytes"]),
                                     plan[@"transport"]],
          plan[@"url"]);
  section(plan[@"blake3"] ? @"Required BLAKE3" : @"Required SHA-256",
          plan[@"blake3"] ?: plan[@"sha256"]);
  NSDictionary *release = plan[@"verified_release"];
  if ([release isKindOfClass:NSDictionary.class])
    section(@"Verified GitHub release",
            [NSString stringWithFormat:@"%@ @ %@", release[@"repository"], release[@"tag"]]);
  if ([plan[@"trusted_attestation"] boolValue])
    section(@"Verified source",
            [NSString stringWithFormat:@"%@\n%@", plan[@"source"], plan[@"commit"]]);
  return text;
}

@interface Installer
    : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation>
@property(strong) NSWindow *window;
@property(strong) NSPopUpButton *variant;
@property(strong) NSButton *path, *share, *proceed, *cancel;
@property(strong) NSTextField *status, *summary;
@property(strong) NSTextView *details;
@property(strong) NSProgressIndicator *indicator;
@property(strong) NSImageView *badge;
@property(strong) NSTask *task;
@property(copy) NSArray<NSString *> *reviewed;
@property(copy) NSString *planJSON;
@property BOOL installing, cancelling, finished, defaultPath;
@end

@implementation Installer
- (instancetype)initWithRelease:(const Release *)release {
  if (!(self = [super init]))
    return nil;
  NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
  _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 594, 520)
                                        styleMask:mask
                                          backing:NSBackingStoreBuffered
                                            defer:YES];
  _window.delegate = self;
  _window.releasedWhenClosed = NO;
  _window.restorable = NO;
  _window.contentMinSize = NSMakeSize(460, 408);
  _window.title = [NSString stringWithFormat:@"Install %s", release->name];
  [_window center];

  Skin skin = choose_skin((Presentation){.release = release});
  PackageIcon *icon = [[PackageIcon alloc] init];
  icon.gradient = [[NSGradient alloc]
      initWithColors:@[ color(skin.color[0]), color(skin.color[1]), color(skin.color[2]) ]];
  icon.image = [NSImage imageWithSystemSymbolName:@"shippingbox.fill"
                         accessibilityDescription:nil];
  icon.symbolConfiguration =
      [NSImageSymbolConfiguration configurationWithPointSize:28 weight:NSFontWeightMedium];
  icon.contentTintColor = NSColor.whiteColor;
  [icon.widthAnchor constraintEqualToConstant:54].active = YES;
  [icon.heightAnchor constraintEqualToConstant:54].active = YES;
  NSTextField *title = label(_window.title);
  title.font = [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold];
  title.toolTip = _window.title;
#ifdef __arm64__
  const char *arch = "arm64";
  NSString *cpu = @"Apple silicon";
  bool avx2 = false;
#else
  const char *arch = "amd64";
  NSString *cpu = @"Intel";
  bool avx2 = __builtin_cpu_supports("avx2");
#endif
  NSTextField *subtitle = label(
      [NSString stringWithFormat:@"Version %s  ·  macOS  ·  %@", release->version, cpu]);
  subtitle.toolTip = subtitle.stringValue;
  subtitle.textColor = NSColor.secondaryLabelColor;
  NSStackView *heading = [NSStackView stackViewWithViews:@[ title, subtitle ]];
  heading.orientation = NSUserInterfaceLayoutOrientationVertical;
  heading.alignment = NSLayoutAttributeLeading;
  heading.spacing = 3;
  NSStackView *header = row(@[ icon, heading ]);
  header.spacing = 16;

  _variant = [[NSPopUpButton alloc] init];
  [_variant setAccessibilityLabel:@"Distribution"];
  for (unsigned i = 0; i < release->count; ++i) {
    const Asset *a = &release->assets[i];
    if (*a->component || strcmp(a->os, "macos") || strcmp(a->arch, arch) ||
        (!avx2 && strcmp(a->cpu, "base")) || [_variant itemWithTitle:@(a->flavor)])
      continue;
    [_variant addItemWithTitle:@(a->flavor)];
    _variant.lastItem.representedObject = @(native_asset(a));
  }
  if ([_variant itemWithTitle:@"default"])
    [_variant selectItemWithTitle:@"default"];
  _variant.target = self;
  _variant.action = @selector(refresh:);
  _summary = label(@"");
  _summary.textColor = NSColor.secondaryLabelColor;
  NSStackView *selector = row(@[ label(@"Distribution"), _variant, _summary ]);

  NSScrollView *scroll = [NSTextView scrollableTextView];
  scroll.borderType = NSBezelBorder;
  _details = (NSTextView *)scroll.documentView;
  _details.editable = NO;
  _details.textContainerInset = NSMakeSize(10, 12);
  [_details setAccessibilityLabel:@"Installation plan"];

  _path = [NSButton checkboxWithTitle:@"Add to PATH for new terminal sessions"
                               target:self
                               action:@selector(refresh:)];
  _defaultPath = *release->launcher != 0;
  if (_defaultPath) {
    _path.title = @"Link the command in ~/.local/bin and add it to PATH if needed";
    _path.state = NSControlStateValueOn;
  }
  _share = [NSButton checkboxWithTitle:@"Share install results, OS, version and timings"
                                target:self
                                action:@selector(refresh:)];
  _share.hidden = !*release->endpoint;
  _status = label(@"");
  _status.font = [NSFont systemFontOfSize:12];
  _indicator = [[NSProgressIndicator alloc] init];
  _indicator.style = NSProgressIndicatorStyleSpinning;
  _indicator.controlSize = NSControlSizeSmall;
  _indicator.displayedWhenStopped = NO;
  _badge = [[NSImageView alloc] init];
  [_badge.widthAnchor constraintEqualToConstant:16].active = YES;
  _badge.hidden = YES;
  _badge.symbolConfiguration =
      [NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightMedium];
  _cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(stop:)];
  _cancel.keyEquivalent = @"\e";
  _proceed = [NSButton buttonWithTitle:@"Install" target:self action:@selector(approve:)];
  _proceed.bezelColor = NSColor.controlAccentColor;
  _proceed.enabled = NO;
  NSStackView *actions = row(@[ _indicator, _badge, _status, _cancel, _proceed ]);
  actions.distribution = NSStackViewDistributionFill;
  [_status setContentHuggingPriority:NSLayoutPriorityDefaultLow
                      forOrientation:NSLayoutConstraintOrientationHorizontal];
  NSStackView *body =
      [NSStackView stackViewWithViews:@[ header, selector, scroll, _path, _share, actions ]];
  body.orientation = NSUserInterfaceLayoutOrientationVertical;
  body.alignment = NSLayoutAttributeLeading;
  body.spacing = 14;
  body.translatesAutoresizingMaskIntoConstraints = NO;
  NSView *content = _window.contentView;
  [content addSubview:body];
  [NSLayoutConstraint activateConstraints:@[
    [body.topAnchor constraintEqualToAnchor:content.topAnchor constant:22],
    [body.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20],
    [body.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
    [body.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
    [scroll.widthAnchor constraintEqualToAnchor:body.widthAnchor],
    [actions.widthAnchor constraintEqualToAnchor:body.widthAnchor],
  ]];
  return self;
}

- (BOOL)native {
  return [_variant.selectedItem.representedObject boolValue];
}

- (void)statusMessage:(NSString *)message {
  _status.stringValue = message;
  _status.toolTip = message;
  NSAccessibilityPostNotification(_status, NSAccessibilityValueChangedNotification);
}

- (void)showBadge:(NSString *)symbol color:(NSColor *)tint {
  _indicator.hidden = YES;
  _badge.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
  _badge.contentTintColor = tint;
  _badge.hidden = NO;
}

- (void)enableChoices:(BOOL)enabled {
  _variant.enabled = enabled && _variant.numberOfItems > 1;
  _path.enabled = enabled;
  _share.enabled = enabled;
  _proceed.enabled = enabled && _reviewed != nil;
}

- (void)refresh:(id)sender {
  if (_task || _finished)
    return;
  _reviewed = nil;
  _planJSON = nil;
  _proceed.action = @selector(approve:);
  _summary.stringValue = @"";
  _details.string = @"";
  _path.hidden = self.native;
  [self enableChoices:NO];
  if (!_variant.numberOfItems) {
    [self showBadge:@"exclamationmark.triangle.fill" color:NSColor.systemOrangeColor];
    [self statusMessage:@"No distribution for this Mac."];
    _details.string =
        @"This release has no compatible download for your processor and macOS.";
    _cancel.title = @"Close";
    return;
  }
  _proceed.title = self.native ? @"Open Installer…" : @"Install";
  NSMutableArray *args = [NSMutableArray
      arrayWithObjects:@"--plain",
                       [@"--" stringByAppendingString:_variant.titleOfSelectedItem],
                       _share.state == NSControlStateValueOn ? @"--telemetry"
                                                             : @"--no-telemetry",
                       nil];
  if (!self.native) {
    // Pin the plan's offline bandwidth estimate. Sampling during the install
    // could otherwise select a different archive, URL and digest after consent.
    [args addObjectsFromArray:@[ @"--mbps", @"100" ]];
    if (_path.state == NSControlStateValueOn)
      [args addObject:@"--add-path"];
    else if (_defaultPath)
      [args addObject:@"--no-path"];
  }
  [self statusMessage:@"Preparing plan…"];
  [self run:args];
}

- (void)approve:(id)sender {
  if (!_reviewed || _task || _finished)
    return;
  _installing = YES;
  [self enableChoices:NO];
  [self statusMessage:@"Downloading and verifying…"];
  [self run:_reviewed];
}

- (void)complete:(NSArray *)args result:(NSData *)output error:(NSString *)error {
  [_indicator stopAnimation:nil];
  _task = nil;
  _cancel.enabled = YES;
  if (_cancelling && !_installing) {
    [_window close];
    return;
  }
  BOOL wasInstalling = _installing;
  _installing = NO;
  if (error) {
    [self statusMessage:_cancelling     ? @"Cancelled."
                        : wasInstalling ? @"Installation failed."
                                        : @"Unable to prepare plan."];
    [self showBadge:@"exclamationmark.triangle.fill" color:NSColor.systemOrangeColor];
    _details.string = error;
    _reviewed = nil;
    _planJSON = nil;
    _cancelling = NO;
    [self enableChoices:YES];
    _proceed.title = @"Review Again";
    _proceed.action = @selector(refresh:);
    _proceed.enabled = YES;
    return;
  }
  if (wasInstalling) {
    [self showBadge:@"checkmark.circle.fill" color:NSColor.systemGreenColor];
    _finished = YES;
    _proceed.hidden = YES;
    _cancel.title = @"Done";
    [self statusMessage:self.native ? @"Installer closed. Check its result separately."
                                    : @"Installation complete."];
    return;
  }
  NSDictionary *plan = [NSJSONSerialization JSONObjectWithData:output options:0 error:nil];
  if (![plan isKindOfClass:NSDictionary.class] || ![plan[@"signed"] isEqual:@YES] ||
      ![plan[@"variant"] isEqual:_variant.titleOfSelectedItem] ||
      [plan[@"native"] isKindOfClass:NSDictionary.class] != self.native ||
      ![(plan[@"blake3"] ?: plan[@"sha256"]) isKindOfClass:NSString.class] ||
      ![plan[@"url"] isKindOfClass:NSString.class] ||
      ![plan[@"bytes"] isKindOfClass:NSNumber.class] ||
      (!self.native && ![plan[@"destination"] isKindOfClass:NSString.class])) {
    [self showBadge:@"exclamationmark.triangle.fill" color:NSColor.systemOrangeColor];
    [self statusMessage:@"Cannot verify installation plan."];
    [self enableChoices:YES];
    return;
  }
  if (_share.state == NSControlStateValueOn &&
      (![plan[@"telemetry"] isKindOfClass:NSDictionary.class] ||
       ![plan[@"telemetry"][@"success"] boolValue])) {
    // Environment privacy preferences take precedence even over explicit UI consent.
    _share.state = NSControlStateValueOff;
    _share.hidden = YES;
    [self refresh:nil];
    return;
  }
  _summary.stringValue =
      [NSString stringWithFormat:@"%@  ·  %@", [plan[@"format"] uppercaseString],
                                 bytes(plan[@"bytes"])];
  [_details.textStorage setAttributedString:review(plan)];
  [_details scrollRangeToVisible:NSMakeRange(0, 0)];
  _planJSON = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
  _reviewed = self.native ? [args arrayByAddingObject:@"--allow-native"] : args;
  [self showBadge:@"checkmark.shield.fill" color:NSColor.systemGreenColor];
  [self statusMessage:[plan[@"trusted_attestation"] boolValue]
                          ? @"Signature and provenance verified."
                          : @"Installer signature verified."];
  [self enableChoices:YES];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
  return item.action != @selector(copyPlan:) || _planJSON != nil;
}

- (void)copyPlan:(id)sender {
  if (!_planJSON)
    return;
  NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
  [pasteboard clearContents];
  [pasteboard setString:_planJSON forType:NSPasteboardTypeString];
}

- (void)progress:(NSString *)log {
  if (_cancelling)
    return;
  if (self.native && [log containsString:@"Verified Apple Team ID "] &&
      [log containsString:@". Close the installer to finish.\n"]) {
    [self statusMessage:@"Finish or cancel in the other installer."];
    _cancel.enabled = NO;
  } else if (self.native && [log containsString:@"Checking native publisher."])
    [self statusMessage:@"Validating the publisher…"];
  // The stage signature diagnostic also mentions SHA-256 before any download.
  else if (!self.native && ([log isEqual:@"BLAKE3 verified\n"] ||
                            [log containsString:@"\nBLAKE3 verified\n"] ||
                            [log isEqual:@"SHA-256 verified\n"] ||
                            [log containsString:@"\nSHA-256 verified\n"]))
    [self statusMessage:@"Extracting files…"];
}

// Drain both pipes concurrently. Keep the installer's diagnostics separate
// from plan JSON, bound retained output and wait for child cleanup before exit.
- (void)run:(NSArray<NSString *> *)args {
  BOOL preview = !_installing;
  NSTask *child = [[NSTask alloc] init];
  child.executableURL = NSBundle.mainBundle.executableURL;
  child.arguments =
      preview ? [args arrayByAddingObjectsFromArray:@[ @"--plan", @"--json" ]] : args;
  child.standardInput = NSFileHandle.fileHandleWithNullDevice;
  NSPipe *output = [NSPipe pipe], *errors = [NSPipe pipe];
  child.standardOutput = output;
  child.standardError = errors;
  NSError *failure = nil;
  if (![child launchAndReturnError:&failure]) {
    [self complete:args result:nil error:failure.localizedDescription];
    return;
  }
  _task = child;
  _badge.hidden = YES;
  _indicator.hidden = NO;
  [_indicator startAnimation:nil];
  dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
  dispatch_group_t group = dispatch_group_create();
  NSMutableData *json = [NSMutableData data], *diagnostics = [NSMutableData data];
  for (NSPipe *pipe in @[ output, errors ]) {
    dispatch_group_async(group, queue, ^{
      NSMutableData *data = pipe == output ? json : diagnostics;
      for (;;)
        @autoreleasepool {
          NSData *chunk = pipe.fileHandleForReading.availableData;
          if (!chunk.length)
            break;
          if (data.length > 65536)
            continue;
          [data appendData:chunk];
          if (!preview) {
            NSString *log = [[NSString alloc] initWithData:data
                                                  encoding:NSUTF8StringEncoding];
            dispatch_async(dispatch_get_main_queue(), ^{
              [self progress:log];
            });
          }
        }
    });
  }
  dispatch_group_async(group, queue, ^{
    [child waitUntilExit];
  });
  dispatch_group_notify(group, dispatch_get_main_queue(), ^{
    NSString *error = nil;
    if (child.terminationReason != NSTaskTerminationReasonExit ||
        child.terminationStatus != 0) {
      if (child.terminationReason == NSTaskTerminationReasonExit &&
          child.terminationStatus == 130)
        self.cancelling = YES;
      error = [[NSString alloc] initWithData:diagnostics encoding:NSUTF8StringEncoding];
      if (!error.length)
        error = @"The installer stopped unexpectedly.";
    }
    [self complete:args result:json error:error];
  });
}

- (void)stop:(id)sender {
  if (!_task) {
    [_window close];
  } else if (_cancel.enabled) {
    _cancelling = YES;
    _cancel.enabled = NO;
    [self statusMessage:@"Cancelling and cleaning up…"];
    if (_task.running)
      [_task terminate];
  }
}

- (BOOL)windowShouldClose:(NSWindow *)window {
  if (!_task)
    return YES;
  [self stop:nil];
  return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
  return [self windowShouldClose:_window] ? NSTerminateNow : NSTerminateCancel;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
  return YES;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  [_window makeKeyAndOrderFront:nil];
  if (@available(macOS 14, *))
    [NSApp activate];
  else
    [NSApp activateIgnoringOtherApps:YES];
  [self refresh:nil];
}
@end

int macos_gui(const Release *release) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NS_VALID_UNTIL_END_OF_SCOPE Installer *installer =
        [[Installer alloc] initWithRelease:release];
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenu *app = [[NSMenu alloc] init];
    [app addItemWithTitle:@"Quit Installer" action:@selector(terminate:) keyEquivalent:@"q"];
    [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = app;
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit addItem:NSMenuItem.separatorItem];
    [edit addItemWithTitle:@"Copy Installation Plan"
                    action:@selector(copyPlan:)
             keyEquivalent:@"C"]
        .target = installer;
    [bar addItemWithTitle:@"Edit" action:nil keyEquivalent:@""].submenu = edit;
    NSApp.mainMenu = bar;
    NSApp.delegate = installer;
    [NSApp run];
  }
  return 0;
}
