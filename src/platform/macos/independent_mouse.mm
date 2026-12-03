#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <algorithm>
#include <bitset>
#include <array>
#include <cmath>
#include <map>
#include <optional>

// AppKit needs both the screen point and the point within the recipient window.
// Quartz has no public setter for the latter. Never fall back to moving the system mouse.
extern "C" void CGEventSetWindowLocation(CGEventRef, CGPoint) __attribute__((weak_import));

namespace {
struct Window {
    CGWindowID id = 0;
    pid_t pid = 0;
    CGRect bounds = {};
};

struct Click {
    NSInteger number = 0;
    NSInteger count = 0;
    NSTimeInterval time = 0;
    CGPoint at = {};
    CGWindowID window = 0;
};

struct Mouse {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGPoint position = {};
    bool positioned = false;
    unsigned held = 0;
    CGPoint pressPoint = {};
    bool cancelledClick = false;
    bool clipboardAllowed = false;
    NSString *clipboard = nil;
    Window capture;
    Window editorWindow;
    id editor = nil;
    id accessibilityWindow = nil;
    id movableWindow = nil;
    CFIndex dragAnchor = -1;
    UInt32 deadKeys = 0;
    std::bitset<128> modifiers;

    void clearEditor() {
        editor = nil;
        accessibilityWindow = nil;
        editorWindow = {};
        deadKeys = 0;
    }
    std::array<Click, 5> clicks = {};
    Mouse() = default;
    Mouse(const Mouse &) = delete;
    ~Mouse() { if (source) CFRelease(source); }
};

// All calls, including teardown, are ordered on the AppKit main queue.
std::map<int, Mouse> mice;
uint16_t nextNumber = 0;

bool canPost() {
    if (!CGEventSetWindowLocation || !AXIsProcessTrusted()) return false;
    if (@available(macOS 10.15, *)) {
        if (!CGPreflightPostEventAccess()) return false;
    }
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return session && [session[(__bridge id)kCGSessionOnConsoleKey] boolValue]
        && ![session[@"CGSSessionScreenIsLocked"] boolValue];
}

Window windowInfo(CGWindowID number) {
    if (!number) return {};
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, number));
    NSDictionary *info = windows.firstObject;
    if (![info[(__bridge id)kCGWindowIsOnscreen] boolValue]) return {};
    const NSInteger layer = [info[(__bridge id)kCGWindowLayer] integerValue];
    if (layer < NSNormalWindowLevel || layer > NSFloatingWindowLevel) return {};
    Window target;
    target.id = number;
    target.pid = [info[(__bridge id)kCGWindowOwnerPID] intValue];
    if (target.pid <= 0 || !CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)info[(__bridge id)kCGWindowBounds], &target.bounds)) return {};
    return target;
}

Window targetAt(CGPoint point) {
    NSScreen *screen = NSScreen.screens.firstObject;
    if (!screen) return {};
    NSPoint cocoa = NSMakePoint(point.x, NSMaxY(screen.frame) - point.y);
    NSInteger n = [NSWindow windowNumberAtPoint:cocoa belowWindowWithWindowNumber:0];
    if (n <= 0 || n > UINT32_MAX) return {};
    return windowInfo(static_cast<CGWindowID>(n));
}

Window targetFor(const Mouse &mouse) {
    if (!mouse.held) return targetAt(mouse.position);
    Window target = windowInfo(mouse.capture.id);
    return target.pid == mouse.capture.pid ? target : Window{};
}

id attribute(AXUIElementRef element, CFStringRef key) {
    CFTypeRef result = nullptr;
    if (!element || AXUIElementCopyAttributeValue(element, key, &result) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(result);
}

bool writableText(AXUIElementRef element) {
    id role = attribute(element, kAXRoleAttribute);
    if (![role isEqual:(__bridge id)kAXTextAreaRole] && ![role isEqual:(__bridge id)kAXTextFieldRole]) return false;
    if ([attribute(element, kAXSubroleAttribute) isEqual:(__bridge id)kAXSecureTextFieldSubrole]) return false;
    Boolean writable = false;
    return AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute, &writable) == kAXErrorSuccess && writable;
}

