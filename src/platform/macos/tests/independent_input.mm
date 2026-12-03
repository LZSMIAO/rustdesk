// Run in an unlocked graphical session with Accessibility permission.
// xcrun clang++ -std=c++17 -fobjc-arc -framework AppKit -framework Carbon -framework ApplicationServices \
//   src/platform/macos/{independent_mouse.mm,tests/independent_input.mm} -o /tmp/rd-input-test && /tmp/rd-input-test
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <array>
#include <cstdio>
#include <unistd.h>

extern "C" {
bool rd_independent_mouse_move(int, int, int, bool, uint64_t, int *, int *);
bool rd_independent_mouse_button(int, unsigned, bool, uint64_t);
bool rd_independent_text(int, const uint8_t *, size_t, uint64_t);
bool rd_independent_keycode(int, uint16_t, bool, uint64_t);
void rd_independent_mouse_reset(int);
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
        exit(app.keyWindow == windows.lastObject ? 0 : 1);
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ _exit(9); });
    [app run];
}

struct Target { long window; int x, y; };

static bool move(const Target &t, int id, int dx) {
    NSPoint point = NSMakePoint(t.x + dx, NSMaxY(NSScreen.screens.firstObject.frame) - t.y);
    if ([NSWindow windowNumberAtPoint:point belowWindowWithWindowNumber:0] != t.window) return false;
    int x = 0, y = 0;
    return rd_independent_mouse_move(id, t.x + dx, t.y, false, 0, &x, &y);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setbuf(stdout, nullptr);
        if (argc == 2 && !strcmp(argv[1], "--fixture")) { fixture(); return 0; }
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
        for (int i = 0; i < 3; ++i) {
            ok &= move(targets[i], i, 0) && rd_independent_mouse_button(i, 0, true, 0);
        }
        for (int i = 0; i < 3; ++i) ok &= move(targets[i], i, 50 + 18 * i);
        for (int i = 2; i >= 0; --i) ok &= rd_independent_mouse_button(i, 0, false, 0);
        for (int i = 0; i < 3; ++i) {
            ok &= rd_independent_keycode(i, keycodes[i], true, 0);
            ok &= rd_independent_keycode(i, keycodes[i], false, 0);
            ok &= rd_independent_text(i, letters + i, 1, 0);
            const uint8_t composed[] = "漢🙂";
            ok &= rd_independent_text(i, composed, sizeof(composed) - 1, 0);
            ok &= rd_independent_keycode(i, 0x33, true, 0);
            ok &= rd_independent_keycode(i, 0x33, true, 0);
            ok &= !rd_independent_text(i, letters + i, 1, NSEventModifierFlagCommand);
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
            if (i < 3) {
                NSString *prefix = [NSString stringWithFormat:@"%c%c", letters[i], letters[i]];
                ok &= [s hasPrefix:prefix] && s.length > 2 && s.length < alphabet.length
                    && s.length < previousLength && [alphabet hasSuffix:[s substringFromIndex:MIN((NSUInteger)2, s.length)]];
                previousLength = s.length;
            } else ok &= [s isEqualToString:alphabet];
            printf("Window %d: %s\n", i + 1, s.UTF8String);
        }
        fclose(output);
        [child waitUntilExit];
        return ok && child.terminationStatus == 0 ? 0 : 1;
    }
}
