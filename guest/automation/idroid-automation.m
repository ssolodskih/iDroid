// SPDX-License-Identifier: GPL-3.0-or-later

// What is on iOS's screen, for tools on the computer that drive iOS as they drive a phone
// (mobile-mcp, Appium-like agents, test scripts): the accessibility tree of the apps on screen,
// the installed apps, launching and ending them, opening URLs and typing into the focused
// field. Touches, buttons, keys and screenshots do not come here: a tool sends them over the
// panel link (files/panel.sock, kernel/hostlink.h), whose coordinates are the screen's, the
// same as this tree's.
//
// It listens on a Unix socket in mobile's Library (kSocket): one JSON request per line, one
// JSON answer per line (docs/automation.md). On Android the socket is in the app's private
// directory, which only the app and `adb shell run-as dev.idroid.panel` reach; nothing listens
// on a port.
//
// Apps serve their accessibility tree only while application accessibility is on, which
// costs them memory and time. It is switched on at the first request that needs it and off
// again after kAXIdleOff without one, unless it was on already (VoiceOver, AssistiveTouch).
// A boot with no request leaves it as it is: the daemon then only waits on its socket.
//
// The accessibility interfaces are private (AXRuntime, AccessibilityUtilities'
// AXElement, libAccessibility). They are looked up at run time and every selector is checked
// before it is sent, so a firmware without one gets an error answer, not a crash. The
// daemon's entitlements must be in the signature's DER form as well as its XML
// (scripts/build-automation.sh): backboardd reads the DER one, and without it answers every
// request with kAXErrorAPIDisabled.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <errno.h>
#include <notify.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

// libproc's, which the iOS SDK does not declare.
extern int proc_listpids(uint32_t type, uint32_t typeinfo, void* buffer, int buffersize);
extern int proc_pidpath(int pid, void* buffer, uint32_t buffersize);

// What a tool can check it speaks: raised when a request or an answer changes incompatibly.
static const int kProtocol = 1;
static NSString* const kDir = @"/private/var/mobile/Library/idroid-automation";
static NSString* const kSocket = @"/private/var/mobile/Library/idroid-automation/automation.sock";
static NSString* const kLog = @"/private/var/mobile/Library/idroid-automation/automation.log";
// Written by idroid-installd once SpringBoard has started (guest/installer).
static const char kHomeReady[] = "/private/var/idroid/home-ready";
static const NSUInteger kMaxRequest = 1 << 20;
static const NSTimeInterval kAXIdleOff = 15 * 60;

static void logLine(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
static void logLine(NSString* format, ...) {
  va_list args;
  va_start(args, format);
  NSString* msg = [[NSString alloc] initWithFormat:format arguments:args];
  va_end(args);
  static dispatch_queue_t q;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    q = dispatch_queue_create("idroid-automation.log", DISPATCH_QUEUE_SERIAL);
  });
  struct timeval tv;
  gettimeofday(&tv, NULL);
  NSString* line = [NSString stringWithFormat:@"%ld.%03d %@\n", (long)tv.tv_sec, (int)(tv.tv_usec / 1000), msg];
  dispatch_async(q, ^{
    NSFileManager* fm = NSFileManager.defaultManager;
    if ([[fm attributesOfItemAtPath:kLog error:nil] fileSize] > (1 << 20)) {
      NSString* old = [kLog stringByAppendingString:@".1"];
      [fm removeItemAtPath:old error:nil];
      [fm moveItemAtPath:kLog toPath:old error:nil];
    }
    FILE* f = fopen(kLog.fileSystemRepresentation, "a");
    if (f) {
      fputs(line.UTF8String, f);
      fclose(f);
    }
  });
}

#pragma mark - Private interfaces

typedef const void* AXUIElementRef;

static struct {
  AXUIElementRef (*createSystemWide)(void);
  AXUIElementRef (*createApp)(pid_t);
  int32_t (*elementAtPosition)(AXUIElementRef, float, float, AXUIElementRef*);
  int32_t (*getPid)(AXUIElementRef, pid_t*);
  int32_t (*setTimeout)(AXUIElementRef, float);
  void (*setAppAX)(Boolean);
  Boolean (*appAX)(void);
  void (*setAutomation)(Boolean);
  Boolean (*automation)(void);
  CFTypeRef (*mgCopyAnswer)(CFStringRef);
  Class axElement;
} AX;