void bindTarget(Mouse &mouse, const Window &target) {
    AXUIElementRef app = AXUIElementCreateApplication(target.pid);
    AXUIElementRef hit = nullptr;
    AXUIElementSetMessagingTimeout(app, 0.2);
    const AXError error = AXUIElementCopyElementAtPosition(app, mouse.position.x, mouse.position.y, &hit);
    CFRelease(app);
    if (error != kAXErrorSuccess || !hit) return;
    id element = CFBridgingRelease(hit);
    AXUIElementRef hitElement = (__bridge AXUIElementRef)element;
    id role = attribute(hitElement, kAXRoleAttribute);
    id window = [role isEqual:(__bridge id)kAXWindowRole] ? element : attribute(hitElement, kAXWindowAttribute);
    if (!window) return;
    // Match the accessible window against the actual on-screen window that was clicked.
    id pos = attribute((__bridge AXUIElementRef)window, kAXPositionAttribute);
    id size = attribute((__bridge AXUIElementRef)window, kAXSizeAttribute);
    CGPoint origin;
    CGSize dimensions;
    if (!pos || !size || CFGetTypeID((__bridge CFTypeRef)pos) != AXValueGetTypeID()
        || CFGetTypeID((__bridge CFTypeRef)size) != AXValueGetTypeID()
        || !AXValueGetValue((__bridge AXValueRef)pos, kAXValueTypeCGPoint, &origin)
        || !AXValueGetValue((__bridge AXValueRef)size, kAXValueTypeCGSize, &dimensions)
        || std::abs(origin.x - target.bounds.origin.x) > 1 || std::abs(origin.y - target.bounds.origin.y) > 1
        || std::abs(dimensions.width - target.bounds.size.width) > 1 || std::abs(dimensions.height - target.bounds.size.height) > 1) return;
    if (writableText(hitElement)) {
        mouse.editor = element;
        mouse.accessibilityWindow = window;
        mouse.editorWindow = target;
    } else if (mouse.position.y >= origin.y && mouse.position.y < origin.y + 23
               && ([element isEqual:window] || [element isEqual:attribute((__bridge AXUIElementRef)window, kAXTitleUIElementAttribute)])) {
        Boolean movable = false;
        if (AXUIElementIsAttributeSettable((__bridge AXUIElementRef)window, kAXPositionAttribute, &movable) == kAXErrorSuccess && movable)
            mouse.movableWindow = window;
    }
}

AXUIElementRef activeEditor(Mouse &mouse) {
    AXUIElementRef element = (__bridge AXUIElementRef)mouse.editor;
    if (!element || !canPost() || IsSecureEventInputEnabled()
        || windowInfo(mouse.editorWindow.id).pid != mouse.editorWindow.pid || !writableText(element)
        || ![attribute(element, kAXWindowAttribute) isEqual:mouse.accessibilityWindow]) {
        mouse.clearEditor();
        return nullptr;
    }
    return element;
}

bool replaceSelection(Mouse &mouse, NSString *text) {
    AXUIElementRef element = activeEditor(mouse);
    if (!element || !text) return false;
    return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute,
                                        (__bridge CFStringRef)text) == kAXErrorSuccess;
}

std::optional<CFRange> rangeValue(id value) {
    CFRange range;
    if (!value || CFGetTypeID((__bridge CFTypeRef)value) != AXValueGetTypeID()
        || !AXValueGetValue((__bridge AXValueRef)value, kAXValueTypeCFRange, &range)
        || range.location < 0 || range.length < 0 || range.length > LONG_MAX - range.location) return {};
    return range;
}

std::optional<CFRange> rangeFor(AXUIElementRef editor, CFStringRef attribute, id parameter) {
    if (!editor || !parameter) return {};
    CFTypeRef value = nullptr;
    if (AXUIElementCopyParameterizedAttributeValue(editor, attribute, (__bridge CFTypeRef)parameter, &value) != kAXErrorSuccess) return {};
    return rangeValue(CFBridgingRelease(value));
}

bool selectRange(AXUIElementRef editor, CFRange range) {
    id value = CFBridgingRelease(AXValueCreate(kAXValueTypeCFRange, &range));
    return editor && value && AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute,
                                                           (__bridge CFTypeRef)value) == kAXErrorSuccess;
}

// AppKit controls may track a mouse drag in a nested event loop shared by every window
// of their application. Editable controls expose an independent text range per element.
bool selectToPoint(Mouse &mouse, bool start) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    auto range = rangeFor(editor, kAXRangeForPositionParameterizedAttribute,
                          CFBridgingRelease(AXValueCreate(kAXValueTypeCGPoint, &mouse.position)));
    if (!range) return false;
    const CFIndex end = range->location;
    const CFIndex anchor = start ? end : mouse.dragAnchor;
    if (anchor < 0 || !selectRange(editor, CFRangeMake(std::min(anchor, end), std::abs(anchor - end)))) return false;
    if (start) mouse.dragAnchor = anchor;
    return true;
}

