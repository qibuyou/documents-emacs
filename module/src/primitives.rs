//! The primitives: Lisp's values checked and turned into the protocol's,
//! and answers turned back into plain lists (Romacs's
//! `romacs-vm/src/prim/leaf/document.rs`).

use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, OnceLock, PoisonError};

use crate::emacs::{Env, Primitive, Result, Value};
use crate::protocol::{DocumentAnswer, DocumentChange, DocumentEvent, DocumentFit, DocumentMark, DocumentQuery, LinkTarget, PageRect};
use crate::query::{self, DocumentHostError};
use crate::session::Session;

/// The most marks one request carries.
const MAX_MARKS: usize = 4096;

/// The views. Only Emacs's thread calls in, and no primitive calls back into
/// Lisp code that could call another while this is locked.
pub(crate) fn session() -> MutexGuard<'static, Session> {
    static SESSION: OnceLock<Mutex<Session>> = OnceLock::new();
    SESSION.get_or_init(Mutex::default).lock().unwrap_or_else(PoisonError::into_inner)
}

fn view_id(env: &Env, value: Value) -> Result<u32> {
    let id = env.to_natural(value)?;
    if session().store.contains(id) { Ok(id) } else { Err(env.error("Document view is destroyed")) }
}

fn change(env: &Env, id: Value, change: DocumentChange) -> Result<Value> {
    let id = view_id(env, id)?;
    session().update(id, change);
    crate::gpu::wake();
    env.nil()
}

fn numbers<const N: usize>(env: &Env, value: Value) -> Result<[f32; N]> {
    let items = env.items(value, N)?;
    let numbers = items.iter().map(|&v| env.to_number(v)).collect::<Result<Vec<_>>>()?;
    numbers.try_into().map_err(|_| env.error(&format!("Expected {N} numbers")))
}

fn optional_string(env: &Env, value: Value) -> Result<Option<String>> {
    if env.is_nil(value)? { Ok(None) } else { env.to_string(value).map(Some) }
}

fn create(env: &Env, args: &[Value]) -> Result<Value> {
    let path = PathBuf::from(env.to_string(args[0])?);
    let password = optional_string(env, args[1])?;
    let size = (env.to_natural(args[2])?.max(1), env.to_natural(args[3])?.max(1));
    let scale = env.to_number(args[4])?.clamp(0.25, 8.0);
    let id = session().create(path, password, size, scale);
    env.int(id.into())
}

fn create_live(env: &Env, args: &[Value]) -> Result<Value> {
    let size = (env.to_natural(args[0])?.max(1), env.to_natural(args[1])?.max(1));
    let scale = env.to_number(args[2])?.clamp(0.25, 8.0);
    let id = session().create_live(size, scale);
    env.int(id.into())
}

/// `(documents-module--live-set ID PAGE PDF)`: page PAGE of live view ID is
/// the one-page PDF PDF, a unibyte string.
fn live_set(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let page = env.to_natural(args[1])?;
    let bytes = env.to_bytes(args[2])?;
    let mut session = session();
    let live = session.live(id).ok_or_else(|| env.error("Not a live document"))?;
    live.set(page, bytes).map_err(|message| env.error(&message))?;
    session.live_changed(id, &[page]);
    env.intern("t")
}

/// `(documents-module--live-resize ID COUNT)`: live view ID has COUNT pages.
fn live_resize(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let count = env.to_natural(args[1])?;
    let mut session = session();
    let live = session.live(id).ok_or_else(|| env.error("Not a live document"))?;
    let before = live.count();
    live.resize(count);
    let changed: Vec<u32> = (count.min(before) + 1..=count.max(before)).collect();
    session.live_changed(id, &changed);
    env.nil()
}

/// `(documents-module--live-query ID QUERY)`: as `--query`, of live view ID.
fn live_query(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let asked = parse_query(env, args[1])?;
    let live = session().live(id).ok_or_else(|| env.error("Not a live document"))?;
    let quit = std::cell::Cell::new(false);
    let cancelled = || {
        if !quit.get() && env.quit_requested() {
            quit.set(true);
        }
        quit.get()
    };
    match live.query(asked, &cancelled) {
        Ok(found) => answer(env, &found),
        Err(DocumentHostError::Cancelled) => Err(crate::emacs::Exit),
        Err(DocumentHostError::Failed(message)) => Err(env.error(&message)),
    }
}

