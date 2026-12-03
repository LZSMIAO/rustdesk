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

@interface RDIndependentCursorPanel : NSPanel
@property(strong) NSImage *arrowImage;
@property(strong) NSImage *textImage;
@end

@implementation RDIndependentCursorPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen { return frame; }
@end

namespace {
constexpr CGFloat cursorInset = 2;

NSImage *cursorArtwork(NSString *name, NSColor *tint, CGFloat labelWidth,
                       NSDictionary *attributes, NSSize size, bool text, bool host) {
    return [NSImage imageWithSize:size flipped:YES drawingHandler:^BOOL(NSRect) {
        NSBezierPath *arrow = [NSBezierPath bezierPath];
        if (host) {
            NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(3, 3, 16, 16)];
            [NSColor.blackColor setStroke]; ring.lineWidth = 5; [ring stroke];
            [NSColor.whiteColor setStroke]; ring.lineWidth = 3.5; [ring stroke];
            [tint setStroke]; ring.lineWidth = 2; [ring stroke];
        } else if (text) {
            [arrow moveToPoint:NSMakePoint(1, 1)]; [arrow lineToPoint:NSMakePoint(11, 1)];
            [arrow lineToPoint:NSMakePoint(11, 3)]; [arrow lineToPoint:NSMakePoint(7, 3)];
            [arrow lineToPoint:NSMakePoint(7, 19)]; [arrow lineToPoint:NSMakePoint(11, 19)];
            [arrow lineToPoint:NSMakePoint(11, 21)]; [arrow lineToPoint:NSMakePoint(1, 21)];
            [arrow lineToPoint:NSMakePoint(1, 19)]; [arrow lineToPoint:NSMakePoint(5, 19)];
            [arrow lineToPoint:NSMakePoint(5, 3)]; [arrow lineToPoint:NSMakePoint(1, 3)];
        } else {
            [arrow moveToPoint:NSMakePoint(cursorInset, cursorInset)];
            [arrow lineToPoint:NSMakePoint(3, 23)];
            [arrow lineToPoint:NSMakePoint(8, 17)];
            [arrow lineToPoint:NSMakePoint(12, 25)];
            [arrow lineToPoint:NSMakePoint(16, 23)];
            [arrow lineToPoint:NSMakePoint(12, 15)];
            [arrow lineToPoint:NSMakePoint(19, 15)];
        }
        if (!host) {
            [arrow closePath];
            arrow.lineJoinStyle = NSLineJoinStyleRound;
            [NSColor.blackColor setStroke]; arrow.lineWidth = 3.5; [arrow stroke];
            [NSColor.whiteColor setStroke]; arrow.lineWidth = 1.8; [arrow stroke];
            [tint setFill]; [arrow fill];
        }
        if (name.length) {
            NSBezierPath *label = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(19, 15, labelWidth + 10, 20)
                xRadius:4 yRadius:4];
            [NSColor.whiteColor setFill]; [label fill];
            [[NSColor colorWithWhite:0.22 alpha:1] setStroke]; [label stroke];
            [name drawInRect:NSMakeRect(24, 16, labelWidth, 18) withAttributes:attributes];
        }
        return YES;
    }];
}