bool eraseText(Mouse &mouse, bool backwards) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    auto selection = rangeValue(attribute(editor, kAXSelectedTextRangeAttribute));
    if (!selection) return false;
    if (selection->length) return replaceSelection(mouse, @"");
    const CFIndex index = selection->location;
    if (!index && backwards) return true;
    auto character = rangeFor(editor, kAXRangeForIndexParameterizedAttribute, @(backwards ? index - 1 : index));
    if (!character || !character->length || !selectRange(editor, *character)) return false;
    if (replaceSelection(mouse, @"")) return true;
    selectRange(editor, *selection);
    return false;
}

bool clipboardShortcut(Mouse &mouse, unichar key) {
    if (!mouse.clipboardAllowed) return false;
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    if (key == 'v') return !mouse.clipboard || replaceSelection(mouse, mouse.clipboard);
    if (key != 'x' && key != 'c') return false;
    auto range = rangeValue(attribute(editor, kAXSelectedTextRangeAttribute));
    // Bound the per-connection allocation before asking the application for the selection.
    if (!range || range->length > 2097152) return false;
    if (!range->length) return true;
    NSString *selection = attribute(editor, kAXSelectedTextAttribute);
    if (![selection isKindOfClass:NSString.class] || !selection.length || selection.length > 2097152) return false;
    if (key == 'x' && !replaceSelection(mouse, @"")) return false;
    mouse.clipboard = [selection copy];
    return true;
}

bool shortcutHeld(const Mouse &mouse, uint64_t flags) {
    return (flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))
        || mouse.modifiers[kVK_Command] || mouse.modifiers[kVK_RightCommand]
        || mouse.modifiers[kVK_Control] || mouse.modifiers[kVK_RightControl];
}
NSEventType typeFor(unsigned button, bool down) {
    if (button == 0) return down ? NSEventTypeLeftMouseDown : NSEventTypeLeftMouseUp;
    if (button == 1) return down ? NSEventTypeRightMouseDown : NSEventTypeRightMouseUp;
    return down ? NSEventTypeOtherMouseDown : NSEventTypeOtherMouseUp;
}

CGEventRef makeEvent(const Mouse &mouse, const Window &target, NSEventType type, unsigned button,
                     uint64_t flags, NSTimeInterval time) CF_RETURNS_RETAINED {
    if (!target.id || !mouse.source) return nullptr;
    const CGPoint local = CGPointMake(mouse.position.x - CGRectGetMinX(target.bounds),
                                      mouse.position.y - CGRectGetMinY(target.bounds));
    const Click &click = mouse.clicks[button];
    NSEvent *ns = [NSEvent mouseEventWithType:type
        location:NSMakePoint(local.x, target.bounds.size.height - local.y)
        modifierFlags:static_cast<NSEventModifierFlags>(flags) timestamp:time
        windowNumber:target.id context:nil eventNumber:click.number
        clickCount:click.count pressure:(type == typeFor(button, false) ? 0 : 1)];
    if (!ns || !ns.CGEvent) return nullptr;
    CGEventRef event = CGEventCreateCopy(ns.CGEvent);
    if (!event) return nullptr;
    CGEventSetSource(event, mouse.source);
    CGEventSetFlags(event, flags);
    CGEventSetLocation(event, mouse.position);
    CGEventSetWindowLocation(event, local);
    CGEventSetIntegerValueField(event, kCGMouseEventButtonNumber, button);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, target.id);
    CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, target.id);
    return event;
}

bool post(const Mouse &mouse, const Window &target, NSEventType type, unsigned button,
          uint64_t flags) {
    CGEventRef event = makeEvent(mouse, target, type, button, flags, NSProcessInfo.processInfo.systemUptime);
    if (!event) return false;
    CGEventPostToPid(target.pid, event);
    CFRelease(event);
    return true;
}
}

extern "C" bool rd_independent_mouse_available() {
    return CGEventSetWindowLocation != nullptr;
}

