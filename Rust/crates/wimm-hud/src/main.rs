//! Wimm HUD: a small floating panel that records voice notes into the library,
//! lists its notes and opens one to read. GPUI front end over `wimm-core`.
//!
//! By default the panel is an island, as in Studio: a pill on a screen edge
//! that opens under the pointer (see `island`). `--no-island` keeps it a free panel.

mod capture;
mod island;
#[cfg(target_os = "macos")]
mod native;
#[cfg(windows)]
#[path = "native_windows.rs"]
mod native;

use std::ops::Range;
use std::sync::atomic::{AtomicBool, Ordering};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use gpui::{
    actions, div, point, prelude::*, px, rgb, rgba, size, uniform_list, App, Application, Bounds, ClickEvent,
    Context, Div, FocusHandle, FontWeight, KeyBinding, MouseButton, MouseDownEvent, ScrollHandle, SharedString,
    Stateful, Window, WindowBackgroundAppearance, WindowBounds, WindowKind, WindowOptions,
};
use wimm_core::recall;
use wimm_core::recorder::{self, InputDevice, RecordFormat};
use wimm_core::{awaits_transcript, load_note, Index, Note, NoteHead, NoteKind, Store};

use capture::{Capture, Phase, Snapshot};
use island::{Edge, Effect, Island, Pointer, Rect};
use native::NativeWindow;

actions!(wimm_hud, [ToggleRecording, CloseNote, Quit]);

/// The quit shortcut as the hint line names it.
const QUIT_KEY: &str = if cfg!(target_os = "macos") { "⌘Q" } else { "Ctrl+Q" };

/// Set by SIGINT/SIGTERM/SIGHUP: the HUD then saves a running recording and quits.
static TERMINATE: AtomicBool = AtomicBool::new(false);

const USAGE: &str = "\
wimm-hud — floating recorder for the Wimm note library

Usage: wimm-hud [--record] [--library DIR] [--edge EDGE] [--no-island] [--format FMT]

  --record        start recording at launch
  --library DIR   library directory (default: $WIMM_BASE_DIR, else
                  ~/Library/Application Support/WimmRust)
  --edge EDGE     attach the pill to the middle of this screen edge:
                  top, bottom, left or right (default: where it was left)
  --no-island     a free floating panel instead of the pill
  --format FMT    audio format: aac or opus (saved in preferences; default: aac)

The HUD is a pill on a screen edge. Point at it and the panel opens, move away
and it closes; a click inside keeps it open until ↕ collapses it. A click on the
pill starts and stops a recording, a right click opens the panel to stay. Drag
the pill or the panel anywhere: it attaches to the nearest edge.

Space starts and stops a recording, ⌘Q quits (a running recording is saved).
With the Swift wimm-cli installed, the words heard show while recording and
Parakeet reads the file afterwards (WIMM_LIVE=0 turns the live text off).
Click a note to read it, Esc returns to the list.";

struct Options {
    store: Store,
    record_at_launch: bool,
    /// The pill on a screen edge rather than a free panel.
    island: bool,
    /// Where to attach the pill, when asked for.
    edge: Option<Edge>,
    /// Explicit audio format override; saved to NSUserDefaults when given.
    format: Option<RecordFormat>,
}

impl Options {
    fn parse(arguments: impl Iterator<Item = String>) -> Result<Options, String> {
        let mut options = Options {
            store: Store::from_env(),
            record_at_launch: false,
            island: true,
            edge: None,
            format: None,
        };
        let mut arguments = arguments;
        while let Some(argument) = arguments.next() {
            match argument.as_str() {
                "--record" => options.record_at_launch = true,
                "--library" => {
                    let path = arguments.next().ok_or("--library needs a directory")?;
                    options.store = Store::at(wimm_core::store::expand_tilde(&path));
                }
                "--no-island" => options.island = false,
                "--edge" => {
                    let name = arguments.next().ok_or("--edge needs top, bottom, left or right")?;
                    options.edge =
                        Some(Edge::parse(&name).ok_or(format!("--edge takes top, bottom, left or right, not {name}"))?);
                }
                "--format" => {
                    let name = arguments.next().ok_or("--format needs aac or opus")?;
                    options.format =
                        Some(RecordFormat::parse(&name).ok_or(format!("--format takes aac or opus, not {name}"))?);
                }
                "-h" | "--help" => return Err(String::new()),
                other => return Err(format!("unknown argument: {other}")),
            }
        }
        Ok(options)
    }
}

const WINDOW_WIDTH: f32 = 440.0;
const WINDOW_HEIGHT: f32 = 236.0;
/// The panel grows to this while a note is open.
const NOTE_HEIGHT: f32 = 480.0;
const BAR_HEIGHT: f32 = 38.0;
const METER_BARS: usize = 14;
/// Characters of live text the status line shows; its end is what matters.
const LIVE_TAIL_CHARS: usize = 62;
const ROW_HEIGHT: f32 = 22.0;
/// Ticks (80 ms) between looks at the library for notes made elsewhere.
const REFRESH_TICKS: u32 = 60;

// The window cannot be resized, so text columns have fixed widths and `ellipsize`
// cuts each line to its column (GPUI's own `truncate()` only clips here: its
// ellipsis needs a width the layout pass does not hand a text node in a row).
const TIME_WIDTH: f32 = 74.0;
const KIND_WIDTH: f32 = 34.0;
/// Window − border − feed padding.
const TEXT_WIDTH: f32 = WINDOW_WIDTH - 2.0 - 24.0;
/// The feed's width − the two leading columns − two gaps.
const ROW_TEXT_WIDTH: f32 = TEXT_WIDTH - TIME_WIDTH - KIND_WIDTH - 16.0;
const MIC_SIZE: f32 = 26.0;
const TIMER_WIDTH: f32 = 48.0;
const METER_WIDTH: f32 = METER_BARS as f32 * 5.0 - 2.0;
const SMALL_BUTTON: f32 = 20.0;
const BAR_GAP: f32 = 8.0;
/// Window − border − bar padding.
const BAR_INNER: f32 = WINDOW_WIDTH - 2.0 - 16.0;
/// The bar − mic, timer, meter, close − four gaps.
const DEVICE_WIDTH: f32 = BAR_INNER - MIC_SIZE - TIMER_WIDTH - METER_WIDTH - SMALL_BUTTON - 4.0 * BAR_GAP;
/// In the island the record button answers over the pill's whole length, so a
/// click lands on it whether or not the panel has opened under the pointer.
const ISLAND_MIC_WIDTH: f32 = island::LENGTH as f32;
/// On a side edge: the bar − mic, timer, meter, collapse, close − five gaps.
const SIDE_DEVICE_WIDTH: f32 =
    BAR_INNER - ISLAND_MIC_WIDTH - TIMER_WIDTH - METER_WIDTH - 2.0 * SMALL_BUTTON - 5.0 * BAR_GAP;
