// Build at the repository root with xcrun clang++ -std=c++17 -fobjc-arc,
// the AppKit, Carbon, ApplicationServices and WebKit frameworks, and both
// src/platform/macos/independent_mouse.mm and this test. Run on an unlocked Mac.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <WebKit/WebKit.h>
#include <array>
#include <cmath>
#include <fstream>
@interface EditorFixture : NSObject <WKNavigationDelegate>
@property(strong) NSString *root;
@property(strong) NSPanel *panel;
@property(strong) WKWebView *web;
@property(strong) NSTextField *native;
@end
@implementation EditorFixture
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)nav {
    [view evaluateJavaScript:@"['rich','plain','static','box'].map(id=>{const "
                             @"r=document.getElementById(id).getBoundingClientRect();return [r.left+10,r.top+12]})"
           completionHandler:^(NSArray *coords, NSError *error) {
               NSMutableString *geometry = [NSMutableString string];
               CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
               for (NSArray *p in coords) {
                   NSPoint w = [view convertPoint:NSMakePoint([p[0] doubleValue], [p[1] doubleValue]) toView:nil];
                   NSPoint point = [self.panel convertPointToScreen:w];
                   [geometry appendFormat:@"%d %ld %.0f %.0f\n", getpid(), (long)self.panel.windowNumber, point.x,
                                          top - point.y];
               }
               NSRect native = [self.native convertRect:self.native.bounds toView:nil];
               NSPoint n = [self.panel convertPointToScreen:NSMakePoint(NSMinX(native) + 9, NSMidY(native))];
               [geometry
                   appendFormat:@"%d %ld %.0f %.0f\n", getpid(), (long)self.panel.windowNumber, n.x, top - n.y];
               [geometry writeToFile:[self.root stringByAppendingPathComponent:@"geometry"]
                          atomically:YES
                            encoding:NSUTF8StringEncoding
                               error:nil];
           }];
}
@end
static int runFixture(const char *root) {
    @autoreleasepool {
        NSApplication *a = NSApplication.sharedApplication;
        [a setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [a finishLaunching];
        EditorFixture *fixture = [EditorFixture new];
        fixture.root = [NSString stringWithUTF8String:root];
        NSRect screen = NSScreen.screens.firstObject.frame;
        fixture.panel =
            [[NSPanel alloc] initWithContentRect:NSMakeRect(NSMinX(screen) + 65, NSMinY(screen) + 165, 460, 275)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
                                         backing:NSBackingStoreBuffered
                                           defer:NO];
        fixture.panel.hidesOnDeactivate = NO;
        fixture.panel.level = NSFloatingWindowLevel;
        fixture.panel.title = @"RustDesk disposable editor";
        NSView *content = [NSView new];
        fixture.panel.contentView = content;
        fixture.native = [[NSTextField alloc] initWithFrame:NSMakeRect(14, 9, 420, 28)];
        fixture.native.stringValue = @"Native item";
        [content addSubview:fixture.native];
        fixture.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 44, 460, 225)];
        fixture.web.navigationDelegate = fixture;
        [content addSubview:fixture.web];
        [fixture.web
            loadHTMLString:
                @"<!doctype html><meta charset=utf-8><style>*{box-sizing:border-box}body{margin:10px;font:16px "
                @"Menlo}#rich,#plain,p{margin:4px 0;border:1px solid "
                @"#555;width:416px;min-height:34px;padding:5px;font:16px Menlo}button{height:30px}</style><div "
                @"id='rich' contenteditable='true' role='textbox' aria-multiline='true'><p "
                @"style='margin:0;padding:0;border:0;min-height:20px'>ABCDEFGHIJKLMN</p></div><textarea "
                @"id='plain'>abcdefghijklm</textarea><p id='static'>Selectable plain sample</p><button id='box' "
                @"onclick='this.dataset.hit=Number(this.dataset.hit||0)+1'>Test</"
                @"button><script>window.edits=0;document.addEventListener('input',()=>edits++)</script>"
                   baseURL:nil];
        [fixture.panel orderFrontRegardless];
        [fixture.panel display];
        [NSTimer
            scheduledTimerWithTimeInterval:.1
                                   repeats:YES
                                     block:^(NSTimer *t) {
                                         if ([NSFileManager.defaultManager
                                                 fileExistsAtPath:[fixture.root
                                                                      stringByAppendingPathComponent:@"done"]]) {
                                             [fixture.panel orderOut:nil];
                                             exit(0);
                                         }
                                         [fixture.web
                                             evaluateJavaScript:
                                                 @"({events:window.edits,rich:document.getElementById('rich')?."
                                                 @"textContent,plain:document.getElementById('plain')?.value,"
                                                 @"selected:window.getSelection()?.toString(),clicks:Number("
                                                 @"document.getElementById('box')?.dataset.hit||0)})"
                                              completionHandler:^(NSDictionary *value, NSError *err) {
                                                  if (!value || ![value isKindOfClass:NSDictionary.class])
                                                      return;
                                                  NSMutableDictionary *v = [value mutableCopy];
                                                  v[@"native"] = fixture.native.stringValue;
                                                  v[@"keyWindow"] = @(a.keyWindow.windowNumber);
                                                  v[@"pasteboardRevision"] =
                                                      @(NSPasteboard.generalPasteboard.changeCount);
                                                  [[NSJSONSerialization dataWithJSONObject:v options:0 error:nil]
                                                      writeToFile:[fixture.root
                                                                      stringByAppendingPathComponent:@"state.json"]
                                                       atomically:YES];
                                              }];
                                     }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            exit(2);
        });
        [a run];
        return 0;
    }
}