/// `(documents-module--locate ID U V)`: (PAGE X Y), the place on a page at
/// fraction (U, V) of view ID, in points from the page's top left; nil off a page.
fn locate(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let at = (env.to_number(args[1])?, env.to_number(args[2])?);
    let Some((page, x, y)) = session().locate(id, at) else { return env.nil() };
    let page = env.int(page.into())?;
    let x = env.float(f64::from(x))?;
    let y = env.float(f64::from(y))?;
    env.list(&[page, x, y])
}

fn destroy(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    session().free(id);
    env.nil()
}

fn scroll(env: &Env, args: &[Value]) -> Result<Value> {
    let lines = env.to_number(args[1])?;
    let pages = env.to_number(args[2])?;
    change(env, args[0], DocumentChange::Scroll { lines, pages })
}

fn goto(env: &Env, args: &[Value]) -> Result<Value> {
    let page = env.to_natural(args[1])?.max(1);
    let y = if env.is_nil(args[2])? { None } else { Some(env.to_number(args[2])?) };
    let center = !env.is_nil(args[3])?;
    change(env, args[0], DocumentChange::Goto { page, y, center })
}

fn fit(env: &Env, args: &[Value]) -> Result<Value> {
    let symbol = env.funcall("symbolp", &[args[1]])?;
    let name = if env.is_nil(symbol)? { None } else { Some(env.symbol_name(args[1])?) };
    let fit = match name.as_deref() {
        Some("width") => DocumentFit::Width,
        Some("page") => DocumentFit::Page,
        _ => DocumentFit::Scale(env.to_number(args[1])?),
    };
    change(env, args[0], DocumentChange::Fit(fit))
}

fn zoom(env: &Env, args: &[Value]) -> Result<Value> {
    let factor = env.to_number(args[1])?;
    if factor <= 0.0 {
        return Err(env.error("A zoom factor is positive"));
    }
    change(env, args[0], DocumentChange::Zoom(factor))
}

fn invert(env: &Env, args: &[Value]) -> Result<Value> {
    let flag = !env.is_nil(args[1])?;
    change(env, args[0], DocumentChange::Invert(flag))
}

/// MARKS: a list of (PAGE (X0 Y0 X1 Y1) (R G B A)).
fn marks(env: &Env, args: &[Value]) -> Result<Value> {
    let marks = env
        .items(args[1], MAX_MARKS)?
        .into_iter()
        .map(|mark| match env.items(mark, 3)?[..] {
            [page, rect, color] => Ok(DocumentMark {
                page: env.to_natural(page)?.max(1),
                rect: numbers(env, rect)?,
                color: numbers(env, color)?,
            }),
            _ => Err(env.error("A mark is (PAGE (X0 Y0 X1 Y1) (R G B A))")),
        })
        .collect::<Result<Vec<_>>>()?;
    change(env, args[0], DocumentChange::Marks(marks))
}

fn resize(env: &Env, args: &[Value]) -> Result<Value> {
    let width = env.to_natural(args[1])?.max(1);
    let height = env.to_natural(args[2])?.max(1);
    change(env, args[0], DocumentChange::Resize { width, height })
}

fn background(env: &Env, args: &[Value]) -> Result<Value> {
    let color = numbers(env, args[1])?;
    change(env, args[0], DocumentChange::Background(color))
}

fn unselect(env: &Env, args: &[Value]) -> Result<Value> {
    change(env, args[0], DocumentChange::Unselect)
}

fn wheel(env: &Env, args: &[Value]) -> Result<Value> {
    let id = view_id(env, args[0])?;
    let pixels = env.to_number(args[1])?;
    session().store.wheel(id, pixels);
    crate::gpu::wake();
    env.nil()
}

fn point(env: &Env, args: &[Value]) -> Result<(u32, (f32, f32))> {
    let id = view_id(env, args[0])?;
    Ok((id, (env.to_number(args[1])?, env.to_number(args[2])?)))
}

