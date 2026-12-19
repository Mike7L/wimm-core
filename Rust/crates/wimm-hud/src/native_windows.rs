//! The Win32 side of the island: GPUI can size a window but not place it or
//! read the pointer outside it, so these go to the `HWND` directly. Main thread
//! only, like everything that touches the window.
//!
//! The island thinks in AppKit's terms — points, y up from the bottom of the
//! primary screen — so every rectangle is converted on the way in and out:
//! Win32 gives physical pixels with y down from the top.
//!
//! Anything here that moves or resizes the window makes Windows call back into
//! GPUI, so `apply` must run outside an entity update.

use std::ffi::c_void;
use std::path::PathBuf;
use std::time::Instant;

use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use serde_json::{json, Map, Value};

use crate::island::{Edge, Effect, Pointer, Rect};
use wimm_core::RecordFormat;

const EDGE_KEY: &str = "WimmHUD.islandEdge";
const ALONG_KEY: &str = "WimmHUD.islandAlong";
const FORMAT_KEY: &str = "recordFormat";

type Hwnd = *mut c_void;

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct WinRect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[repr(C)]
#[derive(Default)]
struct WinPoint {
    x: i32,
    y: i32,
}

#[repr(C)]
struct MonitorInfo {
    size: u32,
    monitor: WinRect,
    work: WinRect,
    flags: u32,
}

const GWL_STYLE: i32 = -16;
const GWL_EXSTYLE: i32 = -20;
const WS_POPUP: isize = 0x8000_0000;
const WS_VISIBLE: isize = 0x1000_0000;
const WS_CLIPCHILDREN: isize = 0x0200_0000;
const WS_CLIPSIBLINGS: isize = 0x0400_0000;
const WS_EX_TOPMOST: isize = 0x0000_0008;
const WS_EX_TOOLWINDOW: isize = 0x0000_0080;
const WS_EX_APPWINDOW: isize = 0x0004_0000;
const WS_EX_NOACTIVATE: isize = 0x0800_0000;
const HWND_TOPMOST: Hwnd = -1isize as Hwnd;
const SWP_NOSIZE: u32 = 0x0001;
const SWP_NOMOVE: u32 = 0x0002;
const SWP_NOACTIVATE: u32 = 0x0010;
const SWP_FRAMECHANGED: u32 = 0x0020;
const MONITOR_DEFAULTTOPRIMARY: u32 = 1;
const MONITOR_DEFAULTTONEAREST: u32 = 2;
const SM_CYSCREEN: i32 = 1;
const VK_LBUTTON: i32 = 1;
const VK_RBUTTON: i32 = 2;
const SM_SWAPBUTTON: i32 = 23;

#[link(name = "user32")]
extern "system" {
    fn GetWindowRect(window: Hwnd, rect: *mut WinRect) -> i32;
    fn SetWindowPos(window: Hwnd, after: Hwnd, x: i32, y: i32, w: i32, h: i32, flags: u32) -> i32;
    fn GetCursorPos(point: *mut WinPoint) -> i32;
    fn GetAsyncKeyState(key: i32) -> i16;
    fn MonitorFromWindow(window: Hwnd, flags: u32) -> *mut c_void;
    fn GetMonitorInfoW(monitor: *mut c_void, info: *mut MonitorInfo) -> i32;
    fn GetDpiForWindow(window: Hwnd) -> u32;
    fn GetDpiForSystem() -> u32;
    fn GetSystemMetrics(index: i32) -> i32;
    fn GetWindowLongPtrW(window: Hwnd, index: i32) -> isize;
    fn SetWindowLongPtrW(window: Hwnd, index: i32, value: isize) -> isize;
}

/// The primary screen's height in physical pixels: where y flips.
fn primary_height() -> f64 {
    f64::from(unsafe { GetSystemMetrics(SM_CYSCREEN) })
}

fn scale_of(dpi: u32) -> f64 {
    if dpi == 0 {
        1.0
    } else {
        f64::from(dpi) / 96.0
    }
}

/// Physical pixels, y down → points, y up.
fn to_points(rect: &WinRect, scale: f64) -> Rect {
    Rect {
        x: f64::from(rect.left) / scale,
        y: (primary_height() - f64::from(rect.bottom)) / scale,
        w: f64::from(rect.right - rect.left) / scale,
        h: f64::from(rect.bottom - rect.top) / scale,
    }
}

fn work_area(monitor: *mut c_void, scale: f64) -> Option<Rect> {
    let mut info = MonitorInfo { size: size_of::<MonitorInfo>() as u32, monitor: WinRect::default(), work: WinRect::default(), flags: 0 };
    // SAFETY: `info` is a correctly sized MONITORINFO.
    (!monitor.is_null() && unsafe { GetMonitorInfoW(monitor, &mut info) } != 0).then(|| to_points(&info.work, scale))
}

/// The HUD's window. It lives as long as the app does.
#[derive(Clone, Copy)]
pub struct NativeWindow(Hwnd);

// SAFETY: the handle is only used on the main thread, by tasks GPUI runs there.
unsafe impl Send for NativeWindow {}

impl NativeWindow {
    pub fn of(window: &gpui::Window) -> Option<NativeWindow> {
        let handle = HasWindowHandle::window_handle(window).ok()?;
        let RawWindowHandle::Win32(handle) = handle.as_raw() else { return None };
        Some(NativeWindow(handle.hwnd.get() as Hwnd))
    }

    fn scale(&self) -> f64 {
        scale_of(unsafe { GetDpiForWindow(self.0) })
    }