/// On the top or bottom edge the record button sits in the middle, where the
/// pill is, with half of the rest on either side of it.
const BAR_HALF: f32 = (BAR_INNER - ISLAND_MIC_WIDTH - 2.0 * BAR_GAP) / 2.0;
/// The right half − collapse, close − two gaps.
const HALF_DEVICE_WIDTH: f32 = BAR_HALF - 2.0 * SMALL_BUTTON - 2.0 * BAR_GAP;
/// Bars on each side of the pill's microphone.
const PILL_BARS: usize = 5;
/// Meter level below which the pill draws no sound (Studio's `soundFloor`).
const SOUND_FLOOR: f32 = 0.16;
/// Pause between looks at the pointer: while something moves, and at rest.
const ISLAND_FAST: Duration = Duration::from_millis(16);
const ISLAND_IDLE: Duration = Duration::from_millis(33);

const PANEL: u32 = 0x1c1c1e;
const BAR: u32 = 0x2c2c2e;
const TEXT: u32 = 0xf2f2f7;
const DIM: u32 = 0x8e8e93;
const RED: u32 = 0xff453a;
const GREEN: u32 = 0x30d158;
const HOVER: u32 = 0xffffff1a;
const BORDER: u32 = 0xffffff1f;
/// The pill while recording: dark red, cinnabar while sound is heard (Studio's colours).
const PILL_RED: u32 = 0x6b1c0d;
const CINNABAR: u32 = 0xe8401c;

fn kind_label(kind: NoteKind) -> &'static str {
    match kind {
        NoteKind::Audio => "звук",
        NoteKind::Text => "текст",
        NoteKind::Image => "фото",
        NoteKind::Pdf => "pdf",
        NoteKind::Document => "файл",
    }
}

/// One line of the feed above the bar, built from a head only while in view.
struct Row {
    time: SharedString,
    kind: &'static str,
    text: SharedString,
}

impl Row {
    fn of(head: &NoteHead) -> Row {
        // A preview of the text, else the media type: no generated titles.
        let text = if !head.preview.is_empty() {
            head.preview.clone()
        } else if awaits_transcript(head.kind, head.speech.as_deref()) {
            match head.duration {
                Some(seconds) => format!("запись, {}", clock(Duration::from_secs_f64(seconds))),
                None => "запись".to_string(),
            }
        } else {
            head.file_name.clone()
        };
        Row {
            time: head.date.format("%d.%m %H:%M").to_string().into(),
            kind: kind_label(head.kind),
            text: text.into(),
        }
    }
}

/// One labelled text of an open note, cut into its lines.
struct Section {
    label: Option<&'static str>,
    lines: Vec<SharedString>,
    /// A remark of the HUD's own rather than the note's text.
    remark: bool,
}

impl Section {
    fn remark(text: String) -> Section {
        Section { label: None, lines: vec![text.into()], remark: true }
    }
}

/// The note opened over the feed.
struct Detail {
    path: PathBuf,
    heading: SharedString,
    title: Option<SharedString>,
    sections: Vec<Section>,
}

impl Detail {
    fn of(note: &Note) -> Detail {
        let mut heading = format!("{} · {}", note.date.format("%d.%m.%Y %H:%M"), kind_label(note.kind));
        if let Some(seconds) = note.duration {
            heading.push_str(&format!(" · {}", clock(Duration::from_secs_f64(seconds))));
        }
        Detail {
            path: note.path.clone(),
            heading: heading.into(),
            title: note.title.clone().map(Into::into),
            sections: sections(note),
        }
    }
}

/// Every text the note carries, each under its own label: what a model wrote
/// is never shown as the note's own words. A text longer than
/// `recall::MAX_NOTE_CHARS` is cut and says so.
fn sections(note: &Note) -> Vec<Section> {
    // A silent or failed recording may store a marker in place of a transcript.
    let body = if note.kind == NoteKind::Audio && note.chars() == 0 { "" } else { note.text.as_str() };
    let body_label = match note.kind {
        NoteKind::Text => None,
        NoteKind::Audio => Some("Расшифровка"),
        _ => Some("Текст документа"),
    };
    let variants = [
        (Some("Резюме (написано моделью)"), note.summary.as_deref()),
        (body_label, Some(body).filter(|text| !text.is_empty())),
        (Some("Услышано при записи"), note.live_text.as_deref()),
        (Some("Текст с изображения"), note.ocr_text.as_deref()),
    ];
    let mut out = Vec::new();
    for (label, text) in variants {
        let Some(text) = text else { continue };
        let total = text.chars().count();
        let shown: String = text.chars().take(recall::MAX_NOTE_CHARS).collect();
        out.push(Section {
            label,
            lines: shown.lines().map(|line| line.trim_end().to_string().into()).collect(),
            remark: false,
        });
        if total > recall::MAX_NOTE_CHARS {
            out.push(Section::remark(format!(
                "Показано {} из {total} знаков. Целиком: wimm notes get {} --full",
                recall::MAX_NOTE_CHARS,
                &note.id[..note.id.len().min(8)]
            )));
        }
    }
    if out.is_empty() {
        out.push(Section::remark(
            match (note.kind, note.speech.as_deref()) {
                (kind, speech) if awaits_transcript(kind, speech) => "Расшифровки пока нет.",
                (NoteKind::Audio, _) => "Речи в записи нет.",
                _ => "Текста нет.",
            }
            .to_string(),
        ));
    }
    out
}

struct Hud {
    capture: Capture,
    snapshot: Snapshot,
    /// Finished recordings and file runs already shown, to reload the feed once per each.
    seen_finished: u64,
    seen_transcribed: u64,
    devices: Vec<InputDevice>,
    /// Index into `devices`; `None` is the system default input.
    selected: Option<usize>,
    format: RecordFormat,
    store: Store,
    /// Taken while a background load holds it.
    library: Option<Index>,
    reload_pending: bool,
    /// Ticks since the library was last read.
    idle_ticks: u32,
    /// Every note's line in the feed, newest first. Texts stay on disk until a
    /// note is opened.
    notes: Vec<Arc<NoteHead>>,
    /// The note being read, shown in place of the feed.
    open: Option<Detail>,
    note_scroll: ScrollHandle,
    focus: FocusHandle,
    /// The pill on a screen edge; `None` is a free floating panel.
    island: Option<Island>,
    native: Option<NativeWindow>,
    /// The visible frame of the HUD's screen, as last seen.
    bounds: Rect,
    /// Window moves the island asked for; they are carried out outside an update.
    window_effects: Vec<Effect>,
    /// What the pill's bars show: the sound heard lately, newest first, 0…1.
    heard: [f32; PILL_BARS],
}