fn press(env: &Env, args: &[Value]) -> Result<Value> {
    let (id, at) = point(env, args)?;
    session().store.press(id, at);
    env.nil()
}

fn motion(env: &Env, args: &[Value]) -> Result<Value> {
    let (id, at) = point(env, args)?;
    session().store.motion(id, at);
    env.nil()
}

fn release(env: &Env, args: &[Value]) -> Result<Value> {
    let id = view_id(env, args[0])?;
    session().store.release(id);
    env.nil()
}

/// (BUSY EVENTS CHANGED), each event (ID TYPE PLIST).
fn tick(env: &Env, _: &[Value]) -> Result<Value> {
    let tick = session().tick();
    let busy = if tick.busy { env.intern("t")? } else { env.nil()? };
    let events = tick
        .events
        .iter()
        .map(|(id, event)| {
            let kind = env.intern(event.kind())?;
            let plist = event_plist(env, event)?;
            env.list(&[env.int((*id).into())?, kind, plist])
        })
        .collect::<Result<Vec<_>>>()?;
    let changed = tick.changed.iter().map(|&id| env.int(id.into())).collect::<Result<Vec<_>>>()?;
    env.list(&[busy, env.list(&events)?, env.list(&changed)?])
}

fn frame(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let ppm = session().canvas.ppm(id);
    match ppm {
        Some(ppm) => env.unibyte(&ppm),
        None => env.nil(),
    }
}

fn frame_raw(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let session = session();
    match session.canvas.raw(id) {
        Some((width, height, rgb)) => {
            let bytes = env.unibyte(rgb)?;
            env.list(&[natural(env, u32::try_from(width).unwrap_or(0))?, natural(env, u32::try_from(height).unwrap_or(0))?, bytes])
        }
        None => env.nil(),
    }
}

/// Write view ID's raw frame over FILE, without passing it through Lisp: a
/// frame is megabytes, and a string of it per frame keeps the collector busy.
fn frame_file(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let path = env.to_string(args[1])?;
    let session = session();
    let Some((width, height, rgb)) = session.canvas.raw(id) else { return env.nil() };
    if overwrite(std::path::Path::new(&path), rgb).is_err() {
        return env.nil();
    }
    env.list(&[natural(env, u32::try_from(width).unwrap_or(0))?, natural(env, u32::try_from(height).unwrap_or(0))?])
}

/// Make BYTES the content of the file at PATH, readable by its owner only.
/// Written over in place: truncating first would free its pages every frame.
fn overwrite(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(path)?;
    file.write_all(bytes)?;
    file.set_len(bytes.len() as u64)
}

fn frame_draft(env: &Env, args: &[Value]) -> Result<Value> {
    let id = env.to_natural(args[0])?;
    let factor = usize::try_from(env.to_natural(args[1])?.clamp(1, 8)).unwrap_or(1);
    match session().canvas.ppm_draft(id, factor) {
        Some(ppm) => env.unibyte(&ppm),
        None => env.nil(),
    }
}

fn natural(env: &Env, n: u32) -> Result<Value> {
    env.int(n.into())
}

fn float_or_nil(env: &Env, n: Option<f32>) -> Result<Value> {
    n.map_or_else(|| env.nil(), |n| env.float(n.into()))
}

fn string_or_nil(env: &Env, text: Option<&str>) -> Result<Value> {
    text.map_or_else(|| env.nil(), |text| env.string(text))
}

fn plist(env: &Env, pairs: &[(&str, Value)]) -> Result<Value> {
    let mut flat = Vec::with_capacity(pairs.len() * 2);
    for &(key, value) in pairs {
        flat.push(env.intern(key)?);
        flat.push(value);
    }
    env.list(&flat)
}

fn rect(env: &Env, rect: &PageRect) -> Result<Value> {
    let numbers = rect.iter().map(|&n| env.float(n.into())).collect::<Result<Vec<_>>>()?;
    env.list(&numbers)
}

fn rects(env: &Env, all: &[PageRect]) -> Result<Value> {
    let all = all.iter().map(|r| rect(env, r)).collect::<Result<Vec<_>>>()?;
    env.list(&all)
}