    /// The island is a bare panel above other windows: no frame, no taskbar
    /// button, and a click on it does not take the keyboard from other work.
    pub fn make_borderless(&self) {
        // SAFETY: plain style changes on a live window.
        unsafe {
            SetWindowLongPtrW(self.0, GWL_STYLE, WS_POPUP | WS_VISIBLE | WS_CLIPCHILDREN | WS_CLIPSIBLINGS);
            let extended = GetWindowLongPtrW(self.0, GWL_EXSTYLE);
            SetWindowLongPtrW(
                self.0,
                GWL_EXSTYLE,
                (extended | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE) & !WS_EX_APPWINDOW,
            );
            SetWindowPos(self.0, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }
    }

    pub fn frame(&self) -> Rect {
        let mut rect = WinRect::default();
        // SAFETY: `rect` is a valid out pointer.
        unsafe { GetWindowRect(self.0, &mut rect) };
        to_points(&rect, self.scale())
    }

    /// The work area (no taskbar) of the screen the window is on.
    pub fn bounds(&self) -> Rect {
        let monitor = unsafe { MonitorFromWindow(self.0, MONITOR_DEFAULTTONEAREST) };
        work_area(monitor, self.scale()).unwrap_or(Rect { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 })
    }

    pub fn pointer(&self) -> Pointer {
        let scale = self.scale();
        let mut mouse = WinPoint::default();
        // SAFETY: `mouse` is a valid out pointer; the key states take no pointers.
        let (left, right) = unsafe {
            GetCursorPos(&mut mouse);
            let swapped = GetSystemMetrics(SM_SWAPBUTTON) != 0;
            let down = |key| GetAsyncKeyState(key) < 0;
            // The key states are of the physical buttons; a left-handed mouse swaps them.
            if swapped {
                (down(VK_RBUTTON), down(VK_LBUTTON))
            } else {
                (down(VK_LBUTTON), down(VK_RBUTTON))
            }
        };
        Pointer {
            now: Instant::now(),
            mouse: (f64::from(mouse.x) / scale, (primary_height() - f64::from(mouse.y)) / scale),
            buttons: u64::from(left) | (u64::from(right) << 1),
            frame: self.frame(),
            bounds: self.bounds(),
        }
    }

    fn place(&self, rect: Option<&Rect>, x: f64, y_top_edge: f64) {
        let scale = self.scale();
        let left = (x * scale).round() as i32;
        let top = (primary_height() - y_top_edge * scale).round() as i32;
        // SAFETY: a move or resize of a live window.
        unsafe {
            match rect {
                Some(rect) => SetWindowPos(
                    self.0,
                    HWND_TOPMOST,
                    left,
                    top,
                    (rect.w * scale).round() as i32,
                    (rect.h * scale).round() as i32,
                    SWP_NOACTIVATE,
                ),
                None => SetWindowPos(self.0, HWND_TOPMOST, left, top, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE),
            };
        }
    }

    /// Carries out the window part of the island's effects. The window's
    /// opacity and shadow are AppKit's; here a move is immediate.
    pub fn apply(&self, effects: &[Effect]) {
        for effect in effects {
            match effect {
                Effect::Frame { rect, .. } => self.place(Some(rect), rect.x, rect.max_y()),
                Effect::Origin { x, y } => {
                    let height = self.frame().h;
                    self.place(None, *x, *y + height);
                }
                Effect::ToggleRecording | Effect::Persist => {}
            }
        }
    }
}

/// The work area of the primary screen, before there is a window.
pub fn main_screen_bounds() -> Option<Rect> {
    let monitor = unsafe { MonitorFromWindow(std::ptr::null_mut(), MONITOR_DEFAULTTOPRIMARY) };
    work_area(monitor, scale_of(unsafe { GetDpiForSystem() }))
}

/// The height of the primary screen in points: the island measures y up from
/// its bottom, GPUI down from its top.
pub fn primary_screen_height() -> Option<f64> {
    let height = primary_height();
    (height > 0.0).then(|| height / scale_of(unsafe { GetDpiForSystem() }))
}

// MARK: - Preferences

/// `%APPDATA%\wimm-hud\settings.json`: what `defaults` holds on the Mac.
fn settings_path() -> Option<PathBuf> {
    Some(PathBuf::from(std::env::var_os("APPDATA")?).join("wimm-hud").join("settings.json"))
}

fn settings() -> Map<String, Value> {
    settings_path()
        .and_then(|path| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default()
}

fn save(changes: &[(&str, Value)]) {
    let Some(path) = settings_path() else { return };
    let mut all = settings();
    for (key, value) in changes {
        all.insert((*key).to_string(), value.clone());
    }
    let written = path.parent().map(std::fs::create_dir_all).transpose().and_then(|_| {
        let temp = path.with_extension("tmp");
        std::fs::write(&temp, Value::Object(all).to_string())?;
        std::fs::rename(&temp, &path)
    });
    if let Err(error) = written {
        eprintln!("[wimm-hud] could not save the settings: {error}");
    }
}

/// Where the island was left: its edge and the place along it.
pub fn saved_island() -> Option<(Edge, f64)> {
    let all = settings();
    Some((Edge::parse(all.get(EDGE_KEY)?.as_str()?)?, all.get(ALONG_KEY).and_then(Value::as_f64).unwrap_or(0.0)))
}

pub fn save_island(edge: Edge, along: f64) {
    save(&[(EDGE_KEY, json!(edge.name())), (ALONG_KEY, json!(along))]);
}

pub fn saved_record_format() -> Option<RecordFormat> {
    RecordFormat::parse(settings().get(FORMAT_KEY)?.as_str()?)
}

pub fn save_record_format(format: RecordFormat) {
    save(&[(FORMAT_KEY, json!(format.name()))]);
}
