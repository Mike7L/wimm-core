//! The island: the HUD as a small pill attached to a screen edge, the way
//! Studio does it (`HUDIsland.swift`, `ResponsiveHUDPanel.swift`).
//!
//! * The pill sits flush with one edge of the screen's visible frame and keeps
//!   its place along that edge as a 0…1 fraction, so collapsing and expanding
//!   never move its anchor.
//! * Hovering opens the panel, leaving closes it again unless a click pinned it.
//! * A click on the pill toggles recording; a right click opens it pinned.
//! * A drag moves the pill or the panel; on release it attaches to the nearest edge.
//!
//! This file is the frame math and the state machine, free of AppKit: the HUD
//! feeds it the pointer and applies the `Effect`s it asks for.

use std::time::{Duration, Instant};

/// Screen edge the island is attached to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edge {
    Top,
    Bottom,
    Left,
    Right,
}

impl Edge {
    pub fn is_horizontal(self) -> bool {
        matches!(self, Edge::Top | Edge::Bottom)
    }

    pub fn name(self) -> &'static str {
        match self {
            Edge::Top => "top",
            Edge::Bottom => "bottom",
            Edge::Left => "left",
            Edge::Right => "right",
        }
    }

    pub fn parse(name: &str) -> Option<Edge> {
        [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right].into_iter().find(|edge| edge.name() == name)
    }
}

/// A rectangle in AppKit screen coordinates: points, y grows upward.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    pub fn max_x(&self) -> f64 {
        self.x + self.w
    }

    pub fn max_y(&self) -> f64 {
        self.y + self.h
    }

    pub fn contains(&self, (x, y): (f64, f64)) -> bool {
        x >= self.x && x < self.max_x() && y >= self.y && y < self.max_y()
    }

    fn union(&self, other: &Rect) -> Rect {
        let (x, y) = (self.x.min(other.x), self.y.min(other.y));
        Rect { x, y, w: self.max_x().max(other.max_x()) - x, h: self.max_y().max(other.max_y()) - y }
    }

    fn same_size(&self, (w, h): (f64, f64)) -> bool {
        (self.w - w).abs() < 1.0 && (self.h - h).abs() < 1.0
    }
}

pub const THICKNESS: f64 = 18.0;
pub const LENGTH: f64 = 56.0;
/// The pill is a little see-through until it opens.
pub const COLLAPSED_ALPHA: f64 = 0.8;
const COLLAPSED_RADIUS: f64 = THICKNESS / 2.0;
const EXPANDED_RADIUS: f64 = 14.0;

const HOVER_EXPAND_DELAY: Duration = Duration::from_millis(120);
const HOVER_COLLAPSE_DELAY: Duration = Duration::from_millis(180);
const EXPAND_SECONDS: f64 = 0.20;
const COLLAPSE_SECONDS: f64 = 0.16;
/// The window takes its final frame this long after the animation's nominal end.
const EXPAND_SETTLE: f64 = 0.05;
const COLLAPSE_SETTLE: f64 = 0.03;
/// A press that moves less than this is a click.
const DRAG_THRESHOLD: f64 = 4.0;

pub fn collapsed_size(edge: Edge) -> (f64, f64) {
    if edge.is_horizontal() {
        (LENGTH, THICKNESS)
    } else {
        (THICKNESS, LENGTH)
    }
}

/// The edge of `bounds` the frame is closest to.
pub fn nearest_edge(frame: &Rect, bounds: &Rect) -> Edge {
    let distances = [
        (Edge::Top, (bounds.max_y() - frame.max_y()).abs()),
        (Edge::Bottom, (frame.y - bounds.y).abs()),
        (Edge::Left, (frame.x - bounds.x).abs()),
        (Edge::Right, (bounds.max_x() - frame.max_x()).abs()),
    ];
    let mut nearest = distances[0];
    for candidate in distances {
        if candidate.1 < nearest.1 {
            nearest = candidate;
        }
    }
    nearest.0
}

/// Where the frame's center sits along `edge`, 0…1.
pub fn along_of(frame: &Rect, edge: Edge, bounds: &Rect) -> f64 {
    let (center, low, span) = if edge.is_horizontal() {
        (frame.x + frame.w / 2.0, bounds.x, bounds.w)
    } else {
        (frame.y + frame.h / 2.0, bounds.y, bounds.h)
    };
    if span <= 0.0 {
        return 0.5;
    }
    ((center - low) / span).clamp(0.0, 1.0)
}

