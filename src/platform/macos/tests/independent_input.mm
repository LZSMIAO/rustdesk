// Run in an unlocked graphical session with Accessibility permission.
// Run the resulting binary with --windows, --clipboard and --cursor for the additional checks.
// xcrun clang++ -std=c++17 -fobjc-arc -framework AppKit -framework Carbon -framework ApplicationServices \
//   src/platform/macos/{independent_mouse.mm,tests/independent_input.mm} -o /tmp/rd-input-test && /tmp/rd-input-test
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <unistd.h>

extern "C" {
void rd_independent_cursor_start(int, const uint8_t *, size_t, uint32_t);
bool rd_independent_mouse_move(int, int, int, bool, uint64_t, int *, int *);
bool rd_independent_mouse_button(int, unsigned, bool, uint64_t);
bool rd_independent_text(int, const uint8_t *, size_t, uint64_t);
bool rd_independent_keycode(int, uint16_t, bool, uint64_t);
void rd_independent_mouse_reset(int);
void rd_independent_clipboard_permission(int, bool);
}

static NSString *const alphabet = @"ABCDEFGHIJKLMNOPQRSTUVWXYZ";

static void fixture() {
    NSApplication *app = NSApplication.sharedApplication;
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [app finishLaunching];
    NSMutableArray<NSWindow *> *windows = [NSMutableArray array];
    NSMutableArray<NSTextView *> *fields = [NSMutableArray array];
    NSRect screen = NSScreen.screens.firstObject.frame;
    for (int i = 0; i < 4; ++i) {
        NSRect frame = NSMakeRect(70 + (i % 2) * 340, NSMaxY(screen) - 245 - (i / 2) * 190, 305, 125);
        NSWindow *w = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreBuffered defer:NO];
        w.title = [NSString stringWithFormat:@"RustDesk input test %d", i + 1];
        w.level = NSFloatingWindowLevel;
        NSTextView *field = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 305, 125)];
        field.font = [NSFont monospacedSystemFontOfSize:15 weight:NSFontWeightRegular];
        field.textContainerInset = NSMakeSize(5, 5);
        field.string = alphabet;
        w.contentView = field;
        [w makeFirstResponder:field];
        [w orderFrontRegardless];
        [windows addObject:w];
        [fields addObject:field];
        NSPoint p = [w convertPointToScreen:NSMakePoint(12, 111)];
        printf("%ld %.0f %.0f\n", (long)w.windowNumber, p.x, NSMaxY(screen) - p.y);
    }
    [windows.lastObject makeKeyAndOrderFront:nil];
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) {
        // The parent signals when all three independent streams have completed.
        struct timeval timeout = {};
        fd_set input;
        FD_ZERO(&input);
        FD_SET(STDIN_FILENO, &input);
        if (select(1, &input, nullptr, nullptr, &timeout) <= 0) return;
        for (NSTextView *field in fields) printf("%s\n", field.string.UTF8String);
        exit(0);
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ _exit(9); });
    [app run];
}

struct Target { long window; int x, y; };

// Inspect only windows owned by this test process. No screen capture or user input is required.
static NSWindow *cursorAt(CGPoint point) {
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    for (NSWindow *w in NSApp.windows) {
        if (w.visible && w.ignoresMouseEvents && !w.canBecomeKeyWindow
            && NSWidth(w.frame) < 180 && NSHeight(w.frame) < 50
            && std::abs(NSMinX(w.frame) - (point.x - 2)) < 1
            && std::abs(NSMaxY(w.frame) - (top - point.y + 2)) < 1) return w;
    }
    return nil;
}

static bool visibleArrow(NSWindow *w, bool red) {
    NSView *v = w.contentView;
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    if (!rep) return false;
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    const NSInteger arrowWidth = std::min<NSInteger>(rep.pixelsWide, 18 * rep.pixelsWide / NSWidth(v.bounds));
    int color = 0, dark = 0, light = 0;
    for (NSInteger x = 0; x < arrowWidth; ++x) {
        for (NSInteger y = 0; y < rep.pixelsHigh; ++y) {
            NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if (c.alphaComponent < 0.8) continue;
            if (red ? c.redComponent > c.blueComponent + 0.25 : c.blueComponent > c.redComponent + 0.25) ++color;
            if (MAX(c.redComponent, MAX(c.greenComponent, c.blueComponent)) < 0.25) ++dark;
            if (MIN(c.redComponent, MIN(c.greenComponent, c.blueComponent)) > 0.8) ++light;
        }
    }
    return color > 5 && dark > 3 && light > 3;
}

