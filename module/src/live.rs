//! A document that is built while it is shown: one small PDF per page, kept
//! in memory, any of which can be replaced at any time. This is what lets a
//! producer of pages (an incremental TeX engine, a notebook, a slide
//! renderer) use the viewer without writing a whole file for every change:
//! it hands over the page that changed and nothing else.
//!
//! Each page is a document of its own to the engine, so replacing one costs
//! one small open, and every other page keeps its pictures.

use std::sync::{Arc, Mutex, PoisonError};

use romacs_documents::{Engine, Lease, Priority, RenderJob};

use crate::protocol::{DocumentAnswer, DocumentEvent, DocumentQuery, PageRect};
use crate::query::{DocumentHostError, answer};
use crate::view::store::MAX_PICTURE;
use crate::view::{PageKey, PageSource, Pending, Picture};

/// The size of a page nothing has been made for yet: US Letter.
const BLANK: (f32, f32) = (612.0, 792.0);

pub struct LiveDoc {
    engine: &'static Engine,
    pages: Mutex<Vec<Option<Arc<Lease>>>>,
}

struct Quiet;

impl Pending for Quiet {
    fn cancel(&self) {}
}

impl LiveDoc {
    pub fn new() -> Arc<Self> {
        Arc::new(Self { engine: Engine::global(), pages: Mutex::new(Vec::new()) })
    }

    fn slots(&self) -> std::sync::MutexGuard<'_, Vec<Option<Arc<Lease>>>> {
        self.pages.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn page(&self, page: u32) -> Option<Arc<Lease>> {
        self.slots().get((page as usize).checked_sub(1)?)?.clone()
    }

    pub fn count(&self) -> u32 {
        u32::try_from(self.slots().len()).unwrap_or(u32::MAX)
    }

    /// Every page's size. A page not made yet is as big as the one before
    /// it, so the pages that are laid out do not jump when it arrives.
    pub fn sizes(&self) -> Vec<(f32, f32)> {
        let mut last = BLANK;
        self.slots()
            .iter()
            .map(|slot| {
                if let Some(lease) = slot {
                    last = lease.info().first_page;
                }
                last
            })
            .collect()
    }

    /// Page `page` (from 1) becomes the PDF `bytes`, which must be one page.
    /// The pages before it that were missing are blank until theirs come.
    ///
    /// # Errors
    /// The engine could not read `bytes` as a PDF.
    pub fn set(&self, page: u32, bytes: Vec<u8>) -> Result<(), String> {
        let index = (page as usize).checked_sub(1).ok_or("pages count from 1")?;
        let lease = self.engine.lease_memory(bytes).map_err(|e| e.to_string())?;
        let mut slots = self.slots();
        if slots.len() <= index {
            slots.resize(index + 1, None);
        }
        slots[index] = Some(Arc::new(lease));
        Ok(())
    }

    /// The document has `count` pages: later ones go, missing ones are blank.
    pub fn resize(&self, count: u32) {
        self.slots().resize(count as usize, None);
    }

    /// QUERY about the document, answered from the pages' own documents.
    ///
    /// # Errors
    /// The engine failed, or the query was called off.
    pub fn query(&self, query: DocumentQuery, cancelled: &dyn Fn() -> bool) -> Result<DocumentAnswer, DocumentHostError> {
        let failed = |text: &str| DocumentHostError::Failed(text.to_owned());
        let on = |page: u32| self.page(page).ok_or_else(|| failed("page not typeset yet"));
        let ask = |lease: &Arc<Lease>, query| answer(self.engine, lease.info().id, 1, None, query, cancelled);
        match query {
            DocumentQuery::Info => Ok(DocumentAnswer::Info { pages: self.count(), title: None }),
            DocumentQuery::Labels => Ok(DocumentAnswer::Labels(vec![None; self.count() as usize])),
            DocumentQuery::Outline => Ok(DocumentAnswer::Outline(Vec::new())),
            DocumentQuery::Text { page } => ask(&on(page)?, DocumentQuery::Text { page: 1 }),
            DocumentQuery::Links { page } => ask(&on(page)?, DocumentQuery::Links { page: 1 }),
            DocumentQuery::Select { page, from, to } => ask(&on(page)?, DocumentQuery::Select { page: 1, from, to }),
            DocumentQuery::Words { page, rect } => ask(&on(page)?, DocumentQuery::Words { page: 1, rect }),
            DocumentQuery::Picture { page, width, file, rect } => {
                ask(&on(page)?, DocumentQuery::Picture { page: 1, width, file, rect })
            }
            DocumentQuery::Search { first, last, text } => {
                let mut hits = Vec::new();
                for page in first.max(1)..=last.min(self.count()) {
                    let Some(lease) = self.page(page) else { continue };
                    if let DocumentAnswer::Hits(found) = ask(&lease, DocumentQuery::Search { first: 1, last: 1, text: text.clone() })? {
                        hits.extend(found.into_iter().map(|(_, rects)| (page, rects)));
                    }
                }
                Ok(DocumentAnswer::Hits(hits))
            }
        }
    }
}

/// A white picture of a page `width` pixels wide, for a page not made yet.
fn blank(width: u32, size: (f32, f32)) -> Picture {
    let aspect = if size.0 > 0.0 { size.1 / size.0 } else { 1.0 };
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a page's height in pixels")]
    let height = ((width as f32 * aspect).round() as u32).clamp(1, MAX_PICTURE);
    Picture { width, height, rgba: vec![255; width as usize * height as usize * 4] }
}

impl PageSource for LiveDoc {
    fn render(&self, key: PageKey, ahead: bool, done: Box<dyn FnOnce(Result<Picture, String>) + Send>) -> Box<dyn Pending> {
        let Some(lease) = self.page(key.page) else {
            let size = self.sizes().get(key.page as usize - 1).copied().unwrap_or(BLANK);
            done(Ok(blank(key.width, size)));
            return Box::new(Quiet);
        };
        let priority = if ahead { Priority::Ahead } else { Priority::Visible };
        let job = RenderJob { doc: lease.info().id, page: 1, width: key.width, rect: None, invert: key.invert, priority };
        // The job's callback keeps the page's document open until it runs.
        let held = Arc::clone(&lease);
        Box::new(crate::session::Job::new(self.engine.render_with_limit(job, Some(MAX_PICTURE), Box::new(move |pixels| {
            let _held = held;
            done(pixels.map(|p| Picture { width: p.width, height: p.height, rgba: p.rgba }).map_err(|e| e.to_string()));
        }))))
    }

    fn link_at(&self, page: u32, x: f32, y: f32) -> Option<DocumentEvent> {
        let lease = self.page(page)?;
        crate::session::link_at(self.engine, lease.info().id, 1, x, y)
    }

    fn select(&self, page: u32, from: (f32, f32), to: (f32, f32)) -> Result<(String, Vec<PageRect>), String> {
        let lease = self.page(page).ok_or("page not typeset yet")?;
        let selection = self.engine.select(lease.info().id, 1, from, to).map_err(|e| e.to_string())?;
        Ok((selection.text, selection.rects))
    }

    fn page_sizes(&self) -> Result<Vec<(f32, f32)>, String> {
        Ok(self.sizes())
    }
}