RDIndependentCursorPanel *makeCursorPanel(NSString *name, uint32_t color, bool host = false) {
    NSColor *tint = [NSColor colorWithSRGBRed:((color >> 16) & 255) / 255.0
        green:((color >> 8) & 255) / 255.0 blue:(color & 255) / 255.0 alpha:1];
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attributes = @{ NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: NSColor.blackColor, NSParagraphStyleAttributeName: style };
    const CGFloat labelWidth = std::min<CGFloat>(128, std::ceil([name sizeWithAttributes:attributes].width));
    const NSSize size = NSMakeSize(name.length ? 30 + labelWidth : 22, 36);
    NSRect frame = NSMakeRect(0, 0, size.width, size.height);
    RDIndependentCursorPanel *panel = [[RDIndependentCursorPanel alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.ignoresMouseEvents = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.excludedFromWindowsMenu = YES;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.level = NSPopUpMenuWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary
        | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSImageView *view = [[NSImageView alloc] initWithFrame:frame];
    panel.arrowImage = cursorArtwork(name, tint, labelWidth, attributes, size, false, host);
    panel.textImage = cursorArtwork(name, tint, labelWidth, attributes, size, true, host);
    view.image = panel.arrowImage;
    view.imageScaling = NSImageScaleNone;
    panel.contentView = view;
    return panel;
}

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
    RDIndependentCursorPanel *cursor = nil;
    RDIndependentCursorPanel *feedback = nil;
    NSColor *tint = nil;
    NSTimer *feedbackTimer = nil;
    CFRange privateRange = CFRangeMake(kCFNotFound, 0);
    int shapeSent = -1;
    CFIndex keyAnchor = -1;
    bool textHover = false;
    bool hoverPending = false;
    pid_t hoverPid = 0;
    Window lastClick;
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
        [feedbackTimer invalidate]; feedbackTimer = nil;
        [feedback orderOut:nil];
        privateRange = CFRangeMake(kCFNotFound, 0);
        keyAnchor = -1;
        editor = nil;
        accessibilityWindow = nil;
        editorWindow = {};
        deadKeys = 0;
    }
    std::array<Click, 5> clicks = {};
    Mouse() = default;
    Mouse(const Mouse &) = delete;
    ~Mouse() {
        [feedbackTimer invalidate];
        RDIndependentCursorPanel *pointer = cursor, *highlight = feedback;
        void (^closePanels)(void) = ^{ [pointer close]; [highlight close]; };
        if (NSThread.isMainThread) closePanels();
        else dispatch_async(dispatch_get_main_queue(), closePanels);
        if (source) CFRelease(source);
    }
};

// All calls, including teardown, are ordered on the AppKit main queue.
std::map<int, Mouse> mice;
RDIndependentCursorPanel *hostCursor = nil;
id globalMotion = nil, localMotion = nil;

void moveHostMarker() {
    if (!hostCursor) return;
    NSPoint p = NSEvent.mouseLocation;
    [hostCursor setFrameTopLeftPoint:NSMakePoint(p.x - 11, p.y + 11)];
    if (!hostCursor.visible) [hostCursor orderFrontRegardless];
}

void startHostMarker() {
    if (hostCursor) return;
    hostCursor = makeCursorPanel(@"Mac", 0xff328a73, true);
    moveHostMarker();
    const NSEventMask mask = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged
        | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged;
    globalMotion = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *) { moveHostMarker(); }];
    localMotion = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        moveHostMarker(); return event;
    }];
}

void removeMouse(int conn) {
    mice.erase(conn);
    if (!mice.empty() || !hostCursor) return;
    if (globalMotion) [NSEvent removeMonitor:globalMotion];
    if (localMotion) [NSEvent removeMonitor:localMotion];
    globalMotion = nil; localMotion = nil;
    [hostCursor close]; hostCursor = nil;
}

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
    while (n > 0 && [[NSApp windowWithWindowNumber:n] isKindOfClass:RDIndependentCursorPanel.class]) {
        n = [NSWindow windowNumberAtPoint:cocoa belowWindowWithWindowNumber:n];
    }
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

bool canSet(AXUIElementRef element, CFStringRef key) {
    Boolean yes = false;
    return element && AXUIElementIsAttributeSettable(element, key, &yes) == kAXErrorSuccess && yes;
}

enum class TextTarget { none, editor, field, label };

TextTarget textType(AXUIElementRef element) {
    id role = attribute(element, kAXRoleAttribute);
    if ([role isEqual:(__bridge id)kAXStaticTextRole]) return TextTarget::label;
    if (![role isEqual:(__bridge id)kAXTextAreaRole] && ![role isEqual:(__bridge id)kAXTextFieldRole]
        && ![role isEqual:(__bridge id)kAXComboBoxRole]) return TextTarget::none;
    if ([attribute(element, kAXSubroleAttribute) isEqual:(__bridge id)kAXSecureTextFieldSubrole]) return TextTarget::none;
    if (canSet(element, kAXSelectedTextAttribute)) return TextTarget::editor;
    // An inactive AppKit single-line field may expose AXValue before it has a field editor.
    if ([role isEqual:(__bridge id)kAXTextFieldRole] && canSet(element, kAXValueAttribute))
        return TextTarget::field;
    return TextTarget::none;
}

