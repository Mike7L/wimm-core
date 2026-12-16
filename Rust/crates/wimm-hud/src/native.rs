//! The AppKit side of the island: GPUI can size a window but not place it, read
//! the pointer outside it or change its opacity, so these go to `NSWindow`
//! directly. Main thread only, like everything that touches the window.
//!
//! Anything here that moves or resizes the window makes AppKit call back into
//! GPUI, so `apply` must run outside an entity update.

// `objc`'s `msg_send!` expands to a `cfg` this crate does not declare.
#![allow(unexpected_cfgs)]

use std::ffi::CStr;
use std::time::Instant;

use cocoa::base::{id, nil, NO, YES};
use cocoa::foundation::{NSPoint, NSRect, NSSize, NSString};
use objc::{class, msg_send, sel, sel_impl};
use raw_window_handle::{HasWindowHandle, RawWindowHandle};

use crate::island::{Edge, Effect, Pointer, Rect};
use wimm_core::RecordFormat;

const EDGE_KEY: &str = "WimmHUD.islandEdge";
const ALONG_KEY: &str = "WimmHUD.islandAlong";
const FORMAT_KEY: &str = "recordFormat";
/// `NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel`.
const BORDERLESS_PANEL: u64 = 1 << 7;
/// Seconds an animated move takes.
const SLIDE_SECONDS: f64 = 0.16;

fn rect_of(rect: NSRect) -> Rect {
    Rect { x: rect.origin.x, y: rect.origin.y, w: rect.size.width, h: rect.size.height }
}

fn ns_rect(rect: &Rect) -> NSRect {
    NSRect::new(NSPoint::new(rect.x, rect.y), NSSize::new(rect.w, rect.h))
}

/// The HUD's `NSWindow`. It lives as long as the app does.
#[derive(Clone, Copy)]
pub struct NativeWindow(id);

impl NativeWindow {
    pub fn of(window: &gpui::Window) -> Option<NativeWindow> {
        let handle = HasWindowHandle::window_handle(window).ok()?;
        let RawWindowHandle::AppKit(handle) = handle.as_raw() else { return None };
        let view = handle.ns_view.as_ptr() as id;
        let window: id = unsafe { msg_send![view, window] };
        (!window.is_null()).then_some(NativeWindow(window))
    }

    /// GPUI opens a titled window with a hidden title bar; the system rounds
    /// its corners and keeps it clear of the screen edge. The island is a bare
    /// panel that reaches the edge with square corners.
    pub fn make_borderless(&self) {
        unsafe {
            let _: () = msg_send![self.0, setStyleMask: BORDERLESS_PANEL];
            let _: () = msg_send![self.0, setHasShadow: YES];
        }
    }

    pub fn frame(&self) -> Rect {
        rect_of(unsafe { msg_send![self.0, frame] })
    }

    /// The visible frame (no menu bar, no Dock) of the screen the window is on.
    pub fn bounds(&self) -> Rect {
        unsafe {
            let mut screen: id = msg_send![self.0, screen];
            if screen.is_null() {
                screen = msg_send![class!(NSScreen), mainScreen];
            }
            if screen.is_null() {
                return Rect { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 };
            }
            rect_of(msg_send![screen, visibleFrame])
        }
    }

    pub fn pointer(&self) -> Pointer {
        let (mouse, buttons): (NSPoint, u64) =
            unsafe { (msg_send![class!(NSEvent), mouseLocation], msg_send![class!(NSEvent), pressedMouseButtons]) };
        Pointer { now: Instant::now(), mouse: (mouse.x, mouse.y), buttons, frame: self.frame(), bounds: self.bounds() }
    }

