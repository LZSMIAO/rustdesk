use super::connection::Sender;
use crate::input::*;
use base::message_proto::{key_event, ControlKey, KeyEvent, KeyboardMode, Message, MouseEvent};
use dispatch::Queue;
use hbb_common::tokio::time::Instant;
use std::{
    sync::{Arc, OnceLock},
    time::Duration,
};

static CURSORS: [OnceLock<Arc<Message>>; 2] = [OnceLock::new(), OnceLock::new()];

fn send_shape(text: bool, tx: &Sender) {
    let slot = &CURSORS[text as usize];
    if slot.get().is_none() {
        let Ok(mut image) = crate::platform::macos::independent_cursor_data(text) else {
            return;
        };
        image.id = crate::cursor_content_id(
            image.width,
            image.height,
            image.hotx,
            image.hoty,
            &image.colors,
        );
        image.colors = hbb_common::compress::compress(&image.colors).into();
        let mut msg = Message::new();
        msg.set_cursor_data(image);
        let _ = slot.set(Arc::new(msg));
    }
    if let Some(msg) = slot.get() {
        let _ = tx.send((Instant::now(), msg.clone()));
    }
}

pub(super) fn is_controller_shape(msg: &Arc<Message>) -> bool {
    CURSORS
        .iter()
        .filter_map(OnceLock::get)
        .any(|shape| Arc::ptr_eq(shape, msg))
}

pub(super) fn cursor_message(id: u64) -> Option<Arc<Message>> {
    CURSORS
        .iter()
        .filter_map(OnceLock::get)
        .find(|shape| shape.cursor_data().id == id)
        .cloned()
}

use hbb_common::protobuf::EnumOrUnknown;

extern "C" {
    fn rd_independent_queue_hover(conn: i32) -> bool;
    fn rd_independent_take_shape(conn: i32) -> i32;
    fn rd_independent_input_permission() -> bool;
    fn rd_independent_mouse_available() -> bool;
    fn rd_independent_cursor_start(conn: i32, name: *const u8, length: usize, color: u32);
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

pub(super) fn has_input_permission() -> bool {
    unsafe { rd_independent_input_permission() }
}

pub(super) fn available() -> bool {
    unsafe { rd_independent_mouse_available() }
}

pub(super) fn start(conn: i32, name: String, color: u32) {
    let label: String = name.chars().take(48).filter(|c| !c.is_control()).collect();
    Queue::main().exec_async(move || unsafe {
        rd_independent_cursor_start(conn, label.as_ptr(), label.len(), color);
    });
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

pub(super) fn handle(event: MouseEvent, conn: i32, tx: Sender) {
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
                unsafe { rd_independent_mouse_move(conn, x, y, relative, flags, &mut px, &mut py) };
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
        if matches!(
            kind,
            MOUSE_TYPE_MOVE | MOUSE_TYPE_MOVE_RELATIVE | MOUSE_TYPE_DOWN | MOUSE_TYPE_UP
        ) && unsafe { rd_independent_queue_hover(conn) }
        {
            Queue::main().exec_after(Duration::from_millis(45), move || {
                let shape = unsafe { rd_independent_take_shape(conn) };
                if shape == -2 {
                    Queue::main().exec_after(Duration::from_millis(120), move || {
                        let retry = unsafe { rd_independent_take_shape(conn) };
                        if retry >= 0 {
                            send_shape(retry == 1, &tx);
                        }
                    });
                } else if shape >= 0 {
                    send_shape(shape == 1, &tx);
                }
            });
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
                Ok(ControlKey::LeftArrow) => 0x7b,
                Ok(ControlKey::RightArrow) => 0x7c,
                Ok(ControlKey::Home) => 0x73,
                Ok(ControlKey::End) => 0x77,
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
    Queue::main().exec_async(move || unsafe { rd_independent_mouse_reset(conn) });
}
