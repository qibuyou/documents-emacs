//! The live views: Romacs's `render_thread/documents.rs`, driven by Emacs.
//! Emacs's main thread owns the [`DocumentStore`]; the engine's threads send
//! it pictures and answers through its channel, and [`Session::tick`] takes
//! them. Nothing here waits on the engine.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use romacs_documents::{DocId, Engine, Lease, Priority, RenderJob, Target};

use crate::canvas::Canvas;
use crate::gpu::Gpu;
use crate::live::LiveDoc;
use crate::protocol::{DocumentChange, DocumentEvent, PageRect};
use crate::view::store::MAX_PICTURE;
use crate::view::{DocumentDraw, DocumentGpuHost, DocumentStore, Message, Opened, Opening, PageKey, PageSource, Pending, Picture};

/// One open document as the store asks the engine for it.
struct Source {
    engine: &'static Engine,
    lease: Lease,
}

impl Source {
    fn doc(&self) -> DocId {
        self.lease.info().id
    }
}

pub(crate) struct Job(romacs_documents::JobHandle);

impl Job {
    pub(crate) fn new(handle: romacs_documents::JobHandle) -> Self {
        Self(handle)
    }
}

impl Pending for Job {
    fn cancel(&self) {
        self.0.cancel();
    }
}

impl PageSource for Source {
    fn render(&self, key: PageKey, ahead: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending> {
        let priority = if ahead { Priority::Ahead } else { Priority::Visible };
        let job = RenderJob { doc: self.doc(), page: key.page, width: key.width, rect: None, invert: key.invert, priority };
        Box::new(Job(self.engine.render_with_limit(job, Some(MAX_PICTURE), Box::new(move |pixels| {
            done(pixels.map(|p| Picture { width: p.width, height: p.height, rgba: p.rgba }).map_err(|e| e.to_string()));
        }))))
    }

    fn link_at(&self, page: u32, x: f32, y: f32) -> Option<DocumentEvent> {
        link_at(self.engine, self.doc(), page, x, y)
    }

    fn select(&self, page: u32, from: (f32, f32), to: (f32, f32)) -> Result<(String, Vec<PageRect>), String> {
        let selection = self.engine.select(self.doc(), page, from, to).map_err(|e| e.to_string())?;
        Ok((selection.text, selection.rects))
    }

    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> {
        Ok(self.engine.page_sizes(self.doc()).map_err(|e| e.to_string())?.as_ref().clone())
    }
}

/// The link at (X, Y) of page `page` of `doc`, as the event that follows it.
pub(crate) fn link_at(engine: &Engine, doc: DocId, page: u32, x: f32, y: f32) -> Option<DocumentEvent> {
    let links = engine.links(doc, page).ok()?;
    let link = links.into_iter().find(|l| l.rect[0] <= x && x <= l.rect[2] && l.rect[1] <= y && y <= l.rect[3])?;
    Some(match link.target {
        Target::Page { page, y } => DocumentEvent::Link { page: Some(page), y, uri: None },
        Target::Uri(uri) => DocumentEvent::Link { page: None, y: None, uri: Some(uri) },
    })
}

fn open(path: &std::path::Path, password: Option<&str>) -> Opened {
    let engine = Engine::global();
    let lease = engine
        .lease(path, password)
        .map_err(|e| (e.to_string(), matches!(e, romacs_documents::Error::NeedsPassword)))?;
    let (pages, first_page) = (lease.info().pages, lease.info().first_page);
    Ok(Opening { source: Arc::new(Source { engine, lease }), pages, first_page })
}

/// What a tick found.
pub struct Tick {
    /// Whether to tick again soon: a scroll moving, or work out.
    pub busy: bool,
    pub events: Vec<(u32, DocumentEvent)>,
    /// The views whose frames changed.
    pub changed: Vec<u32>,
}

/// Each view's frames go where it was made to show: a window drawn by the
/// GPU, or the in-memory canvas Emacs shows as an image.
struct Hosts<'a> {
    canvas: &'a mut Canvas,
    gpu: &'a mut Gpu,
}