/// Where the island starts: the edge asked for, else where it was left, else top center.
fn island_at_launch(edge: Option<Edge>) -> Island {
    let (edge, along) = match edge {
        Some(edge) => (edge, 0.5),
        None => native::saved_island().unwrap_or((Edge::Top, 0.5)),
    };
    Island::new(edge, along, (WINDOW_WIDTH as f64, WINDOW_HEIGHT as f64))
}

impl Hud {
    fn new(options: Options, window: &mut Window, cx: &mut Context<Self>) -> Hud {
        let Options { store, record_at_launch, island: wants_island, edge, format } = options;
        let format = match format {
            Some(format) => {
                native::save_record_format(format);
                format
            }
            None => native::saved_record_format().unwrap_or_default(),
        };
        let native = if wants_island { NativeWindow::of(window) } else { None };
        let bounds = native::main_screen_bounds().unwrap_or(Rect { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 });
        let island = native.map(|_| island_at_launch(edge));
        let mut window_effects = Vec::new();
        if let (Some(island), Some(native)) = (&island, native) {
            if edge.is_some() {
                native::save_island(island.edge(), island.along());
            }
            window_effects.push(island.rest(&bounds, false));
            Self::drive_island(native, cx);
        } else if wants_island {
            // No window to place: stay a free panel (the window was opened pill-sized).
            window.resize(size(px(WINDOW_WIDTH), px(WINDOW_HEIGHT)));
        }
        let capture = Capture::new(store.clone());
        let focus = cx.focus_handle();
        window.focus(&focus);

        // The recorder lives on its own thread; poll its snapshot.
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(80)).await;
            if this.update(cx, |hud, cx| hud.tick(cx)).is_err() {
                break;
            }
        })
        .detach();

        let mut hud = Hud {
            snapshot: capture.snapshot(),
            capture,
            seen_finished: 0,
            seen_transcribed: 0,
            devices: recorder::input_devices().unwrap_or_default(),
            selected: None,
            format,
            library: Some(Index::new(store.clone())),
            store,
            reload_pending: false,
            idle_ticks: 0,
            notes: Vec::new(),
            open: None,
            note_scroll: ScrollHandle::new(),
            focus,
            island,
            native,
            bounds,
            window_effects,
            heard: [0.0; PILL_BARS],
        };
        hud.reload(cx);
        if record_at_launch {
            hud.toggle(cx);
        }
        hud
    }

    /// Looks at the pointer a few dozen times a second and lets the island
    /// react: hover, drags and morphs all run off this one loop. The window is
    /// moved here, between updates, because AppKit calls back into GPUI when it moves.
    fn drive_island(native: NativeWindow, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            native.make_borderless();
            loop {
                let pointer = native.pointer();
                let Ok((effects, pause)) = this.update(cx, |hud, cx| hud.step_island(pointer, cx)) else { break };
                native.apply(&effects);
                cx.background_executor().timer(pause).await;
            }
        })
        .detach();
    }

    fn step_island(&mut self, pointer: Pointer, cx: &mut Context<Self>) -> (Vec<Effect>, Duration) {
        let mut out = Vec::new();
        let mut busy = false;
        if let Some(island) = &mut self.island {
            island.step(&pointer, &mut out);
            busy = island.is_busy();
            // The Dock moved or the resolution changed: back to the edge.
            if pointer.bounds != self.bounds && !busy && out.is_empty() {
                out.push(island.rest(&pointer.bounds, false));
            }
        }
        self.bounds = pointer.bounds;
        self.run(out, cx);
        (std::mem::take(&mut self.window_effects), if busy { ISLAND_FAST } else { ISLAND_IDLE })
    }

    /// Carries out what the island asked for; window moves wait in `window_effects`.
    fn run(&mut self, effects: Vec<Effect>, cx: &mut Context<Self>) {
        if effects.is_empty() {
            return;
        }
        for effect in effects {
            match effect {
                Effect::ToggleRecording => self.toggle(cx),
                Effect::Persist => {
                    if let Some(island) = &self.island {
                        native::save_island(island.edge(), island.along());
                    }
                }
                moved => self.window_effects.push(moved),
            }
        }
        cx.notify();
    }

    /// Moves the window as soon as this update is over, without waiting for the next step.
    fn move_window_soon(&mut self, cx: &mut Context<Self>) {
        let Some(native) = self.native else { return };
        if self.window_effects.is_empty() {
            return;
        }
        cx.spawn(async move |this, cx| {
            if let Ok(effects) = this.update(cx, |hud, _| std::mem::take(&mut hud.window_effects)) {
                native.apply(&effects);
            }
        })
        .detach();
    }

    /// Any mouse button went down in the window: a click inside the open panel
    /// pins it, a right click on the pill opens it.
    fn island_mouse_down(&mut self, event: &MouseDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        let (Some(island), Some(native)) = (&mut self.island, self.native) else { return };
        let y = f32::from(event.position.y);
        let height = f32::from(window.bounds().size.height);
        // The bar is on the screen edge's side when that is the top.
        let in_bar = if island.edge() == Edge::Top { y <= BAR_HEIGHT + 1.0 } else { y >= height - BAR_HEIGHT - 1.0 };
        let mut out = Vec::new();
        island.mouse_down(event.button == MouseButton::Right, in_bar, &native.pointer(), &mut out);
        self.run(out, cx);
        self.move_window_soon(cx);
    }

    /// The left button went down on the background: a drag, or a click on the pill.
    fn background_press(&mut self, window: &mut Window) {
        match (&mut self.island, self.native) {
            (Some(island), Some(native)) => island.press(&native.pointer()),
            // The panel has no title bar: drag it by its background.
            _ => window.start_window_move(),
        }
    }

    fn collapse_island(&mut self, cx: &mut Context<Self>) {
        let (Some(island), Some(native)) = (&mut self.island, self.native) else { return };
        let mut out = Vec::new();
        island.toggle(&native.pointer(), &mut out);
        self.run(out, cx);
        self.move_window_soon(cx);
    }

    /// The panel's size: taller while a note is open.
    fn panel_size(&self) -> (f32, f32) {
        (WINDOW_WIDTH, if self.open.is_some() { NOTE_HEIGHT } else { WINDOW_HEIGHT })
    }

    fn resize_panel(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (width, height) = self.panel_size();
        match &mut self.island {
            Some(island) => {
                let mut out = Vec::new();
                island.set_expanded_size((width as f64, height as f64), &self.bounds, &mut out);
                self.run(out, cx);
                self.move_window_soon(cx);
            }
            None => window.resize(size(px(width), px(height))),
        }
    }

    fn tick(&mut self, cx: &mut Context<Self>) {
        if TERMINATE.load(Ordering::SeqCst) {
            self.quit(cx);
            return;
        }
        let next = self.capture.snapshot();
        let recording = matches!(next.phase, Phase::Recording { .. });
        if self.island.is_some() {
            // Bar `i` of the pill shows what was heard `i` ticks ago, so the wave travels outward.
            let heard = if recording { ((next.level - SOUND_FLOOR) / (1.0 - SOUND_FLOOR) * 1.8).clamp(0.0, 1.0) } else { 0.0 };
            self.heard.rotate_right(1);
            self.heard[0] = heard;
        }
        let changed = (recording && self.island.is_some())
            || next.phase != self.snapshot.phase
            || next.finished != self.snapshot.finished
            || next.elapsed.as_secs() != self.snapshot.elapsed.as_secs()
            || meter_bars(next.level) != meter_bars(self.snapshot.level)
            || next.live_text != self.snapshot.live_text
            || next.transcribing != self.snapshot.transcribing;
        self.snapshot = next;
        self.idle_ticks += 1;
        if self.snapshot.finished != self.seen_finished || self.snapshot.transcribed != self.seen_transcribed {
            self.seen_finished = self.snapshot.finished;
            self.seen_transcribed = self.snapshot.transcribed;
            self.reload(cx);
        } else if self.idle_ticks >= REFRESH_TICKS {
            // Notes also arrive from the CLI, an agent or another app.
            self.reload(cx);
        }
        if changed {
            cx.notify();
        }
    }

    /// Reads the library on a background thread; the first load of a large
    /// library takes seconds, later ones only rebuild what changed.
    fn reload(&mut self, cx: &mut Context<Self>) {
        let Some(mut library) = self.library.take() else {
            self.reload_pending = true;
            return;
        };
        self.idle_ticks = 0;
        let shown = self.notes.clone();
        let load = cx.background_executor().spawn(async move {
            let feed = match library.refresh() {
                // An unchanged note keeps its allocation, so this compares cheaply.
                Ok(notes) if same_notes(notes, &shown) => None,
                Ok(notes) => Some(notes.to_vec()),
                Err(error) => {
                    eprintln!("[wimm-hud] could not read the library: {error:#}");
                    None
                }
            };
            (library, feed)
        });
        cx.spawn(async move |this, cx| {
            let (library, feed) = load.await;
            this.update(cx, |hud, cx| {
                hud.library = Some(library);
                if let Some(notes) = feed {
                    // An open note follows its file: a transcript may have arrived.
                    // One that left the library stays on screen until closed.
                    let reopened = hud.open.as_ref().and_then(|open| {
                        let changed = |head: &Arc<NoteHead>| {
                            head.path == open.path && !hud.notes.iter().any(|old| Arc::ptr_eq(old, head))
                        };
                        notes.iter().any(changed).then(|| load_note(&hud.store, &open.path)).flatten()
                    });
                    hud.notes = notes;
                    if let Some(note) = reopened {
                        hud.open = Some(Detail::of(&note));
                    }
                    cx.notify();
                }
                if std::mem::take(&mut hud.reload_pending) {
                    hud.reload(cx);
                }
            })
            .ok();
        })
        .detach();
    }

    fn open_note(&mut self, index: usize, window: &mut Window, cx: &mut Context<Self>) {
        let Some(head) = self.notes.get(index) else { return };
        let Some(note) = load_note(&self.store, &head.path) else { return };
        self.open = Some(Detail::of(&note));
        self.note_scroll = ScrollHandle::new();
        self.resize_panel(window, cx);
        cx.notify();
    }

    fn close_note(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.open.take().is_some() {
            self.resize_panel(window, cx);
            cx.notify();
        }
    }

    /// The feed's rows in `range`, each opening its note on a click.
    fn feed_rows(&mut self, range: Range<usize>, window: &mut Window, cx: &mut Context<Self>) -> Vec<Stateful<Div>> {
        range
            .filter_map(|index| {
                let row = Row::of(self.notes.get(index)?);
                let text = ellipsize(&row.text, ROW_TEXT_WIDTH, 12.0, window, cx);
                Some(
                    div()
                        .id(index)
                        .flex()
                        .flex_none()
                        .items_center()
                        .w_full()
                        .h(px(ROW_HEIGHT))
                        .px_3()
                        .gap_2()
                        .cursor_pointer()
                        .hover(|style| style.bg(rgba(HOVER)))
                        // A click, not the start of a window drag.
                        .on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _, cx| cx.stop_propagation())
                        .on_click(cx.listener(move |hud, _: &ClickEvent, window, cx| hud.open_note(index, window, cx)))
                        .child(div().flex_none().w(px(TIME_WIDTH)).text_color(rgb(DIM)).child(row.time))
                        .child(div().flex_none().w(px(KIND_WIDTH)).text_color(rgb(DIM)).child(row.kind))
                        .child(
                            div().flex_none().w(px(ROW_TEXT_WIDTH)).overflow_hidden().whitespace_nowrap().child(text),
                        ),
                )
            })
            .collect()
    }

    /// The open note: a heading with the way back, then its texts, scrolling.
    fn note_view(&self, detail: &Detail, cx: &mut Context<Self>) -> Div {
        let back = button("back")
            .flex_none()
            .px_2()
            .rounded_md()
            .text_color(rgb(DIM))
            .hover(|style| style.bg(rgba(HOVER)))
            .child("‹ Список")
            .on_click(cx.listener(|hud, _: &ClickEvent, window, cx| hud.close_note(window, cx)));

        let mut body = div()
            .id("note")
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .track_scroll(&self.note_scroll)
            .px_3()
            .pb_2()
            .gap_1()
            // Scrolling the text is not a window drag either.
            .on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _, cx| cx.stop_propagation());
        if let Some(title) = &detail.title {
            body = body.child(
                div().w(px(TEXT_WIDTH)).text_size(px(13.0)).font_weight(FontWeight::SEMIBOLD).child(title.clone()),
            );
        }
        for section in &detail.sections {
            if let Some(label) = section.label {
                body = body.child(div().pt_1().text_size(px(11.0)).text_color(rgb(DIM)).child(label));
            }
            for line in &section.lines {
                body = body.child(if line.is_empty() {
                    div().h(px(6.0))
                } else {
                    div()
                        .w(px(TEXT_WIDTH))
                        .when(section.remark, |line| line.text_color(rgb(DIM)))
                        .child(line.clone())
                });
            }
        }

        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(0.0))
            .text_size(px(12.0))
            .child(
                div()
                    .flex()
                    .flex_none()
                    .items_center()
                    .gap_2()
                    .px_1()
                    .pt_2()
                    .pb_1()
                    .child(back)
                    .child(div().text_color(rgb(DIM)).child(detail.heading.clone())),
            )
            .child(body)
    }

    fn toggle(&mut self, cx: &mut Context<Self>) {
        match self.snapshot.phase {
            Phase::Idle => {
                let device = self.selected.and_then(|index| self.devices.get(index)).map(|d| d.name.clone());
                self.capture.start(device, self.format);
            }
            Phase::Recording { .. } => self.capture.stop(),
            // A second press while the microphone opens or the file closes does nothing.
            Phase::Starting | Phase::Saving => {}
        }
        cx.notify();
    }

    /// Steps through the inputs: system default → each device → system default.
    fn next_device(&mut self, cx: &mut Context<Self>) {
        if self.snapshot.phase != Phase::Idle {
            return;
        }
        self.devices = recorder::input_devices().unwrap_or_default();
        self.selected = match self.selected {
            None if !self.devices.is_empty() => Some(0),
            Some(index) if index + 1 < self.devices.len() => Some(index + 1),
            _ => None,
        };
        cx.notify();
    }

    fn quit(&mut self, cx: &mut Context<Self>) {
        // Closes the file of a recording in progress before the process ends.
        self.capture.shutdown();
        cx.quit();
    }

    fn device_label(&self) -> String {
        if let Phase::Recording { device, .. } = &self.snapshot.phase {
            return device.clone();
        }
        match self.selected.and_then(|index| self.devices.get(index)) {
            Some(device) => device.name.clone(),
            None => match self.devices.iter().find(|device| device.is_default) {
                Some(device) => format!("{} (системный)", device.name),
                None => "нет микрофона".to_string(),
            },
        }
    }

    /// The line under the feed: what is happening, or how the last note ended.
    fn status(&self) -> (String, u32) {
        match &self.snapshot.phase {
            Phase::Starting => ("Открываю микрофон…".to_string(), DIM),
            Phase::Saving => ("Сохраняю…".to_string(), DIM),
            // The last words heard, once there are any.
            Phase::Recording { path, .. } => match self.snapshot.live_text.as_deref().filter(|text| !text.is_empty()) {
                Some(text) => (tail(text, LIVE_TAIL_CHARS), TEXT),
                None => (
                    format!("Запись → {}", path.file_name().map(|n| n.to_string_lossy()).unwrap_or_default()),
                    RED,
                ),
            },
            Phase::Idle => match &self.snapshot.last {
                Some(Ok(done)) if done.silent => (
                    "Сохранено, но микрофон отдал тишину — проверьте доступ к микрофону".to_string(),
                    RED,
                ),
                Some(Ok(done)) => (
                    format!(
                        "Сохранено: {} · {} КБ{}",
                        clock(Duration::from_secs_f64(done.duration_seconds)),
                        done.bytes.div_ceil(1024),
                        if self.snapshot.transcribing > 0 { " · Parakeet читает запись…" } else { "" }
                    ),
                    GREEN,
                ),
                Some(Err(error)) => (format!("Ошибка: {error}"), RED),
                None if self.open.is_some() => ("Esc — к списку. Пробел — запись.".to_string(), DIM),
                None => (format!("Пробел — запись. {QUIT_KEY} — выход."), DIM),
            },
        }
    }
}