extern "C" {
void rd_independent_cursor_start(int, const uint8_t *, size_t, uint32_t);
bool rd_independent_mouse_move(int, int, int, bool, uint64_t, int *, int *);
bool rd_independent_mouse_button(int, unsigned, bool, uint64_t);
bool rd_independent_text(int, const uint8_t *, size_t, uint64_t);
bool rd_independent_keycode(int, uint16_t, bool, uint64_t);
void rd_independent_clipboard_permission(int, bool);
void rd_independent_mouse_reset(int);
int rd_independent_take_shape(int);
}
struct TargetPoint {
    int pid;
    int window;
    int x;
    int y;
};
static bool pointAndMove(int peer, TargetPoint point, int dx = 0) {
    const CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    NSPoint location = NSMakePoint(point.x + dx, top - point.y);
    NSInteger win = [NSWindow windowNumberAtPoint:location belowWindowWithWindowNumber:0];
    while (win > 0 &&
           [[NSApp windowWithWindowNumber:win] isKindOfClass:NSClassFromString(@"RDIndependentCursorPanel")])
        win = [NSWindow windowNumberAtPoint:location belowWindowWithWindowNumber:win];
    if (win != point.window)
        return false;
    NSArray *windows =
        CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)win));
    if ([windows.firstObject[(__bridge id)kCGWindowOwnerPID] intValue] != point.pid)
        return false;
    int x, y;
    return rd_independent_mouse_move(peer, point.x + dx, point.y, false, 0, &x, &y);
}
static bool click(int peer, TargetPoint point, int drag = 0) {
    return pointAndMove(peer, point) && rd_independent_mouse_button(peer, 0, true, 0) &&
           (!drag || pointAndMove(peer, point, drag)) && rd_independent_mouse_button(peer, 0, false, 0);
}
static bool type(int peer, NSString *text) {
    return rd_independent_text(peer, (const uint8_t *)text.UTF8String,
                               [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding], 0);
}
static NSDictionary *state(NSString *root) {
    NSData *data = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:@"state.json"]];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}