fn event_plist(env: &Env, event: &DocumentEvent) -> Result<Value> {
    match event {
        DocumentEvent::Ready { pages } => plist(env, &[(":pages", natural(env, *pages)?)]),
        DocumentEvent::Failed { error, password } => {
            let password = if *password { env.intern("t")? } else { env.nil()? };
            plist(env, &[(":error", env.string(error)?), (":password", password)])
        }
        DocumentEvent::Moved(place) => plist(
            env,
            &[
                (":page", natural(env, place.page)?),
                (":top", env.float(place.top.into())?),
                (":scale", env.float(place.scale.into())?),
            ],
        ),
        DocumentEvent::Link { page, y, uri } => {
            let page = page.map_or_else(|| env.nil(), |p| natural(env, p))?;
            let y = float_or_nil(env, *y)?;
            plist(env, &[(":page", page), (":y", y), (":uri", string_or_nil(env, uri.as_deref())?)])
        }
        DocumentEvent::Selected { page, text, rects: boxes } => plist(
            env,
            &[(":page", natural(env, *page)?), (":text", env.string(text)?), (":rects", rects(env, boxes)?)],
        ),
    }
}

/// An optional area of a page: absent or nil for none, else (X0 Y0 X1 Y1).
fn area(env: &Env, value: Option<&Value>) -> Result<Option<PageRect>> {
    match value {
        Some(&v) if !env.is_nil(v)? => numbers(env, v).map(Some),
        _ => Ok(None),
    }
}

fn parse_query(env: &Env, query: Value) -> Result<DocumentQuery> {
    let items = env.items(query, 7)?;
    let head = items.first().map(|&h| env.symbol_name(h)).transpose()?.unwrap_or_default();
    let n = |i: usize| items.get(i).copied().ok_or_else(|| env.error("Too few arguments in a document query"));
    let page = |i: usize| env.to_natural(n(i)?);
    let number = |i: usize| env.to_number(n(i)?);
    Ok(match head.as_str() {
        "info" => DocumentQuery::Info,
        "labels" => DocumentQuery::Labels,
        "outline" => DocumentQuery::Outline,
        "text" => DocumentQuery::Text { page: page(1)? },
        "links" => DocumentQuery::Links { page: page(1)? },
        "search" => DocumentQuery::Search { first: page(1)?, last: page(2)?, text: env.to_string(n(3)?)? },
        "select" => DocumentQuery::Select { page: page(1)?, from: (number(2)?, number(3)?), to: (number(4)?, number(5)?) },
        "picture" => DocumentQuery::Picture {
            page: page(1)?,
            width: page(2)?,
            file: env.to_string(n(3)?)?.into(),
            rect: area(env, items.get(4))?,
        },
        "words" => DocumentQuery::Words { page: page(1)?, rect: area(env, items.get(2))? },
        _ => {
            return Err(env.error(
                "A document query is (info), (labels), (outline), (text PAGE), (links PAGE), (search FIRST LAST TEXT), (select PAGE X0 Y0 X1 Y1), (picture PAGE WIDTH FILE [RECT]) or (words PAGE [RECT])",
            ));
        }
    })
}

/// (PAGE RECT HIT) per box, HIT counting the answer's hits from 0.
fn hits(env: &Env, all: &[(u32, Vec<PageRect>)]) -> Result<Value> {
    let mut boxes = Vec::new();
    for (hit, (page, found)) in (0_u32..).zip(all) {
        for r in found {
            boxes.push(env.list(&[natural(env, *page)?, rect(env, r)?, natural(env, hit)?])?);
        }
    }
    env.list(&boxes)
}

/// (TEXT RECT) each.
fn texts(env: &Env, all: &[(String, PageRect)]) -> Result<Value> {
    let all = all
        .iter()
        .map(|(text, r)| env.list(&[env.string(text)?, rect(env, r)?]))
        .collect::<Result<Vec<_>>>()?;
    env.list(&all)
}

/// (RECT . (:page N :y Y)) or (RECT . (:uri URI)).
fn link(env: &Env, area: &PageRect, target: &LinkTarget) -> Result<Value> {
    let area = rect(env, area)?;
    let tail = match target {
        LinkTarget::Page { page, y } => plist(env, &[(":page", natural(env, *page)?), (":y", float_or_nil(env, *y)?)])?,
        LinkTarget::Uri(uri) => plist(env, &[(":uri", env.string(uri)?)])?,
    };
    env.funcall("cons", &[area, tail])
}

