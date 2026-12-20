//! Romacs's document viewer as a GNU Emacs dynamic module.
//!
//! The engine (crates/romacs-documents) is Romacs's own, unchanged. So are
//! the view's layout and state (`view/`), which Romacs runs on its render
//! thread; here `canvas.rs` composes the frame in memory and Emacs shows it
//! as an image. lisp/documents-view.el is the other side of this file.

#![deny(unsafe_code)]

mod annot;
mod canvas;
#[allow(unsafe_code)]
mod gpu;
mod live;
#[allow(unsafe_code)]
mod emacs;
mod protocol;
mod query;
mod session;
// Ported whole from Romacs; not all of it is called here.
#[allow(dead_code)]
mod view;

#[allow(unsafe_code)]
mod entry {
    use super::emacs::{Env, INIT_OK, emacs_runtime};

    /// Emacs loads only modules that declare a GPL-compatible licence.
    #[allow(non_upper_case_globals)]
    #[unsafe(no_mangle)]
    pub static plugin_is_GPL_compatible: std::os::raw::c_int = 1;

    /// # Safety
    /// Called by Emacs on `module-load`.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn emacs_module_init(runtime: *mut emacs_runtime) -> std::os::raw::c_int {
        // SAFETY: the pointer Emacs passed to this function.
        let Some(env) = (unsafe { Env::from_runtime(runtime) }) else { return 1 };
        std::panic::catch_unwind(|| super::primitives::register(&env)).map_or(2, |_| INIT_OK)
    }
}

mod primitives;