/// The end of `text` on one line, at most `width` characters.
fn tail(text: &str, width: usize) -> String {
    let line: Vec<char> = text.chars().map(|c| if c.is_whitespace() { ' ' } else { c }).collect();
    if line.len() <= width {
        return line.into_iter().collect();
    }
    std::iter::once('…').chain(line[line.len() - (width - 1)..].iter().copied()).collect()
}

/// `m:ss`, or `h:mm:ss` from an hour on.
fn clock(elapsed: Duration) -> String {
    let seconds = elapsed.as_secs();
    if seconds >= 3600 {
        format!("{}:{:02}:{:02}", seconds / 3600, seconds % 3600 / 60, seconds % 60)
    } else {
        format!("{}:{:02}", seconds / 60, seconds % 60)
    }
}

/// Whether two listings hold the very same notes in the same order.
fn same_notes(a: &[Arc<NoteHead>], b: &[Arc<NoteHead>]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(a, b)| Arc::ptr_eq(a, b))
}

fn meter_bars(level: f32) -> usize {
    (level.clamp(0.0, 1.0) * METER_BARS as f32).round() as usize
}

/// `text` on one line, ending in `…` when it is wider than `width` at `font_size`.
fn ellipsize(text: &str, width: f32, font_size: f32, window: &Window, cx: &App) -> SharedString {
    let line: String = text.chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
    let style = window.text_style();
    let mut runs = vec![style.to_run(line.len())];
    cx.text_system()
        .line_wrapper(style.font(), px(font_size))
        .truncate_line(line.into(), px(width), "…", &mut runs)
}