/// A frame of `size` flush with `edge`, centered on `along`, kept inside `bounds`.
pub fn frame_at(edge: Edge, along: f64, size: (f64, f64), bounds: &Rect) -> Rect {
    let (w, h) = (size.0.min(bounds.w), size.1.min(bounds.h));
    let (x, y) = if edge.is_horizontal() {
        (bounds.x + along * bounds.w - w / 2.0, if edge == Edge::Top { bounds.max_y() - h } else { bounds.y })
    } else {
        (if edge == Edge::Left { bounds.x } else { bounds.max_x() - w }, bounds.y + along * bounds.h - h / 2.0)
    };
    Rect { x: x.max(bounds.x).min(bounds.max_x() - w), y: y.max(bounds.y).min(bounds.max_y() - h), w, h }
}

/// What the HUD reads off the screen on each step.
#[derive(Debug, Clone, Copy)]
pub struct Pointer {
    pub now: Instant,
    /// Mouse location on the screen.
    pub mouse: (f64, f64),
    /// Pressed mouse buttons, bit 0 is the left one.
    pub buttons: u64,
    /// The window's frame right now.
    pub frame: Rect,
    /// The visible frame of the window's screen.
    pub bounds: Rect,
}

/// What the island asks the HUD to do.
#[derive(Debug, Clone, PartialEq)]
pub enum Effect {
    /// Put the window here. `shadow` is off while the panel morphs inside a
    /// larger, mostly transparent window; `animated` slides it into place.
    Frame { rect: Rect, alpha: f64, shadow: bool, animated: bool },
    /// Move the window's bottom-left corner here (a drag in progress).
    Origin { x: f64, y: f64 },
    /// The pill was clicked.
    ToggleRecording,
    /// The edge or the place along it changed.
    Persist,
}

/// A change of shape in flight, as a 0 (pill) … 1 (panel) fraction.
#[derive(Debug, Clone, Copy)]
struct Morph {
    from: f64,
    to: f64,
    start: Instant,
}

impl Morph {
    fn expanding(&self) -> bool {
        self.to > 0.5
    }

    fn value(&self, now: Instant) -> f64 {
        let seconds = now.saturating_duration_since(self.start).as_secs_f64();
        let progress = if self.expanding() { spring(seconds / EXPAND_SECONDS) } else { ease_out(seconds / COLLAPSE_SECONDS) };
        self.from + (self.to - self.from) * progress
    }

    fn done(&self, now: Instant) -> bool {
        let length = if self.expanding() { EXPAND_SECONDS + EXPAND_SETTLE } else { COLLAPSE_SECONDS + COLLAPSE_SETTLE };
        now.saturating_duration_since(self.start).as_secs_f64() >= length
    }
}

/// A spring with a slight bounce (damping ratio 0.88) whose period is one unit of `x`.
fn spring(x: f64) -> f64 {
    const DAMPING: f64 = 0.88;
    let omega = std::f64::consts::TAU;
    let damped = omega * (1.0 - DAMPING * DAMPING).sqrt();
    let x = x.max(0.0);
    1.0 - (-DAMPING * omega * x).exp() * ((damped * x).cos() + DAMPING * omega / damped * (damped * x).sin())
}

fn ease_out(x: f64) -> f64 {
    let x = x.clamp(0.0, 1.0);
    1.0 - (1.0 - x) * (1.0 - x)
}

/// A left press on the pill or on the panel's background.
#[derive(Debug, Clone, Copy)]
struct Press {
    mouse: (f64, f64),
    /// The window's origin when the button went down.
    origin: (f64, f64),
    on_pill: bool,
    dragging: bool,
}

/// Where to draw inside the window, from its top-left corner, y downward.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct View {
    /// 0 is the pill, 1 the panel.
    pub fraction: f64,
    pub morphing: bool,
    /// The visible box: x, y, width, height.
    pub frame: (f64, f64, f64, f64),
    /// The panel's own origin inside the box; the panel keeps its full size
    /// and stays against the screen edge while the box grows over it.
    pub content: (f64, f64),
    /// Corner radius of the box's free corners.
    pub radius: f64,
}

pub struct Island {
    edge: Edge,
    along: f64,
    expanded_size: (f64, f64),
    expanded: bool,
    /// A click keeps the panel open after the pointer leaves.
    pinned: bool,
    morph: Option<Morph>,
    hovered: bool,
    expand_at: Option<Instant>,
    collapse_at: Option<Instant>,
    press: Option<Press>,
}