// UIKit's documented trait bits; the others are looked up by name (0 where the firmware has
// no such symbol).
enum : uint64_t {
  kTraitButton = 1ULL << 0,
  kTraitLink = 1ULL << 1,
  kTraitImage = 1ULL << 2,
  kTraitSelected = 1ULL << 3,
  kTraitKeyboardKey = 1ULL << 5,
  kTraitStaticText = 1ULL << 6,
  kTraitNotEnabled = 1ULL << 8,
  kTraitSearchField = 1ULL << 10,
  kTraitAdjustable = 1ULL << 12,
  kTraitTabBar = 1ULL << 15,
  kTraitHeader = 1ULL << 16,
};
static uint64_t gTraitToggle, gTraitTextEntry, gTraitSecure, gTraitIsEditing, gTraitBackButton, gTraitTabButton;

static uint64_t namedTrait(NSArray<NSString*>* names) {
  for (NSString* name in names) {
    uint64_t* p = (uint64_t*)dlsym(RTLD_DEFAULT, name.UTF8String);
    if (p && *p) return *p;
  }
  return 0;
}

static BOOL loadPrivate(void) {
  void* libAX = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
  void* runtime = dlopen("/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime", RTLD_LAZY);
  dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_LAZY);
  void* gestalt = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY);
  if (runtime) {
    AX.createSystemWide = dlsym(runtime, "AXUIElementCreateSystemWide");
    AX.createApp = dlsym(runtime, "_AXUIElementCreateAppElementWithPid");
    AX.elementAtPosition = dlsym(runtime, "AXUIElementCopyElementAtPosition");
    AX.getPid = dlsym(runtime, "AXUIElementGetPid");
    AX.setTimeout = dlsym(runtime, "AXUIElementSetMessagingTimeout");
  }
  if (libAX) {
    AX.setAppAX = dlsym(libAX, "_AXSApplicationAccessibilitySetEnabled");
    AX.appAX = dlsym(libAX, "_AXSApplicationAccessibilityEnabled");
    AX.setAutomation = dlsym(libAX, "_AXSSetAutomationEnabled");
    AX.automation = dlsym(libAX, "_AXSAutomationEnabled");
  }
  if (gestalt) AX.mgCopyAnswer = dlsym(gestalt, "MGCopyAnswer");
  AX.axElement = NSClassFromString(@"AXElement");

  gTraitToggle = namedTrait(@[ @"UIAccessibilityTraitToggleButton", @"kAXToggleTrait", @"UIAccessibilityTraitToggle" ]);
  gTraitTextEntry = namedTrait(@[ @"kAXTextEntryTrait", @"UIAccessibilityTraitTextEntry" ]);
  gTraitSecure = namedTrait(@[ @"kAXSecureTextFieldTrait", @"UIAccessibilityTraitSecureTextField" ]);
  gTraitIsEditing = namedTrait(@[ @"kAXIsEditingTrait", @"UIAccessibilityTraitIsEditing" ]);
  gTraitBackButton = namedTrait(@[ @"kAXBackButtonTrait", @"UIAccessibilityTraitBackButton" ]);
  gTraitTabButton = namedTrait(@[ @"kAXTabButtonTrait", @"UIAccessibilityTraitTabButton" ]);

  return AX.axElement && AX.createSystemWide && AX.createApp && AX.elementAtPosition && AX.getPid;
}

#pragma mark - Message sends, each checked first

static BOOL responds(id obj, SEL sel) { return obj && sel && [obj respondsToSelector:sel]; }