/// A clickable element that does not also start a window drag.
fn button(id: &'static str) -> Stateful<Div> {
    div()
        .id(id)
        .cursor_pointer()
        .on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _, cx| cx.stop_propagation())
}

/// Rounds the corners of an island shape that are away from the screen edge.
fn free_corners(shape: Div, edge: Edge, radius: f32) -> Div {
    let radius = px(radius);
    match edge {
        Edge::Top => shape.rounded_bl(radius).rounded_br(radius),
        Edge::Bottom => shape.rounded_tl(radius).rounded_tr(radius),
        Edge::Left => shape.rounded_tr(radius).rounded_br(radius),
        Edge::Right => shape.rounded_tl(radius).rounded_bl(radius),
    }
}

/// `from` shaded toward `to` by `share` (0…1), per colour channel.
fn mix(from: u32, to: u32, share: f32) -> u32 {
    let share = share.clamp(0.0, 1.0);
    let channel = |shift: u32| {
        let (a, b) = ((from >> shift & 0xff) as f32, (to >> shift & 0xff) as f32);
        ((a + (b - a) * share).round() as u32) << shift
    };
    channel(16) | channel(8) | channel(0)
}

impl Hud {
    /// The strip with the record button. In the island the button is where the
    /// pill is: in the middle on the top and bottom edges, at the edge's end on the sides.
    fn bar(&self, edge: Option<Edge>, window: &mut Window, cx: &mut Context<Self>) -> Div {
        let recording = matches!(self.snapshot.phase, Phase::Recording { .. });
        let busy = matches!(self.snapshot.phase, Phase::Starting | Phase::Saving);
        let lit = if recording { meter_bars(self.snapshot.level) } else { 0 };
        let device_width = match edge {
            None => DEVICE_WIDTH,
            Some(edge) if edge.is_horizontal() => HALF_DEVICE_WIDTH,
            Some(_) => SIDE_DEVICE_WIDTH,
        };
        let device_label = ellipsize(&self.device_label(), device_width - 16.0, 12.0, window, cx);

        let mic = button("mic")
            .flex()
            .flex_none()
            .items_center()
            .justify_center()
            .h_full()
            .w(px(if edge.is_some() { ISLAND_MIC_WIDTH } else { MIC_SIZE }))
            .when(busy, |mic| mic.opacity(0.5))
            .hover(|style| style.opacity(0.85))
            .child(
                div()
                    .flex()
                    .flex_none()
                    .items_center()
                    .justify_center()
                    .size(px(MIC_SIZE))
                    .rounded_full()
                    .bg(rgb(if recording { RED } else { 0x48484a }))
                    .child(
                        // A square while recording (stop), a dot otherwise (record).
                        div()
                            .size(px(10.0))
                            .bg(rgb(if recording { 0xffffff } else { RED }))
                            .when(recording, |mark| mark.rounded(px(2.0)))
                            .when(!recording, |mark| mark.rounded_full()),
                    ),
            )
            .on_click(cx.listener(|hud, _: &ClickEvent, _, cx| hud.toggle(cx)));

        let timer = div()
            .flex_none()
            .w(px(TIMER_WIDTH))
            .font_family("Menlo")
            .text_size(px(13.0))
            .text_color(rgb(if recording { TEXT } else { DIM }))
            .child(clock(if recording { self.snapshot.elapsed } else { Duration::ZERO }));

        let meter = div().flex().flex_none().items_center().gap(px(2.0)).children((0..METER_BARS).map(|index| {
            div()
                .w(px(3.0))
                .h(px(6.0 + index as f32))
                .rounded(px(1.0))
                .bg(if index < lit { rgb(GREEN) } else { rgb(0x48484a) })
        }));

        let device = button("device")
            .flex_none()
            .w(px(device_width))
            .overflow_hidden()
            .whitespace_nowrap()
            .px_2()
            .py_1()
            .rounded_md()
            .text_size(px(12.0))
            .text_color(rgb(DIM))
            .hover(|style| style.bg(rgba(HOVER)))
            .child(device_label)
            .on_click(cx.listener(|hud, _: &ClickEvent, _, cx| hud.next_device(cx)));

        let small = |id: &'static str, mark: &'static str| {
            button(id)
                .flex()
                .flex_none()
                .items_center()
                .justify_center()
                .size(px(SMALL_BUTTON))
                .rounded_full()
                .text_color(rgb(DIM))
                .hover(|style| style.bg(rgba(HOVER)))
                .child(mark)
        };
        let close = small("close", "×").on_click(cx.listener(|hud, _: &ClickEvent, _, cx| hud.quit(cx)));
        // Back to the pill on the screen edge.
        let collapse =
            small("collapse", "↕").on_click(cx.listener(|hud, _: &ClickEvent, _, cx| hud.collapse_island(cx)));

        let bar = div().flex().flex_none().items_center().gap(px(BAR_GAP)).h(px(BAR_HEIGHT)).px_2().bg(rgb(BAR));
        let half = || div().flex().flex_none().items_center().gap(px(BAR_GAP)).w(px(BAR_HALF));
        match edge {
            // The bar closes the panel's rounded lower side.
            None => bar
                .rounded_bl(px(11.0))
                .rounded_br(px(11.0))
                .child(mic)
                .child(timer)
                .child(meter)
                .child(device)
                .child(close),
            Some(Edge::Top | Edge::Bottom) => bar
                .child(half().child(timer).child(meter))
                .child(mic)
                .child(half().justify_end().child(device).child(collapse).child(close)),
            Some(Edge::Left) => bar
                .rounded_br(px(13.0))
                .child(mic)
                .child(timer)
                .child(meter)
                .child(device)
                .child(collapse)
                .child(close),
            Some(Edge::Right) => bar
                .rounded_bl(px(13.0))
                .child(timer)
                .child(meter)
                .child(device)
                .child(collapse)
                .child(close)
                .child(mic),
        }
    }