impl Island {
    pub fn new(edge: Edge, along: f64, expanded_size: (f64, f64)) -> Island {
        Island {
            edge,
            along: if along.is_finite() { along.clamp(0.0, 1.0) } else { 0.5 },
            expanded_size,
            expanded: false,
            pinned: false,
            morph: None,
            hovered: false,
            expand_at: None,
            collapse_at: None,
            press: None,
        }
    }

    pub fn edge(&self) -> Edge {
        self.edge
    }

    pub fn along(&self) -> f64 {
        self.along
    }

    #[cfg(test)]
    pub fn is_expanded(&self) -> bool {
        self.expanded
    }

    /// Only the pill is on screen.
    pub fn shows_pill(&self) -> bool {
        !self.expanded && self.morph.is_none()
    }

    /// Something moves: the HUD should step often.
    pub fn is_busy(&self) -> bool {
        self.morph.is_some() || self.press.is_some()
    }

    /// The collapsed frame, the expanded one, and the window that holds both during a morph.
    fn frames(&self, bounds: &Rect) -> (Rect, Rect, Rect) {
        let collapsed = frame_at(self.edge, self.along, collapsed_size(self.edge), bounds);
        let expanded = frame_at(self.edge, self.along, self.expanded_size, bounds);
        (collapsed, expanded, expanded.union(&collapsed))
    }

    /// Where the window belongs once nothing moves.
    pub fn rest(&self, bounds: &Rect, animated: bool) -> Effect {
        let (collapsed, expanded, _) = self.frames(bounds);
        if self.expanded {
            Effect::Frame { rect: expanded, alpha: 1.0, shadow: true, animated }
        } else {
            Effect::Frame { rect: collapsed, alpha: COLLAPSED_ALPHA, shadow: true, animated }
        }
    }

    fn fraction(&self, now: Instant) -> f64 {
        match &self.morph {
            Some(morph) => morph.value(now),
            None if self.expanded => 1.0,
            None => 0.0,
        }
    }

    fn set_expanded(&mut self, expanded: bool, pointer: &Pointer, out: &mut Vec<Effect>) {
        if self.expanded == expanded {
            return;
        }
        let from = self.fraction(pointer.now);
        self.expanded = expanded;
        self.expand_at = None;
        self.collapse_at = None;
        self.press = None;
        self.morph = Some(Morph { from, to: if expanded { 1.0 } else { 0.0 }, start: pointer.now });
        let container = self.frames(&pointer.bounds).2;
        if pointer.frame != container {
            out.push(Effect::Frame { rect: container, alpha: 1.0, shadow: false, animated: false });
        }
    }

    /// The collapse control in the panel (or anything else that flips the island).
    pub fn toggle(&mut self, pointer: &Pointer, out: &mut Vec<Effect>) {
        self.set_expanded(!self.expanded, pointer, out);
    }

    /// The panel changed its size (a note opened or closed).
    pub fn set_expanded_size(&mut self, size: (f64, f64), bounds: &Rect, out: &mut Vec<Effect>) {
        if self.expanded_size == size {
            return;
        }
        self.expanded_size = size;
        if self.expanded && self.morph.is_none() {
            out.push(self.rest(bounds, false));
        }
    }

    /// Any mouse button went down inside the window. `in_bar` is the strip
    /// with the record button: a click there does not pin the panel open.
    pub fn mouse_down(&mut self, right: bool, in_bar: bool, pointer: &Pointer, out: &mut Vec<Effect>) {
        self.expand_at = None;
        if right && self.shows_pill() {
            self.pinned = true;
            self.set_expanded(true, pointer, out);
        } else if self.expanded && (right || !in_bar) {
            self.pinned = true;
        }
    }

    /// The left button went down on the pill or on the panel's background:
    /// the start of a click or of a drag.
    pub fn press(&mut self, pointer: &Pointer) {
        if self.morph.is_none() {
            self.press = Some(Press {
                mouse: pointer.mouse,
                origin: (pointer.frame.x, pointer.frame.y),
                on_pill: self.shows_pill(),
                dragging: false,
            });
        }
    }

    /// One step: follows a drag, opens and closes on hover, finishes a morph.
    pub fn step(&mut self, pointer: &Pointer, out: &mut Vec<Effect>) {
        self.step_press(pointer, out);
        self.step_hover(pointer, out);
        if self.morph.is_some_and(|morph| morph.done(pointer.now)) {
            self.morph = None;
            out.push(self.rest(&pointer.bounds, false));
        }
    }