static id sendObj(id obj, SEL sel) {
  return responds(obj, sel) ? ((id (*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}
static BOOL sendBool(id obj, SEL sel) {
  return responds(obj, sel) ? ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel) : NO;
}
static uint64_t sendU64(id obj, SEL sel) {
  return responds(obj, sel) ? ((uint64_t (*)(id, SEL))objc_msgSend)(obj, sel) : 0;
}
static CGRect sendRect(id obj, SEL sel) {
  return responds(obj, sel) ? ((CGRect (*)(id, SEL))objc_msgSend)(obj, sel) : CGRectNull;
}

static NSString* stringOf(id value) {
  if (!value || value == (id)kCFNull) return nil;
  if ([value isKindOfClass:NSString.class]) return [(NSString*)value length] ? value : nil;
  if ([value isKindOfClass:NSAttributedString.class]) {
    NSString* s = [(NSAttributedString*)value string];
    return s.length ? s : nil;
  }
  if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
  return nil;
}

static NSDictionary* failure(NSString* error) { return @{@"ok" : @NO, @"error" : error}; }

#pragma mark - Accessibility on and off

static BOOL gAXOn = NO, gAXWasOn = NO, gAutomationWasOn = NO;
static NSDate* gLastAXUse;

static BOOL homeReady(void) { return access(kHomeReady, F_OK) == 0; }

// Says whether it has just switched accessibility on.
static BOOL ensureAX(void) {
  gLastAXUse = [NSDate date];
  if (gAXOn) return NO;
  gAXWasOn = AX.appAX ? AX.appAX() : NO;
  gAutomationWasOn = AX.automation ? AX.automation() : NO;
  if (AX.setAppAX) AX.setAppAX(true);
  if (AX.setAutomation) AX.setAutomation(true);
  // Apps already running load their accessibility bundles when told the status changed.
  notify_post("com.apple.accessibility.application.status");
  notify_post("com.apple.accessibility.status");
  gAXOn = YES;
  logLine(@"accessibility on (was: application %d, automation %d)", gAXWasOn, gAutomationWasOn);
  return YES;
}

static void axRestore(void) {
  if (!gAXOn) return;
  if (!gAXWasOn && AX.setAppAX) AX.setAppAX(false);
  if (!gAutomationWasOn && AX.setAutomation) AX.setAutomation(false);
  gAXOn = NO;
}

static void axIdleCheck(void) {
  if (!gAXOn || !gLastAXUse || -[gLastAXUse timeIntervalSinceNow] < kAXIdleOff) return;
  axRestore();
  logLine(@"accessibility back off after %.0f minutes without a request", kAXIdleOff / 60);
}

#pragma mark - Screen

typedef struct {
  double width, height, scale;  // points, and pixels per point
} Screen;

static double gestaltNumber(NSString* key) {
  if (!AX.mgCopyAnswer) return 0;
  CFTypeRef v = AX.mgCopyAnswer((__bridge CFStringRef)key);
  if (!v) return 0;
  id obj = CFBridgingRelease(v);
  return [obj isKindOfClass:NSNumber.class] ? [obj doubleValue] : 0;
}

static Screen screenInfo(void) {
  Screen s = {0, 0, 0};
  double w = gestaltNumber(@"main-screen-width"), h = gestaltNumber(@"main-screen-height");
  double scale = gestaltNumber(@"main-screen-scale");
  if (w > 0 && h > 0 && scale > 0) {
    s.width = w / scale;
    s.height = h / scale;
    s.scale = scale;
  }
  if (s.width <= 0 && AX.axElement) {
    CGRect f = sendRect(sendObj(AX.axElement, @selector(systemWideElement)), @selector(frame));
    if (!CGRectIsNull(f) && f.size.width >= 100 && f.size.height >= 100) {
      s.width = f.size.width;
      s.height = f.size.height;
    }
  }
  return s;
}

static NSDictionary* screenDict(Screen s) {
  return @{@"width" : @(s.width), @"height" : @(s.height), @"scale" : @(s.scale)};
}

#pragma mark - Processes and apps

static NSString* pathOfPid(pid_t pid) {
  char buf[4096];
  int n = proc_pidpath(pid, buf, sizeof buf);
  return n > 0 ? [NSString stringWithUTF8String:buf] : nil;
}

static NSString* withoutPrivate(NSString* path) {
  return [path hasPrefix:@"/private/"] ? [path substringFromIndex:8] : path;
}

static NSString* bundleIdOfPid(pid_t pid) {
  NSString* path = pathOfPid(pid);
  for (NSString* p = path.stringByDeletingLastPathComponent; p.length > 1; p = p.stringByDeletingLastPathComponent) {
    if ([p.pathExtension isEqualToString:@"app"] || [p.pathExtension isEqualToString:@"appex"]) {
      NSDictionary* info = [NSDictionary dictionaryWithContentsOfFile:[p stringByAppendingPathComponent:@"Info.plist"]];
      if (info[@"CFBundleIdentifier"]) return info[@"CFBundleIdentifier"];
    }
  }
  return path.lastPathComponent;
}

static id workspace(void) { return sendObj(NSClassFromString(@"LSApplicationWorkspace"), @selector(defaultWorkspace)); }

static id proxyFor(NSString* bundleId) {
  Class cls = NSClassFromString(@"LSApplicationProxy");
  return responds(cls, @selector(applicationProxyForIdentifier:))
             ? ((id (*)(id, SEL, id))objc_msgSend)(cls, @selector(applicationProxyForIdentifier:), bundleId)
             : nil;
}

static NSArray<NSNumber*>* pidsInBundle(NSString* bundlePath) {
  NSMutableArray* out = [NSMutableArray array];
  if (!bundlePath.length) return out;
  NSString* prefix = [withoutPrivate(bundlePath) stringByAppendingString:@"/"];
  int bytes = proc_listpids(1 /* PROC_ALL_PIDS */, 0, NULL, 0);
  if (bytes <= 0) return out;
  NSMutableData* buf = [NSMutableData dataWithLength:(NSUInteger)bytes * 2];
  int got = proc_listpids(1, 0, buf.mutableBytes, (int)buf.length);
  const int32_t* pids = buf.bytes;
  for (int i = 0; i < got / (int)sizeof(int32_t); ++i) {
    if (pids[i] <= 0) continue;
    NSString* path = pathOfPid(pids[i]);
    if (path && [withoutPrivate(path) hasPrefix:prefix]) [out addObject:@(pids[i])];
  }
  return out;
}

#pragma mark - The accessibility tree

static NSString* typeOf(uint64_t traits, BOOL textOps) {
  if (traits & kTraitSearchField) return @"SearchField";
  if (gTraitSecure && (traits & gTraitSecure)) return @"SecureTextField";
  if ((gTraitTextEntry && (traits & gTraitTextEntry)) || textOps) return @"TextField";
  if (traits & kTraitKeyboardKey) return @"Key";
  if (gTraitToggle && (traits & gTraitToggle)) return @"Switch";
  if (traits & kTraitAdjustable) return @"Slider";
  if (traits & kTraitTabBar) return @"TabBar";
  if (traits & kTraitLink) return @"Link";
  if (traits & kTraitButton) return @"Button";
  if (traits & kTraitImage) return @"Image";
  if (traits & (kTraitStaticText | kTraitHeader)) return @"StaticText";
  return @"Other";
}

static NSArray<NSString*>* traitNames(uint64_t t) {
  NSMutableArray* out = [NSMutableArray array];
  struct {
    uint64_t bit;
    const char* name;
  } table[] = {
      {kTraitButton, "button"}, {kTraitLink, "link"}, {kTraitImage, "image"}, {kTraitSelected, "selected"},
      {kTraitKeyboardKey, "keyboardKey"}, {kTraitStaticText, "staticText"}, {kTraitNotEnabled, "notEnabled"},
      {kTraitSearchField, "searchField"}, {kTraitAdjustable, "adjustable"}, {kTraitTabBar, "tabBar"},
      {kTraitHeader, "header"}, {gTraitToggle, "toggle"}, {gTraitTextEntry, "textEntry"},
      {gTraitSecure, "secure"}, {gTraitIsEditing, "editing"}, {gTraitBackButton, "backButton"},
      {gTraitTabButton, "tabButton"},
  };
  for (size_t i = 0; i < sizeof table / sizeof table[0]; ++i)
    if (table[i].bit && (t & table[i].bit)) [out addObject:@(table[i].name)];
  return out;
}

static NSDictionary* rectDict(CGRect f) {
  return @{
    @"x" : @(round(f.origin.x * 10) / 10),
    @"y" : @(round(f.origin.y * 10) / 10),
    @"width" : @(round(f.size.width * 10) / 10),
    @"height" : @(round(f.size.height * 10) / 10)
  };
}

@interface Collector : NSObject
@property(nonatomic) NSMutableArray<NSDictionary*>* nodes;
@property(nonatomic) NSUInteger maxNodes, maxDepth;
@property(nonatomic) CGRect screen;
@property(nonatomic) BOOL offscreen, truncated;
@end
@implementation Collector
@end

// Depth first, parents before children. An element without an area on screen is left out,
// its children are not.
static void collect(Collector* c, id el, NSInteger parent, NSUInteger depth, NSString* app, pid_t pid) {
  if (!el || depth > c.maxDepth) return;
  if (c.nodes.count >= c.maxNodes) {
    c.truncated = YES;
    return;
  }
  if (responds(el, @selector(isValid)) && !sendBool(el, @selector(isValid))) return;

  CGRect f = sendRect(el, @selector(frame));
  BOOL hasArea = !CGRectIsNull(f) && f.size.width > 0.5 && f.size.height > 0.5;
  BOOL onScreen = hasArea && CGRectIntersectsRect(f, c.screen);
  NSInteger me = parent;
  if (hasArea && (onScreen || c.offscreen)) {
    NSString* label = stringOf(sendObj(el, @selector(label)));
    NSString* value = stringOf(sendObj(el, @selector(value)));
    id identObj = sendObj(el, @selector(identifier));
    // UIKit answers "0" for a view nobody named.
    NSString* ident = [identObj isKindOfClass:NSString.class] && [identObj length] && ![identObj isEqualToString:@"0"] ? identObj : nil;
    NSString* hint = stringOf(sendObj(el, @selector(hint)));
    uint64_t traits = sendU64(el, @selector(traits));
    NSMutableDictionary* n = [NSMutableDictionary dictionary];
    n[@"i"] = @(c.nodes.count);
    n[@"parent"] = @(parent);
    n[@"depth"] = @(depth);
    n[@"type"] = typeOf(traits, sendBool(el, @selector(hasTextOperations)));
    if (label) n[@"label"] = label;
    if (value) n[@"value"] = value;
    if (ident) n[@"identifier"] = ident;
    if (hint) n[@"hint"] = hint;
    n[@"traits"] = traitNames(traits);
    n[@"rect"] = rectDict(f);
    n[@"enabled"] = @((traits & kTraitNotEnabled) == 0);
    if (traits & kTraitSelected) n[@"selected"] = @YES;
    if (gTraitIsEditing && (traits & gTraitIsEditing)) n[@"focused"] = @YES;
    if (!onScreen) n[@"offscreen"] = @YES;
    if (app) n[@"app"] = app;
    n[@"pid"] = @(pid);
    [c.nodes addObject:n];
    me = (NSInteger)c.nodes.count - 1;
  }

  NSArray* kids = sendObj(el, @selector(children));
  if (![kids isKindOfClass:NSArray.class]) return;
  for (id kid in kids) {
    if (c.nodes.count >= c.maxNodes) {
      c.truncated = YES;
      break;
    }
    @autoreleasepool {
      collect(c, kid, me, depth + 1, app, pid);
    }
  }
}

// The processes that own the screen, in the order first found by hit-testing a few points:
// the app in front, SpringBoard's alerts and the keyboard. The status bar's row is left out,
// SpringBoard draws it over every app.
static NSArray<NSNumber*>* screenOwners(Screen s) {
  NSMutableArray<NSNumber*>* pids = [NSMutableArray array];
  AXUIElementRef sys = AX.createSystemWide();
  if (!sys) return pids;
  if (AX.setTimeout) AX.setTimeout(sys, 1.0f);
  const double px[] = {0.5, 0.5, 0.5, 0.25, 0.75, 0.5, 0.5, 0.15, 0.85};
  const double py[] = {0.5, 0.3, 0.7, 0.5, 0.5, 0.88, 0.97, 0.15, 0.85};
  for (size_t i = 0; i < sizeof px / sizeof px[0]; ++i) {
    AXUIElementRef hit = NULL;
    pid_t pid = 0;
    if (AX.elementAtPosition(sys, (float)(s.width * px[i]), (float)(s.height * py[i]), &hit) == 0 && hit) AX.getPid(hit, &pid);
    if (hit) CFRelease(hit);
    if (pid > 0 && ![pids containsObject:@(pid)]) [pids addObject:@(pid)];
  }
  CFRelease(sys);
  return pids;
}

static id appElement(pid_t pid) {
  AXUIElementRef ref = AX.createApp(pid);
  if (!ref) return nil;
  if (AX.setTimeout) AX.setTimeout(ref, 1.0f);
  id el = ((id (*)(id, SEL, AXUIElementRef))objc_msgSend)(AX.axElement, @selector(elementWithAXUIElement:), ref);
  CFRelease(ref);
  return el;
}

static NSDictionary* treeCommand(NSDictionary* req) {
  Screen s = screenInfo();
  if (s.width <= 0) return failure(@"cannot tell the screen's size");

  Collector* c = [Collector new];
  c.nodes = [NSMutableArray array];
  c.maxNodes = [req[@"maxNodes"] unsignedIntegerValue] ?: 1500;
  c.maxDepth = [req[@"maxDepth"] unsignedIntegerValue] ?: 60;
  c.screen = CGRectMake(0, 0, s.width, s.height);
  c.offscreen = [req[@"offscreen"] boolValue];

  NSMutableArray* apps = [NSMutableArray array];
  NSDate* start = [NSDate date];
  for (NSNumber* pidNum in screenOwners(s)) {
    pid_t pid = pidNum.intValue;
    id app = appElement(pid);
    if (!app) continue;
    NSString* bundle = stringOf(sendObj(app, @selector(bundleId))) ?: bundleIdOfPid(pid);
    // Home Screen widgets draw in WidgetKit's renderers, whose elements stand at their own
    // origin; SpringBoard's elements have the same widgets where they are.
    if ([bundle hasPrefix:@"com.apple.chrono."]) continue;
    NSUInteger before = c.nodes.count;
    @autoreleasepool {
      NSArray* kids = sendObj(app, @selector(children));
      if (![kids isKindOfClass:NSArray.class] || !kids.count) kids = sendObj(app, @selector(explorerElements));
      if ([kids isKindOfClass:NSArray.class]) {
        for (id kid in kids) {
          @autoreleasepool {
            collect(c, kid, -1, 0, bundle, pid);
          }
        }
      }
    }
    CGRect frame = sendRect(app, @selector(frame));
    [apps addObject:@{
      @"pid" : @(pid),
      @"bundleId" : bundle ?: @"",
      @"name" : stringOf(sendObj(app, @selector(label))) ?: @"",
      @"frame" : CGRectIsNull(frame) ? @{} : rectDict(frame),
      @"nodes" : @(c.nodes.count - before)
    }];
  }
  return @{
    @"ok" : @YES,
    @"screen" : screenDict(s),
    @"apps" : apps,
    @"nodes" : c.nodes,
    @"truncated" : @(c.truncated),
    @"ms" : @((int)(-[start timeIntervalSinceNow] * 1000))
  };
}

// The app in front: the first app found on screen, not a process drawing for one (WebKit's
// web content, an extension).
static NSDictionary* foregroundCommand(void) {
  NSArray<NSNumber*>* pids = screenOwners(screenInfo());
  if (!pids.count) return failure(@"no app answers on the screen");
  pid_t pid = pids.firstObject.intValue;
  for (NSNumber* p in pids) {
    if ([pathOfPid(p.intValue) containsString:@".app/"]) {
      pid = p.intValue;
      break;
    }
  }
  id app = appElement(pid);
  CGRect frame = sendRect(app, @selector(frame));
  return @{
    @"ok" : @YES,
    @"pid" : @(pid),
    @"bundleId" : stringOf(sendObj(app, @selector(bundleId))) ?: bundleIdOfPid(pid) ?: @"",
    @"name" : stringOf(sendObj(app, @selector(label))) ?: @"",
    @"frame" : CGRectIsNull(frame) ? @{} : rectDict(frame)
  };
}

#pragma mark - Text

// The element that takes typed text in an app: its first responder. An AXElement keeps what
// it read once, so each look is through a new app element.
static id textTargetIn(pid_t pid) {
  id app = appElement(pid);
  return sendObj(app, @selector(firstResponder)) ?: sendObj(app, @selector(elementForTextInsertionAndDeletion));
}

// {"cmd":"type"} inserts at the cursor, {"cmd":"fill"} replaces the field's text. insertText:
// and setValue: return nothing: the answer says whether the field's value changed, by which
// a tool knows whether it took.
static NSDictionary* textCommand(NSDictionary* req, BOOL replace) {
  NSString* text = req[@"text"];
  if (![text isKindOfClass:NSString.class]) return failure(@"text is missing");
  id target = nil;
  pid_t pid = 0;
  for (NSNumber* p in screenOwners(screenInfo())) {
    if ((target = textTargetIn(p.intValue))) {
      pid = p.intValue;
      break;
    }
  }
  if (!target) return failure(@"no text field has the focus");
  SEL sel = replace ? @selector(setValue:) : @selector(insertText:);
  if (!responds(target, sel)) return failure([NSString stringWithFormat:@"the focused element has no %@", NSStringFromSelector(sel)]);
  uint64_t traits = sendU64(target, @selector(traits));
  BOOL secure = gTraitSecure && (traits & gTraitSecure);
  NSString* before = stringOf(sendObj(target, @selector(value))) ?: @"";
  ((void (*)(id, SEL, id))objc_msgSend)(target, sel, text);
  NSString* after = before;
  for (int i = 0; i < 10 && [after isEqualToString:before]; ++i) {
    usleep(50000);
    after = stringOf(sendObj(textTargetIn(pid), @selector(value))) ?: @"";
  }
  return @{
    @"ok" : @YES,
    @"changed" : @(![after isEqualToString:before] || (replace && [after isEqualToString:text])),
    @"value" : secure ? @"" : after,
    @"type" : typeOf(traits, sendBool(target, @selector(hasTextOperations))),
    @"secure" : @(secure)
  };
}

#pragma mark - Apps

static NSDictionary* appsCommand(void) {
  id ws = workspace();
  NSArray* all = sendObj(ws, @selector(allInstalledApplications));
  if (![all isKindOfClass:NSArray.class]) all = sendObj(ws, @selector(allApplications));
  if (![all isKindOfClass:NSArray.class]) return failure(@"LSApplicationWorkspace lists no apps");
  NSMutableArray* out = [NSMutableArray array];
  for (id p in all) {
    NSString* ident = stringOf(sendObj(p, @selector(bundleIdentifier)));
    if (!ident) continue;
    NSArray* tags = sendObj(p, @selector(appTags));
    BOOL hidden = ([tags isKindOfClass:NSArray.class] && [tags containsObject:@"hidden"]) || sendBool(p, @selector(isLaunchProhibited));
    NSURL* url = sendObj(p, @selector(bundleURL));
    [out addObject:@{
      @"bundleId" : ident,
      @"name" : stringOf(sendObj(p, @selector(localizedName))) ?: stringOf(sendObj(p, @selector(itemName))) ?: ident,
      @"type" : stringOf(sendObj(p, @selector(applicationType))) ?: @"",
      @"hidden" : @(hidden),
      @"path" : [url isKindOfClass:NSURL.class] ? url.path : @""
    }];
  }
  [out sortUsingDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES] ]];
  return @{@"ok" : @YES, @"apps" : out};
}