fn answer(env: &Env, answer: &DocumentAnswer) -> Result<Value> {
    match answer {
        DocumentAnswer::Info { pages, title } => {
            let title = string_or_nil(env, title.as_deref())?;
            plist(env, &[(":pages", natural(env, *pages)?), (":title", title)])
        }
        DocumentAnswer::Labels(labels) => {
            let labels = labels.iter().map(|l| string_or_nil(env, l.as_deref())).collect::<Result<Vec<_>>>()?;
            env.list(&labels)
        }
        DocumentAnswer::Outline(headings) => {
            let headings = headings
                .iter()
                .map(|(level, title, page)| {
                    let page = page.map_or_else(|| env.nil(), |p| natural(env, p))?;
                    plist(env, &[(":level", natural(env, *level)?), (":title", env.string(title)?), (":page", page)])
                })
                .collect::<Result<Vec<_>>>()?;
            env.list(&headings)
        }
        DocumentAnswer::Text(text) => env.string(text),
        DocumentAnswer::Links(links) => {
            let links = links.iter().map(|(r, t)| link(env, r, t)).collect::<Result<Vec<_>>>()?;
            env.list(&links)
        }
        DocumentAnswer::Hits(found) => hits(env, found),
        DocumentAnswer::Selection { text, rects: boxes } => {
            plist(env, &[(":text", env.string(text)?), (":rects", rects(env, boxes)?)])
        }
        DocumentAnswer::Picture { width, height, area } => plist(
            env,
            &[(":width", natural(env, *width)?), (":height", natural(env, *height)?), (":area", rect(env, area)?)],
        ),
        DocumentAnswer::Words { words, lines } => {
            plist(env, &[(":words", texts(env, words)?), (":lines", texts(env, lines)?)])
        }
    }
}

/// PATH PASSWORD QUERY, answered in place; `C-g` ends a long wait.
fn document_query(env: &Env, args: &[Value]) -> Result<Value> {
    let path = env.to_string(args[0])?;
    let password = optional_string(env, args[1])?;
    let asked = parse_query(env, args[2])?;
    let quit = std::cell::Cell::new(false);
    let cancelled = || {
        if !quit.get() && env.quit_requested() {
            quit.set(true);
        }
        quit.get()
    };
    match query::query(&path, password.as_deref(), asked, &cancelled) {
        Ok(found) => answer(env, &found),
        // Emacs takes the quit up as this returns.
        Err(DocumentHostError::Cancelled) => Err(crate::emacs::Exit),
        Err(DocumentHostError::Failed(message)) => Err(env.error(&message)),
    }
}

/// Define every primitive and provide `documents-module`.
/// Hand the provider to egfx: HANDLE is `(egfx--native-abi-handle)`'s value.
#[allow(unsafe_code)]
fn egfx_register(env: &Env, args: &[Value]) -> Result<Value> {
    let host = env.user_ptr(args[0])?;
    // SAFETY: the pointer egfx published through its user-ptr.
    let ok = unsafe { crate::gpu::register(host.cast()) };
    if ok { env.intern("t") } else { env.nil() }
}

/// `(documents-module--annotate REQUEST)`: REQUEST is documents-highlight's
/// JSON, the answer JSON too. It reads or appends to a file, so it is not a
/// query on a view.
fn annotate(env: &Env, args: &[Value]) -> Result<Value> {
    let request = env.to_string(args[0])?;
    env.string(&crate::annot::answer(&request))
}