    fn step_press(&mut self, pointer: &Pointer, out: &mut Vec<Effect>) {
        let Some(press) = &mut self.press else { return };
        if pointer.buttons & 1 != 0 {
            let (dx, dy) = (pointer.mouse.0 - press.mouse.0, pointer.mouse.1 - press.mouse.1);
            if press.dragging || dx.hypot(dy) > DRAG_THRESHOLD {
                press.dragging = true;
                out.push(Effect::Origin { x: press.origin.0 + dx, y: press.origin.1 + dy });
            }
            return;
        }
        let press = *press;
        self.press = None;
        if press.dragging {
            // Attach to the nearest edge, keep the position along it.
            self.edge = nearest_edge(&pointer.frame, &pointer.bounds);
            self.along = along_of(&pointer.frame, self.edge, &pointer.bounds);
            out.push(self.rest(&pointer.bounds, true));
            out.push(Effect::Persist);
        } else if press.on_pill && self.shows_pill() {
            out.push(Effect::ToggleRecording);
        }
    }

    fn step_hover(&mut self, pointer: &Pointer, out: &mut Vec<Effect>) {
        let now = pointer.now;
        let inside = pointer.frame.contains(pointer.mouse);
        if inside != self.hovered {
            self.hovered = inside;
            if inside {
                self.collapse_at = None;
                if !self.expanded && self.morph.is_some() {
                    // Came back while it was closing: open again at once.
                    self.pinned = false;
                    self.set_expanded(true, pointer, out);
                } else if self.shows_pill() && pointer.buttons == 0 {
                    self.expand_at = Some(now + HOVER_EXPAND_DELAY);
                }
            } else {
                self.expand_at = None;
                if self.expanded && !self.pinned {
                    self.collapse_at = Some(now + HOVER_COLLAPSE_DELAY);
                }
            }
        }
        if self.expand_at.is_some_and(|at| now >= at) {
            self.expand_at = None;
            if self.shows_pill() {
                self.pinned = false;
                self.set_expanded(true, pointer, out);
            }
        }
        if self.collapse_at.is_some_and(|at| now >= at) {
            self.collapse_at = None;
            if self.expanded && !self.pinned {
                if pointer.buttons != 0 {
                    // A drag that left the panel: look again once it ends.
                    self.collapse_at = Some(now + HOVER_COLLAPSE_DELAY);
                } else if !inside {
                    self.set_expanded(false, pointer, out);
                }
            }
        }
    }