id hitElement(pid_t pid, CGPoint point) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.2);
    AXUIElementRef hit = nullptr;
    AXError error = AXUIElementCopyElementAtPosition(app, point.x, point.y, &hit);
    if (error != kAXErrorSuccess || !hit) {
        // The first query can initialize a WebKit or Electron accessibility tree.
        attribute(app, kAXWindowsAttribute);
        if (canSet(app, CFSTR("AXManualAccessibility")))
            AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
        error = AXUIElementCopyElementAtPosition(app, point.x, point.y, &hit);
    }
    CFRelease(app);
    return error == kAXErrorSuccess ? CFBridgingRelease(hit) : nil;
}

id textAncestor(id hit) {
    id label = nil;
    id node = hit;
    for (int depth = 0; node && depth < 32; ++depth) {
        AXUIElementRef element = (__bridge AXUIElementRef)node;
        id role = attribute(element, kAXRoleAttribute);
        if ([role isEqual:@"AXWebArea"]) return label;
        if ([role isEqual:(__bridge id)kAXWindowRole] || [role isEqual:(__bridge id)kAXApplicationRole]) break;
        if ([attribute(element, kAXSubroleAttribute) isEqual:(__bridge id)kAXSecureTextFieldSubrole]) return nil;
        const auto type = textType(element);
        if (type == TextTarget::editor || type == TextTarget::field) return node;
        if (type == TextTarget::label && !label) label = node;
        // A button or link containing a text label must keep its normal click action.
        if ([role isEqual:(__bridge id)kAXButtonRole] || [role isEqual:@"AXLink"]
            || [role isEqual:(__bridge id)kAXCheckBoxRole]) return nil;
        id parent = attribute(element, kAXParentAttribute);
        if (!parent || [parent isEqual:node]) break;
        node = parent;
    }
    return nil;
}

void bindTarget(Mouse &mouse, const Window &target) {
    id hit = hitElement(target.pid, mouse.position);
    if (!hit) return;
    id text = textAncestor(hit);
    id element = text ?: hit;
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
    const bool titleBar = mouse.position.y >= origin.y && mouse.position.y < origin.y + 23
        && ([element isEqual:window] || [element isEqual:attribute((__bridge AXUIElementRef)window, kAXTitleUIElementAttribute)]);
    if (text && !titleBar) {
        mouse.editor = element;
        mouse.accessibilityWindow = window;
        mouse.editorWindow = target;
    } else if (titleBar) {
        Boolean movable = false;
        if (AXUIElementIsAttributeSettable((__bridge AXUIElementRef)window, kAXPositionAttribute, &movable) == kAXErrorSuccess && movable)
            mouse.movableWindow = window;
    }
}