    /// Carries out the window part of the island's effects.
    pub fn apply(&self, effects: &[Effect]) {
        for effect in effects {
            match effect {
                Effect::Frame { rect, alpha, shadow, animated } => unsafe {
                    let _: () = msg_send![self.0, setAlphaValue: *alpha];
                    let _: () = msg_send![self.0, setHasShadow: if *shadow { YES } else { NO }];
                    if *animated {
                        let _: () = msg_send![class!(NSAnimationContext), beginGrouping];
                        let context: id = msg_send![class!(NSAnimationContext), currentContext];
                        let _: () = msg_send![context, setDuration: SLIDE_SECONDS];
                        let animator: id = msg_send![self.0, animator];
                        let _: () = msg_send![animator, setFrame: ns_rect(rect) display: YES];
                        let _: () = msg_send![class!(NSAnimationContext), endGrouping];
                    } else {
                        let _: () = msg_send![self.0, setFrame: ns_rect(rect) display: YES];
                    }
                    if *shadow {
                        let _: () = msg_send![self.0, invalidateShadow];
                    }
                },
                Effect::Origin { x, y } => unsafe {
                    let _: () = msg_send![self.0, setFrameOrigin: NSPoint::new(*x, *y)];
                },
                Effect::ToggleRecording | Effect::Persist => {}
            }
        }
    }
}

/// The visible frame of the main screen, before there is a window.
pub fn main_screen_bounds() -> Option<Rect> {
    unsafe {
        let screen: id = msg_send![class!(NSScreen), mainScreen];
        (!screen.is_null()).then(|| rect_of(msg_send![screen, visibleFrame]))
    }
}

/// The height of the primary screen: AppKit measures y up from its bottom,
/// GPUI down from its top.
pub fn primary_screen_height() -> Option<f64> {
    unsafe {
        let screens: id = msg_send![class!(NSScreen), screens];
        let count: u64 = msg_send![screens, count];
        if count == 0 {
            return None;
        }
        let primary: id = msg_send![screens, objectAtIndex: 0u64];
        let frame: NSRect = msg_send![primary, frame];
        Some(frame.size.height)
    }
}

fn with_key<R>(key: &str, body: impl FnOnce(id, id) -> R) -> R {
    unsafe {
        let defaults: id = msg_send![class!(NSUserDefaults), standardUserDefaults];
        let key = NSString::alloc(nil).init_str(key);
        let result = body(defaults, key);
        let _: () = msg_send![key, release];
        result
    }
}

/// Where the island was left: its edge and the place along it.
pub fn saved_island() -> Option<(Edge, f64)> {
    let edge = with_key(EDGE_KEY, |defaults, key| unsafe {
        let value: id = msg_send![defaults, stringForKey: key];
        if value.is_null() {
            return None;
        }
        let text: *const std::os::raw::c_char = msg_send![value, UTF8String];
        (!text.is_null()).then(|| CStr::from_ptr(text).to_string_lossy().into_owned())
    })?;
    let along: f64 = with_key(ALONG_KEY, |defaults, key| unsafe { msg_send![defaults, doubleForKey: key] });
    Some((Edge::parse(&edge)?, along))
}

pub fn save_island(edge: Edge, along: f64) {
    with_key(EDGE_KEY, |defaults, key| unsafe {
        let value = NSString::alloc(nil).init_str(edge.name());
        let _: () = msg_send![defaults, setObject: value forKey: key];
        let _: () = msg_send![value, release];
    });
    with_key(ALONG_KEY, |defaults, key| unsafe {
        let _: () = msg_send![defaults, setDouble: along forKey: key];
    });
}

pub fn saved_record_format() -> Option<RecordFormat> {
    let raw = with_key(FORMAT_KEY, |defaults, key| unsafe {
        let value: id = msg_send![defaults, stringForKey: key];
        if value.is_null() {
            return None;
        }
        let text: *const std::os::raw::c_char = msg_send![value, UTF8String];
        (!text.is_null()).then(|| CStr::from_ptr(text).to_string_lossy().into_owned())
    })?;
    RecordFormat::parse(&raw)
}

pub fn save_record_format(format: RecordFormat) {
    with_key(FORMAT_KEY, |defaults, key| unsafe {
        let value = NSString::alloc(nil).init_str(format.name());
        let _: () = msg_send![defaults, setObject: value forKey: key];
        let _: () = msg_send![value, release];
    });
}