    /// The whole panel: the feed or the open note, the status line and the bar.
    /// On the top edge the bar comes first, so the record button stays where the pill was.
    fn panel(&mut self, window: &mut Window, cx: &mut Context<Self>) -> Div {
        let edge = self.island.as_ref().map(Island::edge);
        let (status, status_color) = self.status();
        let status = ellipsize(&status, TEXT_WIDTH, 11.0, window, cx);

        let content = match &self.open {
            Some(detail) => self.note_view(detail, cx),
            None if self.notes.is_empty() => div()
                .flex_1()
                .px_3()
                .pt_2()
                .text_size(px(12.0))
                .text_color(rgb(DIM))
                .child("Заметок пока нет."),
            // Only the rows in view are built, however large the library.
            None => div().flex().flex_col().flex_1().min_h(px(0.0)).pt_1().text_size(px(12.0)).child(
                uniform_list(
                    "feed",
                    self.notes.len(),
                    cx.processor(|hud, range: Range<usize>, window, cx| hud.feed_rows(range, window, cx)),
                )
                .flex_1(),
            ),
        };
        let status = div()
            .flex_none()
            .w(px(WINDOW_WIDTH - 2.0))
            .px_3()
            .py_1()
            .overflow_hidden()
            .whitespace_nowrap()
            .text_size(px(11.0))
            .text_color(rgb(status_color))
            .child(status);
        let bar = self.bar(edge, window, cx);

        let column = div().size_full().flex().flex_col();
        if edge == Some(Edge::Top) {
            column.child(bar).child(status).child(content)
        } else {
            column.child(content).child(status).child(bar)
        }
    }