static void pump(double t) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:t]]; }
static bool hostMarkerVisible() {
    NSPoint pos = NSEvent.mouseLocation;
    for (NSWindow *win in NSApp.windows) {
        if (win.visible && [win isKindOfClass:NSClassFromString(@"RDIndependentCursorPanel")] &&
            fabs(NSMinX(win.frame) - (pos.x - 11)) < 1 && fabs(NSMaxY(win.frame) - (pos.y + 11)) < 1)
            return true;
    }
    return false;
}
static bool check(bool result, const char *operation) {
    if (!result) fprintf(stderr, "Failed: %s\n", operation);
    return result;
}
static bool exercise(NSString *root, pid_t owner) {
    std::ifstream geometry([[root stringByAppendingPathComponent:@"geometry"] fileSystemRepresentation]);
    std::array<TargetPoint, 5> points;
    for (auto &p : points)
        if (!(geometry >> p.pid >> p.window >> p.x >> p.y) || p.pid != owner)
            return false;
    auto initial = state(root);
    rd_independent_cursor_start(11, (const uint8_t *)"A", 1, 0xffbb2424);
    rd_independent_cursor_start(22, (const uint8_t *)"B", 1, 0xff2233bb);
    for (int peer : {11, 22})
        rd_independent_clipboard_permission(peer, true);
    bool ok = hostMarkerVisible() && pointAndMove(11, points[0]) && pointAndMove(22, points[3]);
    if (!ok) { fprintf(stderr, "Mac indicator or test window unavailable\n"); return false; }
    // Let the WebKit accessibility tree initialize a real hit target before comparing shapes.
    pump(.15);
    auto shapes = [](int expectedA, int expectedB) {
        int a = rd_independent_take_shape(11), b = rd_independent_take_shape(22);
        if (a == -2 || b == -2) {
            pump(.12);
            if (a == -2) a = rd_independent_take_shape(11);
            if (b == -2) b = rd_independent_take_shape(22);
        }
        if (a != expectedA || b != expectedB) fprintf(stderr, "Expected cursor shapes %d,%d; received %d,%d\n", expectedA, expectedB, a, b);
        return a == expectedA && b == expectedB;
    };
    ok &= shapes(1, 0);
    ok &= check(pointAndMove(11, points[3]) && pointAndMove(22, points[1]), "second hover position");
    ok &= shapes(0, 1);
    ok &= check(click(11, points[0], 65) && click(22, points[1], 65), "two drags");
    ok &= check(type(11, @"第一") && type(22, @"第二"), "independent typing");
    pump(.4);
    auto edited = state(root);
    ok &= check([edited[@"rich"] isEqual:@"第一HIJKLMN"] && [edited[@"plain"] isEqual:@"第二hijklm"] &&
          [edited[@"events"] intValue] >= 2 && [initial[@"keyWindow"] isEqual:edited[@"keyWindow"]], "two WebKit edits and focus");
    // Select a read-only passage, copy privately, then paste into the originally targeted control.
    ok &= check(click(11, points[2], 65) && rd_independent_text(11, (const uint8_t *)"c", 1, NSEventModifierFlagCommand), "select and copy passage");
    ok &= check(!type(11, @"read only"), "read-only protection");
    ok &= check(click(11, points[0]) && rd_independent_keycode(11, kVK_ANSI_A, true, NSEventModifierFlagCommand) &&
          rd_independent_text(11, (const uint8_t *)"v", 1, NSEventModifierFlagCommand), "paste into rich text");
    ok &= check(click(22, points[4], 65) && type(22, @"OK"), "inactive native field");
    ok &= check(click(22, points[3]), "button click");
    pump(.4);
    auto finalState = state(root);
    if (![finalState[@"rich"] isEqual:@"Selecta"]) fprintf(stderr,"Synthetic rich field after paste: %s\n", [finalState[@"rich"] UTF8String]);
    ok &= check([finalState[@"rich"] isEqual:@"Selecta"] && [finalState[@"plain"] isEqual:@"第二hijklm"] &&
          [finalState[@"native"] containsString:@"OK"] && [finalState[@"clicks"] intValue] == 1 &&
          [initial[@"pasteboardRevision"] isEqual:finalState[@"pasteboardRevision"]], "final editing and private clipboard");
    rd_independent_mouse_reset(11);
    ok &= check(hostMarkerVisible(), "Mac marker survives first disconnect");
    rd_independent_mouse_reset(22);
    ok &= check(!hostMarkerVisible(), "Mac marker removed on last disconnect");
    return ok;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--fixture"))
            return runFixture(argv[2]);
        if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess())
            return 2;
        NSMutableString *tmp = [NSTemporaryDirectory() mutableCopy];
        [tmp appendString:[@"rd-editor-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        if (![NSFileManager.defaultManager createDirectoryAtPath:tmp
                                     withIntermediateDirectories:NO
                                                      attributes:nil
                                                           error:nil])
            return 2;
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app finishLaunching];
        NSTask *child = [NSTask new];
        child.executableURL = [NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject];
        child.arguments = @[ @"--fixture", tmp ];
        bool ok = [child launchAndReturnError:nil];
        for (int i = 0; ok && i < 120 &&
                        (!state(tmp) || ![NSFileManager.defaultManager
                                            fileExistsAtPath:[tmp stringByAppendingPathComponent:@"geometry"]]);
             i++)
            pump(.05);
        if (ok)
            ok = exercise(tmp, child.processIdentifier);
        [@"" writeToFile:[tmp stringByAppendingPathComponent:@"done"]
              atomically:YES
                encoding:NSUTF8StringEncoding
                   error:nil];
        if (child.running)
            [child waitUntilExit];
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        printf(
            "WebKit editing, private selection and paste, independent cursor shapes, Mac pointer and click: %s\n",
            ok ? "passed" : "failed");
        return ok ? 0 : 1;
    }
}