static NSString* bundleIdOf(NSDictionary* req) {
  NSString* ident = req[@"bundleId"];
  return [ident isKindOfClass:NSString.class] && ident.length ? ident : nil;
}

static NSDictionary* launchCommand(NSDictionary* req) {
  NSString* ident = bundleIdOf(req);
  if (!ident) return failure(@"bundleId is missing");
  id ws = workspace();
  if (!responds(ws, @selector(openApplicationWithBundleID:))) return failure(@"no openApplicationWithBundleID:");
  if (!((BOOL (*)(id, SEL, id))objc_msgSend)(ws, @selector(openApplicationWithBundleID:), ident))
    return failure([NSString stringWithFormat:@"iOS did not open %@", ident]);
  return @{@"ok" : @YES};
}

// Ends every process running from the app's bundle (its extensions too), as swiping it away
// in the app switcher does.
static NSDictionary* terminateCommand(NSDictionary* req) {
  NSString* ident = bundleIdOf(req);
  if (!ident) return failure(@"bundleId is missing");
  NSURL* url = sendObj(proxyFor(ident), @selector(bundleURL));
  if (![url isKindOfClass:NSURL.class]) return failure([NSString stringWithFormat:@"no app %@", ident]);
  NSArray<NSNumber*>* pids = pidsInBundle(url.path);
  for (NSNumber* pid in pids) kill(pid.intValue, SIGKILL);
  return @{@"ok" : @YES, @"killed" : pids};
}