extern "C" bool rd_independent_mouse_move(int conn, int x, int y, bool relative,
                                         uint64_t, int *outX, int *outY) {
    Mouse &mouse = mice[conn];
    if (relative && !mouse.positioned) return false;
    const CGPoint old = mouse.position;
    const CGPoint point = relative ? CGPointMake(old.x + x, old.y + y) : CGPointMake(x, y);
    CGDirectDisplayID display;
    uint32_t count = 0;
    if (CGGetDisplaysWithPoint(point, 1, &display, &count) != kCGErrorSuccess || !count) {
        mouse.clearEditor();
        mouse.cancelledClick = true;
        if (!mouse.held) mouse.positioned = false;
        return false;
    }
    mouse.position = point;
    mouse.positioned = true;
    *outX = static_cast<int>(point.x);
    *outY = static_cast<int>(point.y);
    if (!mouse.held) return true;
    if (!canPost()) { mice.erase(conn); return false; }
    const Window target = targetFor(mouse);
    if (!target.id) { mouse.held = 0; mouse.capture = {}; mouse.dragAnchor = -1; return false; }
    if (mouse.dragAnchor >= 0) return selectToPoint(mouse, false);
    if (mouse.movableWindow) {
        CGPoint origin = CGPointMake(mouse.capture.bounds.origin.x + point.x - mouse.pressPoint.x,
                                     mouse.capture.bounds.origin.y + point.y - mouse.pressPoint.y);
        id position = CFBridgingRelease(AXValueCreate(kAXValueTypeCGPoint, &origin));
        return position && AXUIElementSetAttributeValue((__bridge AXUIElementRef)mouse.movableWindow,
                         kAXPositionAttribute, (__bridge CFTypeRef)position) == kAXErrorSuccess;
    }
    // Finder and other native drag managers have one drag destination per desktop.
    // Wait for release before sending a click. A moved pointer never starts a native drag.
    if (std::hypot(point.x - mouse.pressPoint.x, point.y - mouse.pressPoint.y) >= 3) mouse.cancelledClick = true;
    return true;
}

extern "C" bool rd_independent_mouse_button(int conn, unsigned button, bool down, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end() || !it->second.positioned || button >= 5) return false;
    Mouse &mouse = it->second;
    const unsigned bit = 1u << button;
    if (down == static_cast<bool>(mouse.held & bit)) return false;
    if (!canPost()) { mice.erase(it); return false; }
    Window target = targetFor(mouse);
    if (down && mouse.held) return false;
    if (down) { mouse.clearEditor(); mouse.movableWindow = nil; }
    if (!target.id) { mouse.held = 0; mouse.capture = {}; mouse.dragAnchor = -1; return false; }
    if (down) {
        Click &click = mouse.clicks[button];
        const auto now = NSProcessInfo.processInfo.systemUptime;
        const bool repeat = click.window == target.id && now - click.time <= NSEvent.doubleClickInterval
            && std::hypot(mouse.position.x - click.at.x, mouse.position.y - click.at.y) <= 4;
        click = {++nextNumber, repeat ? std::min<NSInteger>(click.count + 1, 3) : 1,
                 now, mouse.position, target.id};
        if (button == 0 && !IsSecureEventInputEnabled()) {
            bindTarget(mouse, target);
            if (mouse.editor) selectToPoint(mouse, true);
        }
        mouse.capture = target;
        mouse.pressPoint = mouse.position;
        mouse.cancelledClick = false;
        mouse.held = bit;
    } else {
        const bool handledByElement = mouse.dragAnchor >= 0 || mouse.movableWindow;
        mouse.dragAnchor = -1;
        mouse.movableWindow = nil;
        mouse.held = 0;
        mouse.capture = {};
        if (handledByElement) return true;
        if (mouse.cancelledClick || targetAt(mouse.position).id != target.id
            || CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)) return false;
        return post(mouse, target, typeFor(button, true), button, flags)
            && post(mouse, target, typeFor(button, false), button, flags);
    }
    return true;
}

extern "C" void rd_independent_mouse_scroll(int conn, int dx, int dy, bool pixels, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end() || !it->second.positioned || !canPost()) return;
    Mouse &mouse = it->second;
    Window target = targetFor(mouse);
    CGEventRef event = makeEvent(mouse, target, NSEventTypeMouseMoved, 0, flags, NSProcessInfo.processInfo.systemUptime);
    if (!event) return;
    CGEventSetType(event, kCGEventScrollWheel);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, pixels);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1, dy);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2, dx);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1, pixels ? dy : dy * 10);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2, pixels ? dx : dx * 10);
    CGEventPostToPid(target.pid, event);
    CFRelease(event);
}

