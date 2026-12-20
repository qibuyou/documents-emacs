//! A thin, checked layer over the Emacs module ABI (`emacs-module.h`). All
//! of the crate's `unsafe` is here. Values are only used during the call that
//! made them, on Emacs's thread.

use std::ffi::{CStr, CString};
use std::os::raw::{c_int, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

#[allow(non_camel_case_types, non_snake_case, non_upper_case_globals, dead_code, reason = "bindgen's names")]
mod sys {
    include!(concat!(env!("OUT_DIR"), "/emacs.rs"));
}

// The env is used as the header's newest, `emacs_env`, but only through the
// fields Emacs 28 already had, which `from_runtime` checks it holds.
pub use sys::{emacs_env as RawEnv, emacs_runtime, emacs_value as Value};

/// A non-local exit is pending in Emacs, or has just been raised: return to
/// Emacs, which takes it up.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Exit;

pub type Result<T> = std::result::Result<T, Exit>;

/// A primitive: its arguments are as many as its arity allows.
pub type Primitive = fn(&Env, &[Value]) -> Result<Value>;

/// The environment of one call.
pub struct Env(*mut RawEnv);

macro_rules! call {
    ($env:expr, $name:ident $(, $arg:expr)*) => {{
        // SAFETY: the env is the one Emacs passed to the call under way, on
        // its thread, and is at least an emacs_env_28, whose fields alone are used.
        let out = unsafe { ((*$env.0).$name.expect(stringify!($name)))($env.0 $(, $arg)*) };
        $env.check().map(|()| out)
    }};
}

impl Env {
    /// The env of a module's initialisation, if Emacs is new enough (28).
    ///
    /// # Safety
    /// `runtime` must be the pointer Emacs passed to `emacs_module_init`.
    pub unsafe fn from_runtime(runtime: *mut emacs_runtime) -> Option<Env> {
        // SAFETY: per the caller, a live runtime; its size field says how far
        // it may be read, and every version has get_environment.
        unsafe {
            if usize::try_from((*runtime).size).ok()? < size_of::<emacs_runtime>() {
                return None;
            }
            let env = ((*runtime).get_environment?)(runtime);
            if usize::try_from((*env).size).ok()? < size_of::<sys::emacs_env_28>() {
                return None;
            }
            Some(Env(env))
        }
    }

    fn check(&self) -> Result<()> {
        // SAFETY: as in `call!`; this is the one function that may be called
        // with an exit pending.
        let status = unsafe { ((*self.0).non_local_exit_check.expect("non_local_exit_check"))(self.0) };
        if status == sys::emacs_funcall_exit(0) { Ok(()) } else { Err(Exit) }
    }

    pub fn intern(&self, name: &str) -> Result<Value> {
        let name = CString::new(name).map_err(|_| Exit)?;
        call!(self, intern, name.as_ptr())
    }

    pub fn nil(&self) -> Result<Value> {
        self.intern("nil")
    }

    pub fn is_nil(&self, value: Value) -> Result<bool> {
        Ok(!call!(self, is_not_nil, value)?)
    }

    pub fn funcall(&self, function: &str, args: &[Value]) -> Result<Value> {
        let function = self.intern(function)?;
        let mut args = args.to_vec();
        let count = isize::try_from(args.len()).map_err(|_| Exit)?;
        call!(self, funcall, function, count, args.as_mut_ptr())
    }

    pub fn list(&self, values: &[Value]) -> Result<Value> {
        self.funcall("list", values)
    }

    pub fn int(&self, n: i64) -> Result<Value> {
        call!(self, make_integer, n)
    }

    pub fn float(&self, n: f64) -> Result<Value> {
        call!(self, make_float, n)
    }

    pub fn string(&self, text: &str) -> Result<Value> {
        let len = isize::try_from(text.len()).map_err(|_| Exit)?;
        call!(self, make_string, text.as_ptr().cast(), len)
    }

    pub fn unibyte(&self, bytes: &[u8]) -> Result<Value> {
        let len = isize::try_from(bytes.len()).map_err(|_| Exit)?;
        call!(self, make_unibyte_string, bytes.as_ptr().cast(), len)
    }

    pub fn symbol_name(&self, symbol: Value) -> Result<String> {
        let name = self.funcall("symbol-name", &[symbol])?;
        self.to_string(name)
    }

    /// The pointer inside a user-ptr value.
    pub fn user_ptr(&self, value: Value) -> Result<*mut std::os::raw::c_void> {
        call!(self, get_user_ptr, value)
    }

    pub fn to_int(&self, value: Value) -> Result<i64> {
        call!(self, extract_integer, value)
    }

    /// A finite number, integer or float.
    #[expect(clippy::cast_possible_truncation, reason = "a view's numbers are small")]
    pub fn to_number(&self, value: Value) -> Result<f32> {
        let float = self.funcall("float", &[value])?;
        let number = call!(self, extract_float, float)? as f32;
        if number.is_finite() { Ok(number) } else { Err(self.wrong_type("numberp", value)) }
    }

    pub fn to_natural(&self, value: Value) -> Result<u32> {
        match u32::try_from(self.to_int(value)?) {
            Ok(n) => Ok(n),
            Err(_) => Err(self.wrong_type("natnump", value)),
        }
    }

    pub fn to_string(&self, value: Value) -> Result<String> {
        let mut len: isize = 0;
        call!(self, copy_string_contents, value, ptr::null_mut(), &raw mut len)?;
        let mut buffer = vec![0_u8; usize::try_from(len).map_err(|_| Exit)?];
        call!(self, copy_string_contents, value, buffer.as_mut_ptr().cast(), &raw mut len)?;
        buffer.pop();
        String::from_utf8(buffer).map_err(|_| self.wrong_type("stringp", value))
    }

    /// The bytes of a unibyte string, as they are.
    pub fn to_bytes(&self, value: Value) -> Result<Vec<u8>> {
        let mut len: isize = 0;
        call!(self, copy_string_contents, value, ptr::null_mut(), &raw mut len)?;
        let mut buffer = vec![0_u8; usize::try_from(len).map_err(|_| Exit)?];
        call!(self, copy_string_contents, value, buffer.as_mut_ptr().cast(), &raw mut len)?;
        buffer.pop();
        Ok(buffer)
    }

    /// The elements of a list or vector, at most `max` of them.
    pub fn items(&self, value: Value, max: usize) -> Result<Vec<Value>> {
        let length = self.funcall("length", &[value])?;
        let length = usize::try_from(self.to_int(length)?).map_err(|_| Exit)?;
        if length > max {
            return Err(self.error(&format!("At most {max} items")));
        }
        (0..length)
            .map(|i| {
                let index = self.int(i64::try_from(i).map_err(|_| Exit)?)?;
                self.funcall("elt", &[value, index])
            })
            .collect()
    }

    /// Whether the user has typed `C-g`, or input has otherwise asked the
    /// call to end.
    pub fn quit_requested(&self) -> bool {
        // SAFETY: as in `call!`.
        let state = unsafe { ((*self.0).process_input.expect("process_input"))(self.0) };
        state != sys::emacs_process_input_result(0)
    }

    fn signal(&self, symbol: &str, data: &[Value]) -> Exit {
        if let (Ok(symbol), Ok(data)) = (self.intern(symbol), self.list(data)) {
            // SAFETY: as in `call!`.
            unsafe {
                ((*self.0).non_local_exit_signal.expect("non_local_exit_signal"))(self.0, symbol, data);
            }
        }
        Exit
    }

    fn wrong_type(&self, predicate: &str, value: Value) -> Exit {
        match self.intern(predicate) {
            Ok(predicate) => self.signal("wrong-type-argument", &[predicate, value]),
            Err(exit) => exit,
        }
    }

    /// Raise `document-error` with `message`.
    pub fn error(&self, message: &str) -> Exit {
        match self.string(message) {
            Ok(message) => self.signal("document-error", &[message]),
            Err(exit) => exit,
        }
    }

    /// Bind `name` to `primitive`.
    pub fn defun(&self, name: &str, min: isize, max: isize, doc: &CStr, primitive: &'static Primitive) -> Result<()> {
        let data: *const Primitive = primitive;
        let function = call!(self, make_function, min, max, Some(dispatch), doc.as_ptr(), data.cast_mut().cast::<c_void>())?;
        let name = self.intern(name)?;
        self.funcall("defalias", &[name, function])?;
        Ok(())
    }
}

/// Every primitive enters Rust here; a panic becomes a `document-error`.
unsafe extern "C" fn dispatch(env: *mut sys::emacs_env, nargs: isize, args: *mut Value, data: *mut c_void) -> Value {
    let env = Env(env);
    let count = usize::try_from(nargs).unwrap_or(0);
    // SAFETY: Emacs passes `nargs` values, and `data` is the `&'static
    // Primitive` that `defun` gave it.
    let (args, primitive) = unsafe {
        let args = if count == 0 { &[][..] } else { std::slice::from_raw_parts(args, count) };
        (args, *data.cast::<Primitive>())
    };
    let result = catch_unwind(AssertUnwindSafe(|| primitive(&env, args)))
        .unwrap_or_else(|_| Err(env.error("the document module panicked")));
    // With an exit pending Emacs ignores what is returned.
    result.unwrap_or(ptr::null_mut())
}

/// What `emacs_module_init` returns for success.
pub const INIT_OK: c_int = 0;