static bool checkCursorWindows() {
    NSApplication *app = NSApplication.sharedApplication;
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [app finishLaunching];
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (!screens.count) return false;
    const CGFloat top = NSMaxY(screens.firstObject.frame);
    auto point = [top](NSScreen *s, int offset) {
        return CGPointMake(round(NSMinX(s.frame) + offset), round(top - NSMinY(s.frame) - 80));
    };
    const CGPoint first = point(screens.firstObject, 65), second = point(screens.lastObject, 210);
    const CGPoint moved = point(screens.lastObject, 75);
    auto place = [](int id, CGPoint p) {
        int x = 0, y = 0;
        return rd_independent_mouse_move(id, p.x, p.y, false, 0, &x, &y);
    };
    NSWindow *key = app.keyWindow;
    rd_independent_cursor_start(1, (const uint8_t *)"Test A", 6, 0xffe13939);
    rd_independent_cursor_start(2, (const uint8_t *)"Test B", 6, 0xff226add);
    bool ok = place(1, first) && place(2, second);
    NSWindow *a = cursorAt(first), *b = cursorAt(second);
    ok &= a && b && a != b && visibleArrow(a, true) && visibleArrow(b, false);
    ok &= place(1, moved) && cursorAt(moved) == a && cursorAt(second) == b && !cursorAt(first);
    rd_independent_mouse_reset(1);
    ok &= !a.visible && b.visible && app.keyWindow == key;
    rd_independent_mouse_reset(2);
    ok &= !b.visible;
    printf("Two colored pointers, contrast, movement across %lu display(s), focus and cleanup: %s\n",
           (unsigned long)screens.count, ok ? "passed" : "failed");
    return ok;
}

static bool move(const Target &t, int id, int dx) {
    NSPoint point = NSMakePoint(t.x + dx, NSMaxY(NSScreen.screens.firstObject.frame) - t.y);
    for (int attempt = 0; [NSWindow windowNumberAtPoint:point belowWindowWithWindowNumber:0] != t.window; ++attempt) {
        if (attempt == 100) {
            fprintf(stderr, "Test window for peer %d is covered\n", id);
            return false;
        }
        usleep(10000);
    }
    int x = 0, y = 0;
    return rd_independent_mouse_move(id, t.x + dx, t.y, false, 0, &x, &y);
}

static CGRect windowBounds(long windowNumber) {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)windowNumber));
    CGRect frame = {};
    NSDictionary *info = windows.firstObject;
    if (info) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds], &frame);
    return frame;
}