AXUIElementRef activeEditor(Mouse &mouse) {
    AXUIElementRef element = (__bridge AXUIElementRef)mouse.editor;
    if (!element || !canPost() || IsSecureEventInputEnabled()
        || windowInfo(mouse.editorWindow.id).pid != mouse.editorWindow.pid || textType(element) == TextTarget::none
        || ![attribute(element, kAXWindowAttribute) isEqual:mouse.accessibilityWindow]) {
        mouse.clearEditor();
        return nullptr;
    }
    return element;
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

std::optional<CGRect> rectValue(id value) {
    CGRect rect;
    if (value && CFGetTypeID((__bridge CFTypeRef)value) == AXValueGetTypeID()
        && AXValueGetValue((__bridge AXValueRef)value, kAXValueTypeCGRect, &rect)) return rect;
    return {};
}

std::optional<CGRect> elementFrame(AXUIElementRef element) {
    id p = attribute(element, kAXPositionAttribute), s = attribute(element, kAXSizeAttribute);
    CGPoint origin; CGSize size;
    if (!p || !s || CFGetTypeID((__bridge CFTypeRef)p) != AXValueGetTypeID()
        || CFGetTypeID((__bridge CFTypeRef)s) != AXValueGetTypeID()
        || !AXValueGetValue((__bridge AXValueRef)p, kAXValueTypeCGPoint, &origin)
        || !AXValueGetValue((__bridge AXValueRef)s, kAXValueTypeCGSize, &size)) return {};
    return CGRect{origin, size};
}

std::optional<CGRect> rangeBounds(AXUIElementRef editor, CFRange range) {
    CFTypeRef result = nullptr;
    id param = CFBridgingRelease(AXValueCreate(kAXValueTypeCFRange, &range));
    if (!param || AXUIElementCopyParameterizedAttributeValue(editor, kAXBoundsForRangeParameterizedAttribute,
            (__bridge CFTypeRef)param, &result) != kAXErrorSuccess) return {};
    return rectValue(CFBridgingRelease(result));
}

NSString *plainValue(AXUIElementRef element) {
    id value = attribute(element, kAXValueAttribute);
    return [value isKindOfClass:NSString.class] ? value : nil;
}

std::optional<CFRange> selectedRange(Mouse &mouse, AXUIElementRef editor) {
    if (mouse.privateRange.location >= 0) return mouse.privateRange;
    return rangeValue(attribute(editor, kAXSelectedTextRangeAttribute));
}

void showRange(Mouse &mouse, AXUIElementRef editor, CFRange range) {
    auto bounds = rangeBounds(editor, range);
    if ((!bounds || bounds->size.height < 1) && !range.length) {
        CFRange one = CFRangeMake(range.location > 0 ? range.location - 1 : 0, 1);
        bounds = rangeBounds(editor, one);
        if (bounds && range.location) bounds->origin.x = CGRectGetMaxX(*bounds);
    }
    if (!bounds || bounds->size.height < 1 || !mouse.cursor) {
        [mouse.feedback orderOut:nil]; return;
    }
    CGRect q = *bounds;
    if (!range.length) q.size.width = 2;
    q = CGRectIntersection(q, mouse.editorWindow.bounds);
    if (CGRectIsNull(q) || CGRectIsEmpty(q) || q.size.height > 72) { [mouse.feedback orderOut:nil]; return; }
    if (!mouse.feedback) {
        mouse.feedback = makeCursorPanel(@"", 0);
        mouse.feedback.contentView = [NSView new];
    }
    mouse.feedback.backgroundColor = [mouse.tint colorWithAlphaComponent:range.length ? .28 : .92];
    [mouse.feedback setFrame:NSMakeRect(q.origin.x, NSMaxY(NSScreen.screens.firstObject.frame)-CGRectGetMaxY(q),
        q.size.width, q.size.height) display:YES];
    if (!mouse.feedback.visible) [mouse.feedback orderFrontRegardless];
    if (mouse.feedbackTimer.valid) mouse.feedbackTimer.fireDate = [NSDate dateWithTimeIntervalSinceNow:2.5];
    else {
        __weak NSPanel *panel = mouse.feedback;
        mouse.feedbackTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:NO block:^(NSTimer *) { [panel orderOut:nil]; }];
    }
}

bool setSelection(Mouse &mouse, AXUIElementRef editor, CFRange range) {
    const auto type = textType(editor);
    if (type == TextTarget::none || range.location < 0 || range.length < 0) return false;
    if (type == TextTarget::editor && !selectRange(editor, range)) return false;
    mouse.privateRange = range;
    showRange(mouse, editor, range);
    return true;
}