    /// What to draw in a window of `window` size. The window is either the
    /// frame at rest (the box fills it) or the larger frame of a morph, where
    /// the box grows from the pill's place to the panel's.
    pub fn view(&self, now: Instant, bounds: &Rect, window: (f64, f64)) -> View {
        let fraction = self.fraction(now);
        let t = fraction.clamp(0.0, 1.0);
        let radius = COLLAPSED_RADIUS + (EXPANDED_RADIUS - COLLAPSED_RADIUS) * t;
        let (collapsed, expanded, container) = self.frames(bounds);
        let morphing = self.morph.is_some();
        if !container.same_size(window) {
            return View { fraction: t, morphing, frame: (0.0, 0.0, window.0, window.1), content: (0.0, 0.0), radius };
        }
        let lerp = |from: f64, to: f64| from + (to - from) * fraction;
        let (w, h) = (lerp(collapsed.w, expanded.w), lerp(collapsed.h, expanded.h));
        let x = lerp(collapsed.x - container.x, expanded.x - container.x);
        let y = lerp(container.max_y() - collapsed.max_y(), container.max_y() - expanded.max_y());
        let content = match self.edge {
            Edge::Top => ((w - expanded.w) / 2.0, 0.0),
            Edge::Bottom => ((w - expanded.w) / 2.0, h - expanded.h),
            Edge::Left => (0.0, (h - expanded.h) / 2.0),
            Edge::Right => (w - expanded.w, (h - expanded.h) / 2.0),
        };
        View { fraction: t, morphing, frame: (x, y, w, h), content, radius }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SCREEN: Rect = Rect { x: 0.0, y: 60.0, w: 1440.0, h: 800.0 };
    const PANEL: (f64, f64) = (440.0, 236.0);

    struct Desk {
        island: Island,
        start: Instant,
        at: Duration,
        mouse: (f64, f64),
        buttons: u64,
        frame: Rect,
        recorded: u32,
        persisted: u32,
    }

    impl Desk {
        fn new(edge: Edge, along: f64) -> Desk {
            let island = Island::new(edge, along, PANEL);
            let Effect::Frame { rect, .. } = island.rest(&SCREEN, false) else { unreachable!() };
            Desk {
                island,
                start: Instant::now(),
                at: Duration::ZERO,
                mouse: (700.0, 400.0),
                buttons: 0,
                frame: rect,
                recorded: 0,
                persisted: 0,
            }
        }

        fn pointer(&self) -> Pointer {
            Pointer { now: self.start + self.at, mouse: self.mouse, buttons: self.buttons, frame: self.frame, bounds: SCREEN }
        }

        fn apply(&mut self, effects: Vec<Effect>) {
            for effect in effects {
                match effect {
                    Effect::Frame { rect, .. } => self.frame = rect,
                    Effect::Origin { x, y } => (self.frame.x, self.frame.y) = (x, y),
                    Effect::ToggleRecording => self.recorded += 1,
                    Effect::Persist => self.persisted += 1,
                }
            }
        }

        /// Steps every 10 ms for `ms`.
        fn run(&mut self, ms: u64) {
            for _ in 0..ms / 10 {
                self.at += Duration::from_millis(10);
                let mut out = Vec::new();
                self.island.step(&self.pointer(), &mut out);
                self.apply(out);
            }
        }

        fn down(&mut self, right: bool, in_bar: bool, background: bool) {
            let mut out = Vec::new();
            self.island.mouse_down(right, in_bar, &self.pointer(), &mut out);
            if !right {
                self.buttons = 1;
                if background {
                    self.island.press(&self.pointer());
                }
            }
            self.apply(out);
        }

        fn over_pill(&mut self) {
            self.mouse = (self.frame.x + self.frame.w / 2.0, self.frame.y + self.frame.h / 2.0);
        }
    }

    #[test]
    fn the_pill_is_flush_with_its_edge() {
        assert_eq!(
            frame_at(Edge::Top, 0.5, collapsed_size(Edge::Top), &SCREEN),
            Rect { x: 692.0, y: 842.0, w: 56.0, h: 18.0 }
        );
        assert_eq!(
            frame_at(Edge::Right, 0.25, collapsed_size(Edge::Right), &SCREEN),
            Rect { x: 1422.0, y: 232.0, w: 18.0, h: 56.0 }
        );
        // Near a corner the frame stays on the screen.
        assert_eq!(frame_at(Edge::Bottom, 0.0, PANEL, &SCREEN), Rect { x: 0.0, y: 60.0, w: 440.0, h: 236.0 });
    }

    #[test]
    fn a_frame_finds_its_edge_and_place() {
        let frame = Rect { x: 30.0, y: 400.0, w: 440.0, h: 236.0 };
        assert_eq!(nearest_edge(&frame, &SCREEN), Edge::Left);
        assert!((along_of(&frame, Edge::Left, &SCREEN) - (518.0 - 60.0) / 800.0).abs() < 1e-9);
        let low = Rect { x: 600.0, y: 70.0, w: 56.0, h: 18.0 };
        assert_eq!(nearest_edge(&low, &SCREEN), Edge::Bottom);
        assert_eq!(Edge::parse("right"), Some(Edge::Right));
        assert_eq!(Edge::parse("middle"), None);
    }

    #[test]
    fn hovering_opens_and_leaving_closes() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        let pill = desk.frame;
        desk.over_pill();
        desk.run(100);
        assert!(desk.island.shows_pill(), "the delay has not passed yet");
        desk.run(50);
        assert!(desk.island.is_expanded());
        // During the morph the window holds both shapes; then it is the panel.
        desk.run(300);
        assert_eq!(desk.frame, frame_at(Edge::Top, 0.5, PANEL, &SCREEN));
        assert!(!desk.island.is_busy());

        desk.mouse = (100.0, 100.0);
        desk.run(150);
        assert!(desk.island.is_expanded(), "closing waits a moment");
        desk.run(300);
        assert!(desk.island.shows_pill());
        assert_eq!(desk.frame, pill, "the anchor did not move");
    }

    #[test]
    fn a_brief_pass_over_the_pill_opens_nothing() {
        let mut desk = Desk::new(Edge::Bottom, 0.3);
        desk.over_pill();
        desk.run(60);
        desk.mouse = (10.0, 500.0);
        desk.run(400);
        assert!(desk.island.shows_pill());
    }

    #[test]
    fn a_click_inside_pins_the_panel_but_not_one_in_the_bar() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        desk.over_pill();
        desk.run(500);
        desk.down(false, true, false);
        desk.buttons = 0;
        desk.mouse = (100.0, 100.0);
        desk.run(500);
        assert!(desk.island.shows_pill(), "a click on the record button does not pin");