static bool moveWindows(std::array<Target, 4> &targets) {
    std::array<CGRect, 3> before;
    int x = 0, y = 0;
    for (int i = 0; i < 3; ++i) {
        before[i] = windowBounds(targets[i].window);
        const int px = CGRectGetMidX(before[i]), py = CGRectGetMinY(before[i]) + 12;
        NSPoint point = NSMakePoint(px, NSMaxY(NSScreen.screens.firstObject.frame) - py);
        bool visible = false;
        for (int attempt = 0; attempt < 100; ++attempt) {
            visible = [NSWindow windowNumberAtPoint:point belowWindowWithWindowNumber:0] == targets[i].window;
            if (visible) break;
            usleep(10000);
        }
        if (!visible || !rd_independent_mouse_move(i, px, py, false, 0, &x, &y)
            || !rd_independent_mouse_button(i, 0, true, 0)) {
            fprintf(stderr, "Window %d title bar unavailable (visible=%d)\n", i + 1, visible);
            return false;
        }
    }
    for (int i = 0; i < 3; ++i) {
        const int dx = 12 + 4 * i, dy = 17 + 3 * i;
        if (!rd_independent_mouse_move(i, CGRectGetMidX(before[i]) + dx,
                CGRectGetMinY(before[i]) + 12 + dy, false, 0, &x, &y)) {
            fprintf(stderr, "Window %d rejected its move\n", i + 1);
            return false;
        }
        targets[i].x += dx;
        targets[i].y += dy;
    }
    for (int attempt = 0; attempt < 50; ++attempt) {
        if (windowBounds(targets[2].window).origin.x == before[2].origin.x + 20) break;
        usleep(10000);
    }
    for (int i = 2; i >= 0; --i) {
        const CGRect after = windowBounds(targets[i].window);
        const int dx = after.origin.x - before[i].origin.x, dy = after.origin.y - before[i].origin.y;
        printf("Window %d moved %d,%d\n", i + 1, dx, dy);
        if (!rd_independent_mouse_button(i, 0, false, 0) || dx != 12 + 4 * i || dy != 17 + 3 * i) return false;
    }
    return true;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setbuf(stdout, nullptr);
        if (argc == 2 && !strcmp(argv[1], "--fixture")) { fixture(); return 0; }
        if (argc == 2 && !strcmp(argv[1], "--cursor")) return checkCursorWindows() ? 0 : 1;
        if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
            fprintf(stderr, "Needs an unlocked Mac graphical session with Accessibility permission.\n");
            return 2;
        }
        [NSApplication sharedApplication];
        NSTask *child = [NSTask new];
        child.executableURL = [NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject];
        child.arguments = @[@"--fixture"];
        NSPipe *reader = [NSPipe pipe], *signal = [NSPipe pipe];
        child.standardOutput = reader;
        child.standardInput = signal;
        NSError *error = nil;
        if (![child launchAndReturnError:&error]) { NSLog(@"%@", error); return 2; }
        FILE *output = fdopen(dup(reader.fileHandleForReading.fileDescriptor), "r");
        if (!output) return 2;
        char line[256];
        std::array<Target, 4> targets = {};
        for (Target &target : targets) {
            if (!fgets(line, sizeof(line), output)
                || sscanf(line, "%ld %d %d", &target.window, &target.x, &target.y) != 3) return 2;
        }
        usleep(300000);
        const uint8_t letters[] = {'x', 'y', 'z'};
        const uint16_t keycodes[] = {7, 16, 6};
        bool ok = true;
        if (argc == 2 && !strcmp(argv[1], "--windows") && !moveWindows(targets)) return 1;
        const bool clipboardTest = argc == 2 && !strcmp(argv[1], "--clipboard");
        const NSInteger pasteboardVersion = NSPasteboard.generalPasteboard.changeCount;
        for (int i = 0; i < 3; ++i) {
            ok &= move(targets[i], i, 0) && rd_independent_mouse_button(i, 0, true, 0);
        }
        for (int i = 0; i < 3; ++i) ok &= move(targets[i], i, 50 + 18 * i);
        for (int i = 2; i >= 0; --i) ok &= rd_independent_mouse_button(i, 0, false, 0);
        if (clipboardTest) {
            for (int i = 0; i < 3; ++i) {
                rd_independent_clipboard_permission(i, true);
                // Keep three different selections before any peer pastes.
                ok &= rd_independent_keycode(i, i == 1 ? 7 : 8, true, NSEventModifierFlagCommand);
            }
        }
        for (int i = 0; i < 3; ++i) {
            ok &= rd_independent_keycode(i, keycodes[i], true, 0);
            ok &= rd_independent_keycode(i, keycodes[i], false, 0);
            ok &= rd_independent_text(i, letters + i, 1, 0);
            const uint8_t composed[] = "漢🙂";
            ok &= rd_independent_text(i, composed, sizeof(composed) - 1, 0);
            ok &= rd_independent_keycode(i, 0x33, true, 0);
            ok &= rd_independent_keycode(i, 0x33, true, 0);
            const uint8_t unsupported[] = "?";
            ok &= !rd_independent_text(i, unsupported, 1, NSEventModifierFlagCommand);
            if (clipboardTest) {
                ok &= rd_independent_keycode(i, 9, true, NSEventModifierFlagCommand);
                rd_independent_clipboard_permission(i, false);
                ok &= !rd_independent_keycode(i, 9, true, NSEventModifierFlagCommand);
                rd_independent_clipboard_permission(i, true);
                ok &= rd_independent_keycode(i, 9, true, NSEventModifierFlagCommand);
            }
            int x = 0, y = 0;
            ok &= !rd_independent_mouse_move(i, INT_MAX, INT_MAX, false, 0, &x, &y);
            ok &= !rd_independent_text(i, letters + i, 1, 0);
            rd_independent_mouse_reset(i);
            ok &= !rd_independent_text(i, letters + i, 1, 0);
        }
        [signal.fileHandleForWriting closeFile];
        NSUInteger previousLength = NSUIntegerMax;
        for (int i = 0; i < 4; ++i) {
            if (!fgets(line, sizeof(line), output)) return 2;
            NSString *s = [[NSString stringWithUTF8String:line] stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
            if (i < 3 && clipboardTest) {
                NSString *expected = [NSString stringWithFormat:@"%c%c%@", letters[i], letters[i], alphabet];
                ok &= [s isEqualToString:expected];
            } else if (i < 3) {
                NSString *prefix = [NSString stringWithFormat:@"%c%c", letters[i], letters[i]];
                ok &= [s hasPrefix:prefix] && s.length > 2 && s.length < alphabet.length
                    && s.length < previousLength && [alphabet hasSuffix:[s substringFromIndex:MIN((NSUInteger)2, s.length)]];
                previousLength = s.length;
            } else ok &= [s isEqualToString:alphabet];
            printf("Window %d: %s\n", i + 1, s.UTF8String);
        }
        fclose(output);
        [child waitUntilExit];
        if (clipboardTest) {
            bool unchanged = NSPasteboard.generalPasteboard.changeCount == pasteboardVersion;
            printf("System pasteboard change count unchanged: %s\n", unchanged ? "yes" : "no");
            ok &= unchanged;
        }
        return ok && child.terminationStatus == 0 ? 0 : 1;
    }
}