pub fn register(env: &Env) -> Result<()> {
    macro_rules! defun {
        ($name:literal, $arity:literal, $function:ident, $doc:literal) => {{
            static PRIMITIVE: Primitive = $function;
            env.defun($name, $arity, $arity, $doc, &PRIMITIVE)?;
        }};
    }
    defun!("documents-module--egfx-register", 1, egfx_register, c"Register the GPU provider with egfx, given its ABI handle.\n\n(fn HANDLE)");
    defun!("documents-module--annotate", 1, annotate, c"Read or change a PDF's text-markup annotations; JSON in, JSON out.\n\n(fn REQUEST)");
    defun!("documents-module--create", 5, create, c"Make a view of PATH, with PASSWORD, WIDTH by HEIGHT pixels at SCALE: its id.\n\n(fn PATH PASSWORD WIDTH HEIGHT SCALE)");
    defun!("documents-module--destroy", 1, destroy, c"Let go of view ID.\n\n(fn ID)");
    defun!("documents-module--scroll", 3, scroll, c"Scroll view ID by LINES and PAGES windowfuls.\n\n(fn ID LINES PAGES)");
    defun!("documents-module--goto", 4, goto, c"Show PAGE of view ID, Y points down it, CENTER a third down.\n\n(fn ID PAGE Y CENTER)");
    defun!("documents-module--fit", 2, fit, c"Fit view ID: `width', `page' or a scale.\n\n(fn ID FIT)");
    defun!("documents-module--zoom", 2, zoom, c"Zoom view ID by FACTOR.\n\n(fn ID FACTOR)");
    defun!("documents-module--invert", 2, invert, c"Show view ID dark when FLAG.\n\n(fn ID FLAG)");
    defun!("documents-module--marks", 2, marks, c"Replace view ID's MARKS.\n\n(fn ID MARKS)");
    defun!("documents-module--resize", 3, resize, c"Make view ID WIDTH by HEIGHT.\n\n(fn ID WIDTH HEIGHT)");
    defun!("documents-module--background", 2, background, c"Show view ID's pages on COLOR, (R G B).\n\n(fn ID COLOR)");
    defun!("documents-module--unselect", 1, unselect, c"Drop view ID's selection.\n\n(fn ID)");
    defun!("documents-module--wheel", 2, wheel, c"Scroll view ID by PIXELS at once.\n\n(fn ID PIXELS)");
    defun!("documents-module--press", 3, press, c"The button went down at U V, each 0 to 1 across view ID.\n\n(fn ID U V)");
    defun!("documents-module--motion", 3, motion, c"The pointer moved to U V of view ID with the button down.\n\n(fn ID U V)");
    defun!("documents-module--release", 1, release, c"The button went up in view ID.\n\n(fn ID)");
    defun!("documents-module--create-live", 3, create_live, c"A view of a document built page by page, WIDTH by HEIGHT, at SCALE: its id.\n\n(fn WIDTH HEIGHT SCALE)");
    defun!("documents-module--live-set", 3, live_set, c"Page PAGE of live view ID becomes the one-page PDF PDF (a unibyte string).\n\n(fn ID PAGE PDF)");
    defun!("documents-module--live-resize", 2, live_resize, c"Live view ID has COUNT pages.\n\n(fn ID COUNT)");
    defun!("documents-module--live-query", 2, live_query, c"As `documents-module--query', of live view ID.\n\n(fn ID QUERY)");
    defun!("documents-module--locate", 3, locate, c"(PAGE X Y) at fraction (U, V) of view ID, or nil.\n\n(fn ID U V)");
    defun!("documents-module--tick", 0, tick, c"Take the engine's work and redraw: (BUSY EVENTS CHANGED).\n\n(fn)");
    defun!("documents-module--frame", 1, frame, c"View ID's frame as a PPM image string.\n\n(fn ID)");
    defun!("documents-module--frame-raw", 1, frame_raw, c"View ID's frame as (WIDTH HEIGHT RGB-BYTES), for `egfx-present-pixels'.\n\n(fn ID)");
    defun!("documents-module--frame-file", 2, frame_file, c"Write view ID's raw RGB frame to FILE: (WIDTH HEIGHT), or nil.\n\n(fn ID FILE)");
    defun!("documents-module--frame-draft", 2, frame_draft, c"View ID's frame shrunk by FACTOR, as a PPM image string.\n\n(fn ID FACTOR)");
    defun!("documents-module--query", 3, document_query, c"Answer QUERY of the document PATH, opened with PASSWORD.\n\n(fn PATH PASSWORD QUERY)");
    let feature = env.intern("documents-module")?;
    env.funcall("provide", &[feature])?;
    Ok(())
}