bool replaceSelection(Mouse &mouse, NSString *text) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor || !text) return false;
    auto selected = selectedRange(mouse, editor);
    if (!selected) return false;
    const auto type = textType(editor);
    id extent = CFBridgingRelease(AXValueCreate(kAXValueTypeCFRange, &*selected));
    NSDictionary *params = @{@"AXReplacementRange": extent, @"AXReplacementText": text};
    CFTypeRef result = nullptr;
    if (type != TextTarget::editor && type != TextTarget::field) return false;
    AXError error = AXUIElementCopyParameterizedAttributeValue(editor, CFSTR("AXReplaceRangeWithText"),
        (__bridge CFDictionaryRef)params, &result);
    id reply = CFBridgingRelease(result);
    if (error == kAXErrorSuccess && [reply respondsToSelector:@selector(boolValue)] && [reply boolValue]) {
        mouse.keyAnchor = -1;
        mouse.privateRange = CFRangeMake(selected->location + text.length, 0);
        showRange(mouse, editor, mouse.privateRange);
        return true;
    }
    if (error == kAXErrorCannotComplete) return false; // A timed-out write may already have landed.
    if (type == TextTarget::editor) {
        if (!selectRange(editor, *selected) || AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute,
                (__bridge CFStringRef)text) != kAXErrorSuccess) return false;
    } else if (type == TextTarget::field) {
        NSString *old = plainValue(editor);
        if (!old || old.length > 2097152 || (NSUInteger)(selected->location+selected->length) > old.length) return false;
        NSString *value = [old stringByReplacingCharactersInRange:NSMakeRange(selected->location, selected->length)
                                                         withString:text];
        if (AXUIElementSetAttributeValue(editor, kAXValueAttribute, (__bridge CFStringRef)value) != kAXErrorSuccess) return false;
    } else return false;
    mouse.keyAnchor = -1;
    mouse.privateRange = CFRangeMake(selected->location + text.length, 0);
    showRange(mouse, editor, mouse.privateRange);
    return true;
}

// AppKit controls may track a mouse drag in a nested event loop shared by every window
// of their application. Editable controls expose an independent text range per element.
bool selectToPoint(Mouse &mouse, bool start) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    auto range = rangeFor(editor, kAXRangeForPositionParameterizedAttribute,
                          CFBridgingRelease(AXValueCreate(kAXValueTypeCGPoint, &mouse.position)));
    if (!range && textType(editor) == TextTarget::label) {
        id p = CFBridgingRelease(AXValueCreate(kAXValueTypeCGPoint, &mouse.position));
        CFTypeRef marker = nullptr, index = nullptr;
        if (AXUIElementCopyParameterizedAttributeValue(editor, CFSTR("AXTextMarkerForPosition"),
                (__bridge CFTypeRef)p, &marker) == kAXErrorSuccess && marker) {
            AXUIElementCopyParameterizedAttributeValue(editor, CFSTR("AXRelativeIndexForTextMarker"), marker, &index);
            CFRelease(marker);
        }
        id offset = CFBridgingRelease(index);
        if ([offset isKindOfClass:NSNumber.class] && [offset longLongValue] >= 0 && [offset longLongValue] < NSNotFound)
            range = CFRangeMake([offset longLongValue], 0);
    }
    if (textType(editor) == TextTarget::field && (!range || range->location == 0)) {
        // Without a field editor AppKit can report character zero at every point. Lay out
        // this one line using its accessibility font without bringing the window forward.
        NSString *value = plainValue(editor);
        auto frame = elementFrame(editor);
        if (value && value.length <= 65536 && frame) {
            CFRange first = CFRangeMake(0, value.length ? 1 : 0);
            id firstParam = CFBridgingRelease(AXValueCreate(kAXValueTypeCFRange, &first));
            CFTypeRef attributed = nullptr;
            AXUIElementCopyParameterizedAttributeValue(editor, kAXAttributedStringForRangeParameterizedAttribute,
                (__bridge CFTypeRef)firstParam, &attributed);
            NSAttributedString *sample = CFBridgingRelease(attributed);
            id font = sample.length ? [sample attribute:NSAccessibilityFontTextAttribute atIndex:0 effectiveRange:nil] : nil;
            NSFont *nsFont = nil;
            if ([font isKindOfClass:NSDictionary.class] && [font[NSAccessibilityFontNameKey] isKindOfClass:NSString.class])
                nsFont = [NSFont fontWithName:font[NSAccessibilityFontNameKey] size:[font[NSAccessibilityFontSizeKey] doubleValue]];
            NSAttributedString *line = [[NSAttributedString alloc] initWithString:value
                attributes:@{NSFontAttributeName: nsFont ?: [NSFont systemFontOfSize:NSFont.systemFontSize]}];
            CTLineRef layout = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)line);
            CGFloat x = mouse.position.x - frame->origin.x - 3;
            CFIndex index = CTLineGetStringIndexForPosition(layout, CGPointMake(x,0));
            CFRelease(layout);
            if (index >= 0 && index <= (CFIndex)value.length) range = CFRangeMake(index,0);
        }
    }
    if (!range) return false;
    const CFIndex end = range->location;
    const CFIndex anchor = start ? end : mouse.dragAnchor;
    if (anchor < 0 || !setSelection(mouse, editor, CFRangeMake(std::min(anchor, end), std::abs(anchor - end)))) return false;
    if (start) {
        mouse.dragAnchor = anchor;
        const NSInteger clicks = mouse.clicks[0].count;
        if (clicks > 1) {
            NSString *value = plainValue(editor);
            if (value.length && value.length <= 2097152 && end < (CFIndex)value.length) {
                NSRange picked = [value lineRangeForRange:NSMakeRange(end, 0)];
                if (clicks == 2) {
                    __block NSRange word = [value rangeOfComposedCharacterSequenceAtIndex:end];
                    [value enumerateSubstringsInRange:picked options:NSStringEnumerationByWords | NSStringEnumerationSubstringNotRequired
                        usingBlock:^(NSString *, NSRange r, NSRange, BOOL *stop) {
                            if (NSLocationInRange(end, r)) word = r;
                            if (NSMaxRange(r) > (NSUInteger)end) *stop = YES;
                        }];
                    picked = word;
                }
                setSelection(mouse, editor, CFRangeMake(picked.location, picked.length));
            }
        }
    }
    return true;
}