static NSDictionary* openURLCommand(NSDictionary* req) {
  NSString* s = req[@"url"];
  NSURL* url = [s isKindOfClass:NSString.class] ? [NSURL URLWithString:s] : nil;
  if (!url) return failure(@"url is missing or malformed");
  id ws = workspace();
  BOOL ok = NO;
  if (responds(ws, @selector(openSensitiveURL:withOptions:)))
    ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws, @selector(openSensitiveURL:withOptions:), url, @{});
  if (!ok && responds(ws, @selector(openURL:))) ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, @selector(openURL:), url);
  return ok ? @{@"ok" : @YES} : failure([NSString stringWithFormat:@"iOS did not open %@", s]);
}

static NSDictionary* infoCommand(void) {
  NSDictionary* version = [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
  char machine[64] = {0};
  size_t len = sizeof machine - 1;
  sysctlbyname("hw.machine", machine, &len, NULL, 0);
  return @{
    @"ok" : @YES,
    @"protocol" : @(kProtocol),
    @"iosVersion" : version[@"ProductVersion"] ?: @"",
    @"iosBuild" : version[@"ProductBuildVersion"] ?: @"",
    @"model" : @(machine),
    @"screen" : screenDict(screenInfo()),
    @"homeReady" : @(homeReady()),
    @"accessibility" : @(gAXOn)
  };
}

#pragma mark - Requests

static NSDictionary* handle(NSDictionary* req) {
  NSString* cmd = req[@"cmd"];
  if (![cmd isKindOfClass:NSString.class]) return failure(@"cmd is missing");
  if ([cmd isEqualToString:@"info"]) return infoCommand();
  if ([cmd isEqualToString:@"apps"]) return appsCommand();
  if ([cmd isEqualToString:@"launch"]) return launchCommand(req);
  if ([cmd isEqualToString:@"terminate"]) return terminateCommand(req);
  if ([cmd isEqualToString:@"openurl"]) return openURLCommand(req);
  BOOL screen = [cmd isEqualToString:@"tree"] || [cmd isEqualToString:@"foreground"] || [cmd isEqualToString:@"type"] ||
                [cmd isEqualToString:@"fill"];
  if (!screen) return failure([NSString stringWithFormat:@"unknown cmd %@", cmd]);
  if (!homeReady()) return failure(@"iOS is still starting");
  // Just switched on, apps load their accessibility bundles first: until then nothing on
  // screen answers a hit test.
  if (ensureAX()) {
    for (int i = 0; i < 25 && !screenOwners(screenInfo()).count; ++i) usleep(200000);
    usleep(300000);
  }
  if ([cmd isEqualToString:@"tree"]) return treeCommand(req);
  if ([cmd isEqualToString:@"foreground"]) return foregroundCommand();
  return textCommand(req, [cmd isEqualToString:@"fill"]);
}

static NSData* answerLine(NSDictionary* answer) {
  NSData* json = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
  NSMutableData* line = json ? [json mutableCopy] : [@"{\"ok\":false,\"error\":\"the answer is not JSON\"}" dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
  [line appendBytes:"\n" length:1];
  return line;
}

static BOOL writeAll(int fd, NSData* data) {
  const uint8_t* p = data.bytes;
  size_t left = data.length;
  while (left) {
    ssize_t n = write(fd, p, left);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return NO;
    p += n;
    left -= (size_t)n;
  }
  return YES;
}

// Reads a connection's requests on a background queue. Each is answered on the main queue,
// where every accessibility call is made, so that two never overlap.
static void serveClient(int fd) {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSMutableData* buf = [NSMutableData data];
    uint8_t chunk[16384];
    for (;;) {
      ssize_t n = read(fd, chunk, sizeof chunk);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      [buf appendBytes:chunk length:(NSUInteger)n];
      if (buf.length > kMaxRequest) break;
      const uint8_t* nl;
      while ((nl = memchr(buf.bytes, '\n', buf.length))) {
        NSUInteger len = (NSUInteger)(nl - (const uint8_t*)buf.bytes);
        NSData* lineData = [buf subdataWithRange:NSMakeRange(0, len)];
        [buf replaceBytesInRange:NSMakeRange(0, len + 1) withBytes:NULL length:0];
        if (!lineData.length) continue;
        id req = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        __block NSDictionary* answer;
        if (![req isKindOfClass:NSDictionary.class]) {
          answer = failure(@"the request is not a JSON object");
        } else {
          dispatch_sync(dispatch_get_main_queue(), ^{
            @autoreleasepool {
              @try {
                answer = handle(req);
              } @catch (NSException* e) {
                answer = failure([NSString stringWithFormat:@"%@: %@", e.name, e.reason]);
              }
            }
          });
          if (req[@"id"]) {
            NSMutableDictionary* m = [answer mutableCopy];
            m[@"id"] = req[@"id"];
            answer = m;
          }
        }
        if (!writeAll(fd, answerLine(answer))) goto done;
      }
    }
  done:
    close(fd);
  });
}