        desk.over_pill();
        desk.run(500);
        desk.down(false, false, false);
        desk.buttons = 0;
        desk.mouse = (100.0, 100.0);
        desk.run(800);
        assert!(desk.island.is_expanded(), "pinned");

        let mut out = Vec::new();
        desk.island.toggle(&desk.pointer(), &mut out);
        desk.apply(out);
        desk.run(400);
        assert!(desk.island.shows_pill());
    }

    #[test]
    fn a_click_on_the_pill_toggles_recording() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        desk.over_pill();
        desk.run(50);
        desk.down(false, false, true);
        desk.run(200);
        assert!(desk.island.shows_pill(), "a press cancels the hover");
        desk.buttons = 0;
        desk.run(20);
        assert_eq!(desk.recorded, 1);
        assert!(desk.island.shows_pill());
    }

    #[test]
    fn a_right_click_opens_the_pill_pinned() {
        let mut desk = Desk::new(Edge::Left, 0.5);
        desk.over_pill();
        desk.run(20);
        desk.down(true, false, false);
        desk.run(400);
        desk.mouse = (900.0, 300.0);
        desk.run(800);
        assert!(desk.island.is_expanded());
        assert_eq!(desk.recorded, 0);
    }

    #[test]
    fn a_drag_snaps_to_the_nearest_edge() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        desk.over_pill();
        desk.run(20);
        desk.down(false, false, true);
        // Down the right side of the screen.
        desk.mouse = (1430.0, 300.0);
        desk.run(40);
        assert!(desk.frame.x > 1300.0, "the pill follows the pointer");
        desk.buttons = 0;
        desk.run(20);
        assert_eq!(desk.island.edge(), Edge::Right);
        assert_eq!(desk.recorded, 0, "a drag is not a click");
        assert_eq!(desk.persisted, 1);
        assert_eq!((desk.frame.w, desk.frame.h), (18.0, 56.0));
        assert_eq!(desk.frame.max_x(), SCREEN.max_x());
        assert!((desk.island.along() - (desk.frame.y + 28.0 - 60.0) / 800.0).abs() < 0.02);
    }

    #[test]
    fn coming_back_while_it_closes_reopens_it() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        desk.over_pill();
        desk.run(500);
        let inside = desk.mouse;
        desk.mouse = (100.0, 100.0);
        desk.run(230);
        assert!(!desk.island.is_expanded() && desk.island.is_busy(), "closing");
        desk.mouse = inside;
        desk.run(20);
        assert!(desk.island.is_expanded());
    }

    #[test]
    fn the_box_grows_from_the_pill_to_the_panel() {
        let mut desk = Desk::new(Edge::Top, 0.5);
        let at_rest = desk.island.view(desk.pointer().now, &SCREEN, (56.0, 18.0));
        assert_eq!(at_rest.frame, (0.0, 0.0, 56.0, 18.0));
        assert_eq!((at_rest.fraction, at_rest.radius), (0.0, 9.0));

        desk.over_pill();
        desk.run(130);
        // Just opened: the window is the panel's frame, the box still the pill in its middle.
        let view = desk.island.view(desk.pointer().now, &SCREEN, PANEL);
        assert!(view.morphing);
        assert!((view.frame.0 - 192.0).abs() < 1.0 && view.frame.1 == 0.0, "{view:?}");
        assert!((view.content.0 + 192.0).abs() < 1.0, "the panel stays centered on the pill");

        desk.run(400);
        let open = desk.island.view(desk.pointer().now, &SCREEN, PANEL);
        assert_eq!(open.frame, (0.0, 0.0, 440.0, 236.0));
        assert_eq!((open.fraction, open.radius, open.content), (1.0, 14.0, (0.0, 0.0)));
    }

    #[test]
    fn a_taller_panel_stays_on_its_edge() {
        let mut desk = Desk::new(Edge::Bottom, 0.5);
        desk.over_pill();
        desk.run(500);
        let mut out = Vec::new();
        desk.island.set_expanded_size((440.0, 480.0), &SCREEN, &mut out);
        desk.apply(out);
        assert_eq!(desk.frame, Rect { x: 500.0, y: 60.0, w: 440.0, h: 480.0 });
    }

    #[test]
    fn the_spring_settles() {
        assert!(spring(0.0).abs() < 1e-9);
        assert!((spring(1.25) - 1.0).abs() < 0.005);
        assert_eq!(ease_out(2.0), 1.0);
    }
}