bool navigateText(Mouse &mouse, uint16_t key, bool extend) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    auto selected = selectedRange(mouse, editor);
    id count = attribute(editor, kAXNumberOfCharactersAttribute);
    NSString *value = [count isKindOfClass:NSNumber.class] ? nil : plainValue(editor);
    if (!selected || (!count && !value)) return false;
    const CFIndex length = count ? [count integerValue] : (CFIndex)value.length;
    if (length < 0 || selected->location > length || selected->length > length - selected->location) return false;
    if (key == kVK_ANSI_A) { mouse.keyAnchor = 0; return setSelection(mouse, editor, CFRangeMake(0, length)); }
    bool left = key == kVK_LeftArrow;
    CFIndex start = selected->location, end = start + selected->length;
    CFIndex anchor = extend && mouse.keyAnchor >= 0 ? mouse.keyAnchor : (left ? end : start);
    CFIndex pos = extend ? (anchor == end ? start : end) : (left ? start : end);
    if (key == kVK_Home) pos = 0;
    else if (key == kVK_End) pos = length;
    else if (extend || !selected->length) {
        if ((left && pos > 0) || (!left && pos < length)) {
            const CFIndex index = left ? pos - 1 : pos;
            auto cluster = rangeFor(editor, kAXRangeForIndexParameterizedAttribute, @(index));
            if (!cluster || !cluster->length) {
                NSString *str = plainValue(editor);
                if (!str || index >= (CFIndex)str.length) return false;
                NSRange r = [str rangeOfComposedCharacterSequenceAtIndex:index];
                cluster = CFRangeMake(r.location, r.length);
            }
            pos = left ? cluster->location : cluster->location + cluster->length;
        }
    }
    mouse.keyAnchor = extend ? anchor : -1;
    return setSelection(mouse, editor, extend ? CFRangeMake(std::min(anchor,pos), std::abs(anchor-pos)) : CFRangeMake(pos, 0));
}

bool eraseText(Mouse &mouse, bool backwards) {
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    auto selection = selectedRange(mouse, editor);
    if (!selection) return false;
    if (selection->length) return replaceSelection(mouse, @"");
    const CFIndex index = selection->location;
    if (!index && backwards) return true;
    auto character = rangeFor(editor, kAXRangeForIndexParameterizedAttribute, @(backwards ? index - 1 : index));
    if (!character || !character->length || !setSelection(mouse, editor, *character)) return false;
    if (replaceSelection(mouse, @"")) return true;
    setSelection(mouse, editor, *selection);
    return false;
}

