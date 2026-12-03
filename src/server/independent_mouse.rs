use crate::{
    input::*,
    whiteboard::{self, Cursor, CustomEvent},
};
use base::message_proto::{key_event, ControlKey, KeyEvent, KeyboardMode, MouseEvent};
use dispatch::Queue;
use hbb_common::protobuf::EnumOrUnknown;

extern "C" {
    fn rd_independent_mouse_available() -> bool;
    fn rd_independent_mouse_move(
        conn: i32,
        x: i32,
        y: i32,
        relative: bool,
        flags: u64,
        out_x: *mut i32,
        out_y: *mut i32,
    ) -> bool;
    fn rd_independent_mouse_button(conn: i32, button: u32, down: bool, flags: u64) -> bool;
    fn rd_independent_mouse_scroll(conn: i32, dx: i32, dy: i32, pixels: bool, flags: u64);
    fn rd_independent_mouse_reset(conn: i32);
    fn rd_independent_clipboard_permission(conn: i32, allowed: bool);
    fn rd_independent_text(conn: i32, bytes: *const u8, length: usize, flags: u64) -> bool;
    fn rd_independent_keycode(conn: i32, code: u16, down: bool, flags: u64) -> bool;
}

pub(super) fn available() -> bool {
    unsafe { rd_independent_mouse_available() }
}

fn overlay_key(conn: i32) -> String {
    format!("{conn}-independent-cursor")
}

pub(super) fn start(conn: i32) {
    Queue::main().exec_async(move || whiteboard::register_whiteboard(overlay_key(conn)));
}

fn quartz_flags(modifiers: &[EnumOrUnknown<ControlKey>]) -> u64 {
    use cocoa::appkit::NSEventModifierFlags as F;
    modifiers
        .iter()
        .filter_map(|k| k.enum_value().ok())
        .fold(0, |flags, key| {
            flags
                | match key {
                    ControlKey::Shift | ControlKey::RShift => F::NSShiftKeyMask.bits(),
                    ControlKey::Control | ControlKey::RControl => F::NSControlKeyMask.bits(),
                    ControlKey::Alt | ControlKey::RAlt => F::NSAlternateKeyMask.bits(),
                    ControlKey::Meta | ControlKey::RWin => F::NSCommandKeyMask.bits(),
                    ControlKey::CapsLock => F::NSAlphaShiftKeyMask.bits(),
                    _ => 0,
                }
        })
}

pub(super) fn handle(event: MouseEvent, conn: i32, name: String, color: u32) {
    Queue::main().exec_async(move || {
        let kind = event.mask & MOUSE_TYPE_MASK;
        let flags = quartz_flags(&event.modifiers);
        match kind {
            MOUSE_TYPE_MOVE | MOUSE_TYPE_MOVE_RELATIVE => {
                let relative = kind == MOUSE_TYPE_MOVE_RELATIVE;
                let (x, y) = if relative {
                    (event.x.clamp(-10000, 10000), event.y.clamp(-10000, 10000))
                } else {
                    (event.x, event.y)
                };
                let (mut px, mut py) = (0, 0);
                if unsafe {
                    rd_independent_mouse_move(conn, x, y, relative, flags, &mut px, &mut py)
                } {
                    whiteboard::update_whiteboard(
                        overlay_key(conn),
                        CustomEvent::Cursor(Cursor {
                            x: px as f32,
                            y: py as f32,
                            argb: color,
                            text: name,
                            btns: 0,
                        }),
                    );
                }
            }
            MOUSE_TYPE_DOWN | MOUSE_TYPE_UP => {
                let button = match event.mask >> 3 {
                    MOUSE_BUTTON_LEFT => 0,
                    MOUSE_BUTTON_RIGHT => 1,
                    MOUSE_BUTTON_WHEEL => 2,
                    MOUSE_BUTTON_BACK => 3,
                    MOUSE_BUTTON_FORWARD => 4,
                    _ => return,
                };
                // Desktop clients normally send (0, 0) on buttons and a previous absolute move.
                if (event.x, event.y) != (0, 0) {
                    let (mut x, mut y) = (0, 0);
                    if !unsafe {
                        rd_independent_mouse_move(
                            conn, event.x, event.y, false, flags, &mut x, &mut y,
                        )
                    } && kind == MOUSE_TYPE_DOWN
                    {
                        return;
                    }
                }
                unsafe {
                    rd_independent_mouse_button(conn, button, kind == MOUSE_TYPE_DOWN, flags);
                }
            }
            MOUSE_TYPE_WHEEL | MOUSE_TYPE_TRACKPAD => {
                let (mut dx, mut dy) = (event.x.clamp(-10000, 10000), event.y.clamp(-10000, 10000));
                if kind == MOUSE_TYPE_WHEEL && event.modifiers.contains(&ControlKey::Shift.into()) {
                    (dx, dy) = (dy, 0);
                }
                unsafe {
                    rd_independent_mouse_scroll(conn, dx, dy, kind == MOUSE_TYPE_TRACKPAD, flags);
                }
            }
            _ => {}
        }
    });
}