    /// The collapsed island: Studio's microphone toggle cut to the pill's
    /// shape. Black at rest, red while recording and brighter with sound, the
    /// sound running from the microphone to both ends as bars. Clicks and
    /// hover are the island's, not this element's.
    fn pill(&self, edge: Edge, radius: f32) -> Div {
        let recording = matches!(self.snapshot.phase, Phase::Recording { .. });
        let surface = match self.snapshot.phase {
            Phase::Recording { .. } => rgb(mix(PILL_RED, CINNABAR, self.heard[0])),
            Phase::Starting | Phase::Saving => rgb(0x1f1f1f),
            Phase::Idle => rgba(0x000000eb),
        };
        let vertical = !edge.is_horizontal();
        let bar = |heard: f32| {
            let (thin, long) = (px(2.0), px(2.0 + 10.0 * heard));
            let mark = div().flex_none().rounded(px(1.0)).bg(rgba(0xffffffe6));
            if vertical {
                mark.w(long).h(thin)
            } else {
                mark.w(thin).h(long)
            }
        };
        let microphone =
            div().flex_none().w(px(5.0)).h(px(9.0)).rounded_full().bg(rgba(if recording { 0xfffffff2 } else { 0xffffff80 }));

        let mut pill = free_corners(div().absolute().top_0().left_0().size_full(), edge, radius)
            .flex()
            .items_center()
            .justify_center()
            .gap(px(2.0))
            .bg(surface);
        if vertical {
            pill = pill.flex_col();
        }
        if recording {
            pill = pill.children(self.heard.iter().rev().map(|heard| bar(*heard)));
        }
        pill = pill.child(microphone);
        if recording {
            pill = pill.children(self.heard.iter().map(|heard| bar(*heard)));
        }
        pill
    }
}

impl Render for Hud {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let root = div()
            .size_full()
            .text_color(rgb(TEXT))
            .track_focus(&self.focus)
            .on_action(cx.listener(|hud, _: &ToggleRecording, _, cx| hud.toggle(cx)))
            .on_action(cx.listener(|hud, _: &CloseNote, window, cx| hud.close_note(window, cx)))
            .on_action(cx.listener(|hud, _: &Quit, _, cx| hud.quit(cx)))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|hud, _: &MouseDownEvent, window, _| hud.background_press(window)),
            );

        let Some(island) = &self.island else {
            return root
                .rounded(px(12.0))
                .overflow_hidden()
                .bg(rgb(PANEL))
                .border_1()
                .border_color(rgba(BORDER))
                .child(self.panel(window, cx));
        };

        let edge = island.edge();
        let size = window.bounds().size;
        let view = island.view(
            Instant::now(),
            &self.bounds,
            (f32::from(size.width) as f64, f32::from(size.height) as f64),
        );
        if view.morphing {
            window.request_animation_frame();
        }
        let (x, y, width, height) = view.frame;
        let radius = view.radius as f32;
        let shown = view.fraction as f32;
        // The box that grows from the pill to the panel; the window around it is clear.
        let mut frame = free_corners(div(), edge, radius)
            .absolute()
            .left(px(x as f32))
            .top(px(y as f32))
            .w(px(width as f32))
            .h(px(height as f32))
            .overflow_hidden()
            .bg(rgb(PANEL))
            .border_1()
            .border_color(rgba(BORDER));
        if shown > 0.0 {
            // The panel keeps its size and place; the box uncovers it. Inside the border.
            let (panel_width, panel_height) = self.panel_size();
            frame = frame.child(
                div()
                    .absolute()
                    .left(px(view.content.0 as f32))
                    .top(px(view.content.1 as f32))
                    .w(px(panel_width - 2.0))
                    .h(px(panel_height - 2.0))
                    .opacity(shown)
                    .child(self.panel(window, cx)),
            );
        }
        if shown < 1.0 {
            frame = frame.child(self.pill(edge, radius - 1.0).opacity(1.0 - shown));
        }
        root.relative()
            .capture_any_mouse_down(cx.listener(|hud, event: &MouseDownEvent, window, cx| {
                hud.island_mouse_down(event, window, cx)
            }))
            .child(frame)
    }
}

/// The pill's first frame in GPUI's terms, so the window opens about where it
/// belongs (the island then places it exactly).
fn launch_bounds(options: &Options, cx: &App) -> Option<Bounds<gpui::Pixels>> {
    if !options.island {
        return None;
    }
    let screen = native::main_screen_bounds()?;
    let top = native::primary_screen_height()?;
    let Effect::Frame { rect, .. } = island_at_launch(options.edge).rest(&screen, false) else { return None };
    let origin = cx.primary_display().map(|display| display.bounds().origin).unwrap_or_default();
    Some(Bounds::new(
        point(origin.x + px(rect.x as f32), origin.y + px((top - rect.max_y()) as f32)),
        size(px(rect.w as f32), px(rect.h as f32)),
    ))
}