bool clipboardShortcut(Mouse &mouse, unichar key) {
    if (key == 'a') return navigateText(mouse, kVK_ANSI_A, false);
    if (!mouse.clipboardAllowed) return false;
    AXUIElementRef editor = activeEditor(mouse);
    if (!editor) return false;
    if (key == 'v') return !mouse.clipboard || replaceSelection(mouse, mouse.clipboard);
    if (key != 'x' && key != 'c') return false;
    auto range = selectedRange(mouse, editor);
    // Bound the per-connection allocation before asking the application for the selection.
    if (!range || range->length > 2097152) return false;
    if (!range->length) return true;
    id param = CFBridgingRelease(AXValueCreate(kAXValueTypeCFRange, &*range));
    CFTypeRef result = nullptr;
    NSString *selection = nil;
    if (AXUIElementCopyParameterizedAttributeValue(editor, kAXStringForRangeParameterizedAttribute,
            (__bridge CFTypeRef)param, &result) == kAXErrorSuccess) selection = CFBridgingRelease(result);
    else {
        NSString *value = plainValue(editor);
        if (value && range->location + range->length <= (CFIndex)value.length)
            selection = [value substringWithRange:NSMakeRange(range->location, range->length)];
    }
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

extern "C" bool rd_independent_input_permission() {
    if (@available(macOS 10.15, *)) return AXIsProcessTrusted() && CGPreflightPostEventAccess();
    return AXIsProcessTrusted();
}

extern "C" bool rd_independent_mouse_available() {
    return CGEventSetWindowLocation != nullptr;
}

extern "C" void rd_independent_cursor_start(int conn, const uint8_t *name, size_t length, uint32_t color) {
    Mouse &mouse = mice[conn];
    if (!mouse.cursor) {
        NSString *label = [[NSString alloc] initWithBytes:name length:length encoding:NSUTF8StringEncoding];
        mouse.tint = [NSColor colorWithSRGBRed:((color >> 16) & 255)/255.0 green:((color >> 8) & 255)/255.0
                                         blue:(color & 255)/255.0 alpha:1];
        mouse.cursor = makeCursorPanel(label, color);
        startHostMarker();
    }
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
        if (mouse.cursor.visible) [mouse.cursor orderOut:nil];
        mouse.clearEditor();
        mouse.cancelledClick = true;
        if (!mouse.held) mouse.positioned = false;
        return false;
    }
    if (mouse.cursor && (!mouse.cursor.visible || !CGPointEqualToPoint(point, old))) {
        NSScreen *primary = NSScreen.screens.firstObject;
        if (primary) {
            [mouse.cursor setFrameTopLeftPoint:NSMakePoint(point.x - (mouse.textHover ? 6 : cursorInset),
                NSMaxY(primary.frame) - point.y + (mouse.textHover ? 11 : cursorInset))];
            if (!mouse.cursor.visible) [mouse.cursor orderFrontRegardless];
        }
    }
    mouse.position = point;
    mouse.positioned = true;
    *outX = static_cast<int>(point.x);
    *outY = static_cast<int>(point.y);
    if (!mouse.held) return true;
    if (!canPost()) { mouse.clearEditor(); mouse.held = 0; mouse.capture = {}; return false; }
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

extern "C" bool rd_independent_queue_hover(int conn) {
    auto it = mice.find(conn);
    if (it == mice.end() || !it->second.positioned || it->second.hoverPending) return false;
    it->second.hoverPending = true;
    return true;
}

// Coalesce motion and hit-test the last position. Neither system cursor position nor shape
// participates in choosing the controller's pointer.
extern "C" int rd_independent_take_shape(int conn) {
    auto it = mice.find(conn);
    if (it == mice.end()) return -1;
    Mouse &mouse = it->second;
    mouse.hoverPending = false;
    if (!mouse.positioned || !mouse.cursor.visible) return -1;
    bool text = mouse.editor != nil;
    if (!mouse.held) {
        Window target = targetAt(mouse.position);
        bool firstHit = target.pid != mouse.hoverPid;
        mouse.hoverPid = target.pid;
        text = target.id && textAncestor(hitElement(target.pid, mouse.position)) != nil;
        // The first hit in a newly encountered process can precede publication of its web tree.
        if (target.id && firstHit && !text) return -2;
    }
    if (text != mouse.textHover) {
        mouse.textHover = text;
        ((NSImageView *)mouse.cursor.contentView).image = text ? mouse.cursor.textImage : mouse.cursor.arrowImage;
        [mouse.cursor setFrameTopLeftPoint:NSMakePoint(mouse.position.x - (text ? 6 : cursorInset),
            NSMaxY(NSScreen.screens.firstObject.frame) - mouse.position.y + (text ? 11 : cursorInset))];
    }
    int shape = text ? 1 : 0;
    if (mouse.shapeSent == shape) return -1;
    mouse.shapeSent = shape;
    return shape;
}

extern "C" bool rd_independent_mouse_button(int conn, unsigned button, bool down, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end() || !it->second.positioned || button >= 5) return false;
    Mouse &mouse = it->second;
    const unsigned bit = 1u << button;
    if (down == static_cast<bool>(mouse.held & bit)) return false;
    if (!canPost()) { mouse.clearEditor(); mouse.held = 0; mouse.capture = {}; return false; }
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
        mouse.lastClick = button == 0 ? target : Window{};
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
static void retryClickedEditor(Mouse &mouse) {
    if (mouse.editor || !mouse.lastClick.id || !canPost() || IsSecureEventInputEnabled()) return;
    const Window target = targetAt(mouse.pressPoint);
    if (target.id != mouse.lastClick.id || target.pid != mouse.lastClick.pid) return;
    CGPoint saved = mouse.position;
    mouse.position = mouse.pressPoint;
    bindTarget(mouse, target);
    if (mouse.editor) { selectToPoint(mouse, true); mouse.dragAnchor = -1; }
    mouse.position = saved;
}

extern "C" bool rd_independent_text(int conn, const uint8_t *bytes, size_t length, uint64_t flags) {
    auto it = mice.find(conn);
    if (it == mice.end() || !length) return false;
    retryClickedEditor(it->second);
    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (shortcutHeld(it->second, flags)) {
        if (text.length != 1) return false;
        unichar key = [text.lowercaseString characterAtIndex:0];
        if (key == 1 || key == 3 || key == 22 || key == 24) key += 'a' - 1;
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
    retryClickedEditor(mouse);
    if (shortcutHeld(mouse, flags)) {
        switch (code) {
            case kVK_ANSI_A: return navigateText(mouse, code, false);
            case kVK_ANSI_C: return clipboardShortcut(mouse, 'c');
            case kVK_ANSI_X: return clipboardShortcut(mouse, 'x');
            case kVK_ANSI_V: return clipboardShortcut(mouse, 'v');
            default: return false;
        }
    }
    if (!mouse.editor || code >= 128) return false;
    if (code == kVK_LeftArrow || code == kVK_RightArrow || code == kVK_Home || code == kVK_End)
        return navigateText(mouse, code, (flags & NSEventModifierFlagShift) || mouse.modifiers[kVK_Shift] || mouse.modifiers[kVK_RightShift]);
    if (code == kVK_Delete || code == kVK_ForwardDelete) return eraseText(mouse, code == kVK_Delete);
    if (code == kVK_Return || code == kVK_ANSI_KeypadEnter) {
        if (![attribute((__bridge AXUIElementRef)mouse.editor, kAXRoleAttribute) isEqual:(__bridge id)kAXTextAreaRole]) return false;
        return replaceSelection(mouse, @"\n");
    }
    if (code == kVK_CapsLock) return true; // RustDesk includes the lock state on each letter.
    TISInputSourceRef input = TISCopyCurrentKeyboardLayoutInputSource();
    if (!input) return false;
    auto data = static_cast<CFDataRef>(TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData));
    if (!data) {
        CFRelease(input);
        input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        if (!input) return false;
        data = static_cast<CFDataRef>(TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData));
    }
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
    removeMouse(conn);
}