// Run on the same queue as clicks and disconnects. The worker receives one status so it can
// inform the controller if its selected control cannot accept independent typing.
pub(super) fn clear_clipboard(conn: i32) {
    Queue::main().exec_async(move || unsafe { rd_independent_clipboard_permission(conn, false) });
}

pub(super) fn key(event: KeyEvent, conn: i32, clipboard: bool) -> bool {
    Queue::main().exec_sync(move || {
        use key_event::Union;
        unsafe { rd_independent_clipboard_permission(conn, clipboard) };
        let flags = quartz_flags(&event.modifiers);
        let text = |s: &str| unsafe { rd_independent_text(conn, s.as_ptr(), s.len(), flags) };
        let scalar = |n: u32| char::from_u32(n).is_some_and(|c| text(c.encode_utf8(&mut [0; 4])));
        let down = event.down || event.press;
        let code = match event.union {
            // A committed string can also arrive without down/press (mobile/IME).
            Some(Union::Seq(s)) => return text(&s),
            Some(Union::Unicode(n)) => return scalar(n),
            Some(Union::Chr(n))
                if matches!(
                    event.mode.enum_value(),
                    Ok(KeyboardMode::Map | KeyboardMode::Translate)
                ) =>
            {
                match u16::try_from(n) {
                    Ok(code) => code,
                    Err(_) => return false,
                }
            }
            Some(Union::Chr(n)) => return !down || scalar(n),
            Some(Union::ControlKey(key)) => match key.enum_value() {
                Ok(ControlKey::Space) => return !down || text(" "),
                Ok(ControlKey::Return | ControlKey::NumpadEnter) => 0x24,
                Ok(ControlKey::Backspace) => 0x33,
                Ok(ControlKey::Delete) => 0x75,
                Ok(ControlKey::Shift) => 0x38,
                Ok(ControlKey::RShift) => 0x3c,
                Ok(ControlKey::Alt | ControlKey::Option) => 0x3a,
                Ok(ControlKey::RAlt) => 0x3d,
                Ok(ControlKey::Control) => 0x3b,
                Ok(ControlKey::RControl) => 0x3e,
                Ok(ControlKey::Meta) => 0x37,
                Ok(ControlKey::RWin) => 0x36,
                _ => return !down,
            },
            _ => return !down,
        };
        let handled = unsafe { rd_independent_keycode(conn, code, down, flags) };
        if event.press {
            unsafe { rd_independent_keycode(conn, code, false, flags) };
        }
        handled
    })
}

pub(super) fn reset(conn: i32) {
    Queue::main().exec_async(move || {
        unsafe { rd_independent_mouse_reset(conn) };
        whiteboard::unregister_whiteboard(overlay_key(conn));
    });
}