extern "C" void rd_independent_clipboard_permission(int conn, bool allowed) {
    auto it = mice.find(conn);
    if (it == mice.end()) return;
    it->second.clipboardAllowed = allowed;
    if (!allowed) it->second.clipboard = nil;
}

// Text goes only to the editable element selected by this connection. A process-targeted
// keyboard event would still go to the application's one key window.
extern "C" bool rd_independent_text(int conn, const uint8_t *bytes, size_t length, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end() || !length) return false;
    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (shortcutHeld(it->second, flags)) {
        if (text.length != 1) return false;
        unichar key = [text.lowercaseString characterAtIndex:0];
        if (key == 3 || key == 22 || key == 24) key += 'a' - 1;
        return clipboardShortcut(it->second, key);
    }
    if ([text isEqualToString:@"\b"] || [text isEqualToString:@"\x7f"]) return eraseText(it->second, true);
    if ([text isEqualToString:@"\r"]) text = @"\n";
    if ([text isEqualToString:@"\n"] && ![attribute((__bridge AXUIElementRef)it->second.editor,
        kAXRoleAttribute) isEqual:(__bridge id)kAXTextAreaRole]) return false;
    return replaceSelection(it->second, text);
}

extern "C" bool rd_independent_keycode(int conn, uint16_t code, bool down, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end()) return !down;
    Mouse &mouse = it->second;
    switch (code) {
        case kVK_Shift: case kVK_RightShift: case kVK_Command: case kVK_RightCommand:
        case kVK_Control: case kVK_RightControl: case kVK_Option: case kVK_RightOption:
            mouse.modifiers.set(code, down);
            return true;
    }
    if (!down) return true;
    if (shortcutHeld(mouse, flags)) {
        switch (code) {
            case kVK_ANSI_C: return clipboardShortcut(mouse, 'c');
            case kVK_ANSI_X: return clipboardShortcut(mouse, 'x');
            case kVK_ANSI_V: return clipboardShortcut(mouse, 'v');
            default: return false;
        }
    }
    if (!mouse.editor || code >= 128) return false;
    if (code == kVK_Delete || code == kVK_ForwardDelete) return eraseText(mouse, code == kVK_Delete);
    if (code == kVK_Return || code == kVK_ANSI_KeypadEnter) {
        if (![attribute((__bridge AXUIElementRef)mouse.editor, kAXRoleAttribute) isEqual:(__bridge id)kAXTextAreaRole]) return false;
        return replaceSelection(mouse, @"\n");
    }
    if (code == kVK_CapsLock) return true; // RustDesk includes the lock state on each letter.
    TISInputSourceRef input = TISCopyCurrentKeyboardLayoutInputSource();
    if (!input) return false;
    auto data = static_cast<CFDataRef>(TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData));
    UInt32 modifiers = 0;
    if (flags & NSEventModifierFlagShift || mouse.modifiers[kVK_Shift] || mouse.modifiers[kVK_RightShift]) modifiers |= shiftKey;
    if (flags & NSEventModifierFlagOption || mouse.modifiers[kVK_Option] || mouse.modifiers[kVK_RightOption]) modifiers |= optionKey;
    if (flags & NSEventModifierFlagCapsLock) modifiers |= alphaLock;
    UniChar chars[16];
    UniCharCount count = 0;
    const auto layout = data ? reinterpret_cast<const UCKeyboardLayout *>(CFDataGetBytePtr(data)) : nullptr;
    const OSStatus result = layout ? UCKeyTranslate(layout, code, kUCKeyActionDown, modifiers >> 8, LMGetKbdType(),
        0, &mouse.deadKeys, 16, &count, chars) : paramErr;
    CFRelease(input);
    if (result != noErr) return false;
    if (!count) return mouse.deadKeys != 0;
    if (chars[0] < 0x20 || chars[0] == 0x7f || (chars[0] >= 0xf700 && chars[0] <= 0xf8ff)) return false;
    return replaceSelection(mouse, [NSString stringWithCharacters:chars length:count]);
}

extern "C" void rd_independent_mouse_reset(int conn) {
    auto it = mice.find(conn);
    if (it == mice.end()) return;
    // This backend never leaves a native button held. Erasing the connection releases
    // its text selection state and its private clipboard without posting a system event.
    mice.erase(it);
}