static int listenSocket(void) {
  [NSFileManager.defaultManager createDirectoryAtPath:kDir withIntermediateDirectories:YES attributes:nil error:nil];
  unlink(kSocket.fileSystemRepresentation);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  struct sockaddr_un addr = {0};
  addr.sun_family = AF_UNIX;
  strlcpy(addr.sun_path, kSocket.fileSystemRepresentation, sizeof addr.sun_path);
  addr.sun_len = (uint8_t)SUN_LEN(&addr);
  if (bind(fd, (struct sockaddr*)&addr, sizeof addr) != 0 || listen(fd, 16) != 0) {
    logLine(@"cannot listen on %@: %s", kSocket, strerror(errno));
    close(fd);
    return -1;
  }
  chmod(kSocket.fileSystemRepresentation, 0600);
  return fd;
}

int main(int argc, char** argv) {
  @autoreleasepool {
    signal(SIGPIPE, SIG_IGN);
    if (!loadPrivate()) logLine(@"accessibility interfaces missing: tree requests will fail");
    // `idroid-automation --once '{"cmd":"tree"}'`: one answer on stdout (scripts/run.sh).
    if (argc > 2 && strcmp(argv[1], "--once") == 0) {
      id req = [NSJSONSerialization JSONObjectWithData:[@(argv[2]) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
      NSData* line = answerLine([req isKindOfClass:NSDictionary.class] ? handle(req) : failure(@"the request is not a JSON object"));
      axRestore();
      fwrite(line.bytes, 1, line.length, stdout);
      return 0;
    }
    int lfd = listenSocket();
    if (lfd < 0) return 1;
    logLine(@"listening on %@", kSocket);
    dispatch_source_t accepts = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)lfd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(accepts, ^{
      int cfd = accept(lfd, NULL, NULL);
      if (cfd >= 0) serveClient(cfd);
    });
    dispatch_resume(accepts);
    dispatch_source_t idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(idle, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), 60 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(idle, ^{
      axIdleCheck();
    });
    dispatch_resume(idle);
    // launchd ends it with SIGTERM (iOS shutting down): accessibility goes back first, as it
    // is a setting that outlives the boot.
    signal(SIGTERM, SIG_IGN);
    dispatch_source_t term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(term, ^{
      axRestore();
      exit(0);
    });
    dispatch_resume(term);
    dispatch_main();
  }
}