fn main() {
    let options = match Options::parse(std::env::args().skip(1)) {
        Ok(options) => options,
        Err(message) if message.is_empty() => {
            println!("{USAGE}");
            return;
        }
        Err(message) => {
            eprintln!("wimm-hud: {message}\n\n{USAGE}");
            std::process::exit(2);
        }
    };
    if let Err(error) = ctrlc::set_handler(|| TERMINATE.store(true, Ordering::SeqCst)) {
        eprintln!("[wimm-hud] no signal handler, a kill will not save a running recording: {error}");
    }
    let mut options = Some(options);
    Application::new().run(move |cx: &mut App| {
        cx.bind_keys([
            KeyBinding::new("space", ToggleRecording, None),
            KeyBinding::new("escape", CloseNote, None),
            KeyBinding::new("cmd-q", Quit, None),
            KeyBinding::new("cmd-w", Quit, None),
            #[cfg(not(target_os = "macos"))]
            KeyBinding::new("ctrl-q", Quit, None),
            #[cfg(not(target_os = "macos"))]
            KeyBinding::new("ctrl-w", Quit, None),
        ]);

        let launch = options.take().expect("the application starts once");
        let island = launch.island;
        let window_size = size(px(WINDOW_WIDTH), px(WINDOW_HEIGHT));
        // The pill's place; a free panel goes top right of the main screen,
        // clear of the menu bar, or centered if the screen is unknown.
        let bounds = match (launch_bounds(&launch, cx), cx.primary_display()) {
            (Some(bounds), _) => bounds,
            (None, Some(display)) => {
                let screen = display.bounds();
                Bounds::new(
                    point(
                        screen.origin.x + screen.size.width - window_size.width - px(24.0),
                        screen.origin.y + px(48.0),
                    ),
                    window_size,
                )
            }
            (None, None) => Bounds::centered(None, window_size, cx),
        };
        let window_options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            titlebar: None,
            kind: WindowKind::PopUp,
            is_movable: true,
            is_resizable: false,
            is_minimizable: false,
            window_background: WindowBackgroundAppearance::Transparent,
            ..Default::default()
        };
        cx.open_window(window_options, move |window, cx| cx.new(|cx| Hud::new(launch, window, cx)))
            .expect("opening the HUD window");
        // The HUD is the whole app: closing its window ends it.
        cx.on_window_closed(|cx| cx.quit()).detach();
        // The pill sits beside other work and does not take the keyboard from it.
        if !island {
            cx.activate(true);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clock_formats() {
        assert_eq!(clock(Duration::from_secs(0)), "0:00");
        assert_eq!(clock(Duration::from_secs(75)), "1:15");
        assert_eq!(clock(Duration::from_secs(3_725)), "1:02:05");
    }

    #[test]
    fn parses_arguments() {
        let args = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>().into_iter();
        let defaults = Options::parse(args(&[])).ok().unwrap();
        assert!(!defaults.record_at_launch && defaults.island && defaults.edge.is_none() && defaults.format.is_none());
        let placed = Options::parse(args(&["--edge", "left", "--no-island", "--format", "opus"])).ok().unwrap();
        assert!(!placed.island && placed.edge == Some(Edge::Left) && placed.format == Some(RecordFormat::Opus));
        assert!(Options::parse(args(&["--edge", "middle"])).err().unwrap().contains("middle"));
        assert!(Options::parse(args(&["--format", "mp3"])).err().unwrap().contains("mp3"));
        assert!(Options::parse(args(&["--format"])).err().unwrap().contains("needs aac or opus"));
        let options = Options::parse(args(&["--record", "--library", "/tmp/wimm-x"])).ok().unwrap();
        assert!(options.record_at_launch);
        assert!(options.store.base_dir().ends_with("wimm-x"));
        assert_eq!(Options::parse(args(&["--help"])).err().unwrap(), "");
        assert!(Options::parse(args(&["--library"])).err().unwrap().contains("needs a directory"));
        assert!(Options::parse(args(&["--bogus"])).err().unwrap().contains("--bogus"));
    }

    fn notes_of(files: &[(&str, &str)]) -> Vec<Arc<Note>> {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::at(dir.path());
        store.ensure_dirs().unwrap();
        for (name, body) in files {
            std::fs::write(store.recordings_dir().join(name), body).unwrap();
        }
        wimm_core::Library::new(store).refresh().unwrap().to_vec()
    }

    #[test]
    fn an_open_note_shows_every_text_under_its_label() {
        let notes = notes_of(&[
            ("Wimm_2026-11-03_10-00-00_CCCCCCCC.md", "# План\n\nПозвонить Ивану  \n"),
            ("Wimm_2026-11-02_10-00-00_BBBBBBBB.aac", "audio"),
            (
                "Wimm_2026-11-02_10-00-00_BBBBBBBB.meta.json",
                r#"{"noteCard":{"summary":"Про молоко"},"transcription":{"transcript":"Купить молоко",
                    "localTranscript":"купить молоко","speechStatus":"speech","audioDurationSec":75}}"#,
            ),
            ("Wimm_2026-11-01_10-00-00_AAAAAAAA.aac", "audio"),
            ("Wimm_2026-10-31_10-00-00_99999999.aac", "audio"),
            (
                "Wimm_2026-10-31_10-00-00_99999999.meta.json",
                r#"{"transcription":{"speechStatus":"no_speech"}}"#,
            ),
        ]);

        let text = sections(&notes[0]);
        assert_eq!(text.len(), 1);
        assert_eq!(text[0].label, None);
        assert_eq!(text[0].lines, ["# План", "", "Позвонить Ивану"]);

        let audio = Detail::of(&notes[1]);
        assert_eq!(audio.heading, "02.11.2026 10:00 · звук · 1:15");
        let labels: Vec<_> = audio.sections.iter().map(|section| section.label.unwrap()).collect();
        assert_eq!(labels, ["Резюме (написано моделью)", "Расшифровка", "Услышано при записи"]);
        assert_eq!(audio.sections[1].lines, ["Купить молоко"]);

        let untranscribed = sections(&notes[2]);
        assert!(untranscribed[0].remark);
        assert_eq!(untranscribed[0].lines, ["Расшифровки пока нет."]);
        assert_eq!(sections(&notes[3])[0].lines, ["Речи в записи нет."]);
    }

    #[test]
    fn a_long_note_is_cut_and_says_so() {
        let body = "я".repeat(recall::MAX_NOTE_CHARS + 5);
        let notes = notes_of(&[("Wimm_2026-11-01_10-00-00_AAAAAAAA.txt", &body)]);
        let shown = sections(&notes[0]);
        assert_eq!(shown[0].lines[0].chars().count(), recall::MAX_NOTE_CHARS);
        assert!(shown[1].remark && shown[1].lines[0].contains("20005"));
    }

    #[test]
    fn tail_keeps_the_end() {
        assert_eq!(tail("раз два", 10), "раз два");
        assert_eq!(tail("раз\nдва три", 7), "…ва три");
    }

    #[test]
    fn colours_mix_per_channel() {
        assert_eq!(mix(PILL_RED, CINNABAR, 0.0), PILL_RED);
        assert_eq!(mix(PILL_RED, CINNABAR, 2.0), CINNABAR);
        assert_eq!(mix(0x000000, 0xff8040, 0.5), 0x804020);
    }

    #[test]
    fn the_bar_fits_the_panel_on_every_edge() {
        let free = MIC_SIZE + TIMER_WIDTH + METER_WIDTH + DEVICE_WIDTH + SMALL_BUTTON + 4.0 * BAR_GAP;
        let side = ISLAND_MIC_WIDTH + TIMER_WIDTH + METER_WIDTH + SIDE_DEVICE_WIDTH + 2.0 * SMALL_BUTTON + 5.0 * BAR_GAP;
        assert_eq!((free, side), (BAR_INNER, BAR_INNER));
        assert_eq!(2.0 * BAR_HALF + ISLAND_MIC_WIDTH + 2.0 * BAR_GAP, BAR_INNER);
        assert!(TIMER_WIDTH + BAR_GAP + METER_WIDTH <= BAR_HALF && HALF_DEVICE_WIDTH > 80.0);
    }

    #[test]
    fn meter_is_clamped() {
        assert_eq!(meter_bars(-1.0), 0);
        assert_eq!(meter_bars(0.5), 7);
        assert_eq!(meter_bars(3.0), METER_BARS);
    }
}