impl Hosts<'_> {
    fn host(&mut self, id: u32) -> &mut dyn DocumentGpuHost {
        if self.gpu.owns(id) { &mut *self.gpu } else { &mut *self.canvas }
    }
}

impl DocumentGpuHost for Hosts<'_> {
    fn document_target(&mut self, id: u32, logical: (u32, u32), scale: f32) -> Result<(u32, u32), String> {
        self.host(id).document_target(id, logical, scale)
    }
    fn document_page_upload(&mut self, id: u32, key: PageKey, width: u32, height: u32, rgba: &[u8]) -> Result<(), String> {
        self.host(id).document_page_upload(id, key, width, height, rgba)
    }
    fn document_page_drop(&mut self, id: u32, key: PageKey) {
        self.host(id).document_page_drop(id, key);
    }
    fn document_draw(&mut self, id: u32, draw: &DocumentDraw) -> Result<(), String> {
        self.host(id).document_draw(id, draw)
    }
    fn document_free(&mut self, id: u32) {
        self.host(id).document_free(id);
    }
}

#[derive(Default)]
pub struct Session {
    lives: std::collections::HashMap<u32, Arc<LiveDoc>>,
    pub store: DocumentStore,
    pub canvas: Canvas,
    pub gpu: Gpu,
    next: u32,
    moving: bool,
}

impl Session {
    /// A new view of the document at `path`, `size` logical pixels, shown at
    /// `scale` device pixels each. The open's outcome comes as an event.
    pub fn create(&mut self, path: PathBuf, password: Option<String>, size: (u32, u32), scale: f32) -> u32 {
        self.next += 1;
        let id = self.next;
        self.store.set_scale(scale);
        self.store.create(id, size);
        let sender = self.store.sender();
        std::thread::spawn(move || {
            let _ = sender.send(Message::Opened(id, open(&path, password.as_deref())));
        });
        id
    }

    /// A view of a document built page by page: see [`LiveDoc`]. It is ready
    /// at once, with no pages.
    pub fn create_live(&mut self, size: (u32, u32), scale: f32) -> u32 {
        self.next += 1;
        let id = self.next;
        let live = LiveDoc::new();
        self.store.set_scale(scale);
        self.store.create_live(id, size, live.clone());
        self.lives.insert(id, live);
        id
    }

    /// The live document of view `id`.
    pub fn live(&self, id: u32) -> Option<Arc<LiveDoc>> {
        self.lives.get(&id).cloned()
    }

    /// Tell the view of live document `id` that `changed` pages are new.
    pub fn live_changed(&mut self, id: u32, changed: &[u32]) {
        let Some(live) = self.lives.get(&id) else { return };
        let sizes = live.sizes();
        let mut hosts = Hosts { canvas: &mut self.canvas, gpu: &mut self.gpu };
        self.store.pages_changed(id, sizes, changed, &mut hosts);
    }

    pub fn locate(&self, id: u32, at: (f32, f32)) -> Option<(u32, f32, f32)> {
        self.store.locate(id, at)
    }

    pub fn update(&mut self, id: u32, change: DocumentChange) {
        self.store.update(id, change);
    }

    pub fn free(&mut self, id: u32) {
        self.lives.remove(&id);
        let mut hosts = Hosts { canvas: &mut self.canvas, gpu: &mut self.gpu };
        self.store.free(id, Some(&mut hosts));
        self.gpu.document_free(id);
    }

    pub fn tick(&mut self) -> Tick {
        // A scroll starting from rest eases from now, not from the last time
        // anything was drawn.
        if !self.moving {
            self.store.rest();
        }
        let mut hosts = Hosts { canvas: &mut self.canvas, gpu: &mut self.gpu };
        let ticked = self.store.tick(Instant::now(), &mut hosts);
        self.moving = ticked.moving;
        // A window's events go to its own surface; Lisp's tick gets the rest.
        let events = self.store.take_events().into_iter().filter(|(id, event)| {
            let mine = self.gpu.owns(*id);
            if mine {
                self.gpu.emit(*id, event);
            }
            !mine
        });
        Tick {
            busy: ticked.moving || self.store.busy(),
            events: events.collect(),
            changed: self.canvas.take_changed(),
        }
    }
}
