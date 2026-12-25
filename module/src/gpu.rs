//! The GPU path: Romacs's wgpu document renderer drawing into an egfx child
//! window. egfx (https://github.com/emacs-gfx/egfx) hosts an OS window over an
//! Emacs window and hands this module its raw handle through its provider
//! ABI (`egfx_abi.h`); nothing is linked against egfx.
//!
//! What runs where: the page pictures the engine renders are uploaded once as
//! textures, and every scroll, zoom and selection is a handful of textured
//! quads drawn straight to the window's swapchain by a render thread of its
//! own, as in Romacs. Emacs's thread only sends commands. The pointer reaches
//! the store from egfx's input callback, without a trip through Lisp.

use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_void};
use std::sync::{Condvar, Mutex, Once, OnceLock, PoisonError};
use std::time::Duration;

use bytemuck::{Pod, Zeroable};
use raw_window_handle::{RawDisplayHandle, RawWindowHandle, WaylandDisplayHandle, WaylandWindowHandle, XlibDisplayHandle, XlibWindowHandle};

use crate::protocol::{DocumentChange, DocumentEvent};
use crate::view::{DocumentDraw, DocumentGpuHost, PageKey};

#[allow(non_camel_case_types, non_upper_case_globals, non_snake_case, dead_code, clippy::all, clippy::pedantic)]
mod abi {
    include!(concat!(env!("OUT_DIR"), "/egfx.rs"));
}
use abi::{egfx_host_api_t, egfx_input_event_t, egfx_provider_vtable_t, egfx_surface_t};

const PAGE_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8UnormSrgb;
const QUAD: u32 = 6;
/// Pixels one wheel notch moves a page.
const WHEEL_NOTCH: f32 = 96.0;

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
struct Vertex {
    position: [f32; 2],
    uv: [f32; 2],
    color: [f32; 4],
}

const ATTRIBUTES: [wgpu::VertexAttribute; 3] = wgpu::vertex_attr_array![0 => Float32x2, 1 => Float32x2, 2 => Float32x4];

const SHADER: &str = r"
struct VertexInput {
    @location(0) position: vec2<f32>,
    @location(1) uv: vec2<f32>,
    @location(2) color: vec4<f32>,
}
struct VertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
}
@group(0) @binding(0) var page: texture_2d<f32>;
@group(0) @binding(1) var page_sampler: sampler;
@vertex
fn vs_main(in: VertexInput) -> VertexOutput {
    var out: VertexOutput;
    out.clip_position = vec4<f32>(in.position, 0.0, 1.0);
    out.uv = in.uv;
    out.color = in.color;
    return out;
}
@fragment
fn fs_page(in: VertexOutput) -> @location(0) vec4<f32> {
    return vec4<f32>(textureSample(page, page_sampler, in.uv).rgb, 1.0);
}
@fragment
fn fs_tint(in: VertexOutput) -> @location(0) vec4<f32> {
    return in.color;
}
";

struct Pipelines {
    page: wgpu::RenderPipeline,
    tint: wgpu::RenderPipeline,
}

struct Shared {
    instance: wgpu::Instance,
    adapter: wgpu::Adapter,
    device: wgpu::Device,
    queue: wgpu::Queue,
    layout: wgpu::BindGroupLayout,
    sampler: wgpu::Sampler,
    pipelines: HashMap<wgpu::TextureFormat, Pipelines>,
}

/// Where a view's events go: its egfx surface.
#[derive(Clone, Copy)]
struct Emitter {
    host: *const egfx_host_api_t,
    surf: *mut egfx_surface_t,
}

// SAFETY: egfx's host API is thread-safe by contract, and the surface outlives
// its view (the provider frees the view before egfx frees the surface).
unsafe impl Send for Emitter {}

struct Target {
    window: Native,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    pages: HashMap<PageKey, wgpu::BindGroup>,
    emitter: Emitter,
}

/// The views that draw to egfx windows.
#[derive(Default)]
pub struct Gpu {
    shared: Option<Shared>,
    targets: HashMap<u32, Target>,
}

fn linear(channel: f32) -> f32 {
    if channel <= 0.040_45 { channel / 12.92 } else { ((channel + 0.055) / 1.055).powf(2.4) }
}

fn quad(rect: [f32; 4], size: (u32, u32), color: [f32; 4]) -> [Vertex; 6] {
    #[expect(clippy::cast_precision_loss, reason = "surface edges are far below 2^24")]
    let (width, height) = (size.0.max(1) as f32, size.1.max(1) as f32);
    let [x0, y0, x1, y1] = rect;
    let corner = |px: f32, py: f32, u: f32, v: f32| Vertex {
        position: [px / width * 2.0 - 1.0, 1.0 - py / height * 2.0],
        uv: [u, v],
        color,
    };
    let (tl, tr, br, bl) = (corner(x0, y0, 0.0, 0.0), corner(x1, y0, 1.0, 0.0), corner(x1, y1, 1.0, 1.0), corner(x0, y1, 0.0, 1.0));
    [tl, tr, br, tl, br, bl]
}

fn pipeline(shared: &Shared, layout: &wgpu::PipelineLayout, shader: &wgpu::ShaderModule, entry: &str, format: wgpu::TextureFormat, blend: Option<wgpu::BlendState>) -> wgpu::RenderPipeline {
    shared.device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("document pipeline"),
        layout: Some(layout),
        vertex: wgpu::VertexState {
            module: shader,
            entry_point: Some("vs_main"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[Some(wgpu::VertexBufferLayout {
                array_stride: size_of::<Vertex>() as wgpu::BufferAddress,
                step_mode: wgpu::VertexStepMode::Vertex,
                attributes: &ATTRIBUTES,
            })],
        },
        fragment: Some(wgpu::FragmentState {
            module: shader,
            entry_point: Some(entry),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(wgpu::ColorTargetState { format, blend, write_mask: wgpu::ColorWrites::ALL })],
        }),
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        multiview_mask: None,
        cache: None,
    })
}

impl Shared {
    fn pipelines(&mut self, format: wgpu::TextureFormat) -> &Pipelines {
        if !self.pipelines.contains_key(&format) {
            let shader = self.device.create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("document shader"),
                source: wgpu::ShaderSource::Wgsl(SHADER.into()),
            });
            let make = |groups: &[Option<&wgpu::BindGroupLayout>]| {
                self.device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                    label: Some("document pipeline layout"),
                    bind_group_layouts: groups,
                    immediate_size: 0,
                })
            };
            let (page_layout, tint_layout) = (make(&[Some(&self.layout)]), make(&[]));
            let built = Pipelines {
                page: pipeline(self, &page_layout, &shader, "fs_page", format, None),
                tint: pipeline(self, &tint_layout, &shader, "fs_tint", format, Some(wgpu::BlendState::ALPHA_BLENDING)),
            };
            self.pipelines.insert(format, built);
        }
        &self.pipelines[&format]
    }
}

/// The address of `name` among the libraries Emacs has loaded, or null. Only
/// Unix Emacs has the GTK and Xlib this looks for.
#[cfg(unix)]
fn lookup(name: &CStr) -> *mut c_void {
    unsafe extern "C" {
        fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
    }
    // SAFETY: RTLD_DEFAULT (null) looks the name up in the loaded libraries.
    unsafe { dlsym(std::ptr::null_mut(), name.as_ptr()) }
}

#[cfg(not(unix))]
fn lookup(_name: &CStr) -> *mut c_void {
    std::ptr::null_mut()
}

/// The X11 window under a GTK widget of the running Emacs. egfx's native
/// container is a GTK widget over the Emacs window, so its X window is found
/// through the GTK and GDK Emacs itself has loaded.
fn gtk_x11_window(widget: *mut c_void) -> Result<Native, String> {
    fn symbol(name: &CStr) -> Result<*mut c_void, String> {
        let found = lookup(name);
        if found.is_null() { Err(format!("{} not found: Emacs is not a GTK3 build on X11", name.to_string_lossy())) } else { Ok(found) }
    }
    type Get = unsafe extern "C" fn(*mut c_void) -> *mut c_void;
    type Xid = unsafe extern "C" fn(*mut c_void) -> std::os::raw::c_ulong;
    // SAFETY: these are the GTK 3 and GDK 3 functions of those names.
    let (get_window, get_display, get_xdisplay, get_xid) = unsafe {
        (
            std::mem::transmute::<*mut c_void, Get>(symbol(c"gtk_widget_get_window")?),
            std::mem::transmute::<*mut c_void, Get>(symbol(c"gdk_window_get_display")?),
            std::mem::transmute::<*mut c_void, Get>(symbol(c"gdk_x11_display_get_xdisplay")?),
            std::mem::transmute::<*mut c_void, Xid>(symbol(c"gdk_x11_window_get_xid")?),
        )
    };
    // SAFETY: `widget` is egfx's live GtkWidget, and the calls run on the
    // thread that owns it (Emacs's).
    unsafe {
        let window = get_window(widget);
        if window.is_null() {
            return Err("the window is not shown yet".into());
        }
        let display = get_xdisplay(get_display(window));
        let xid = get_xid(window);
        if display.is_null() || xid == 0 {
            return Err("the window has no X window".into());
        }
        Ok(Native::X11 { display, window: xid })
    }
}

/// Where a GTK widget's pointer events go: the provider.
///
/// egfx's container is a GtkEventBox that takes buttons and does not pass
/// them on, so the provider listens itself, on Emacs's thread, as GTK calls.
mod pointer {
    use super::{CStr, Provider, c_void, lookup, state};
    use std::sync::PoisonError;

    type Connect = unsafe extern "C" fn(*mut c_void, *const std::os::raw::c_char, *mut c_void, *mut c_void, *mut c_void, u32) -> std::os::raw::c_ulong;
    type AddEvents = unsafe extern "C" fn(*mut c_void, i32);
    type Parent = unsafe extern "C" fn(*mut c_void) -> *mut c_void;
    type Disconnect = unsafe extern "C" fn(*mut c_void, *mut c_void);

    const MOTION: i32 = 1 << 2 | 1 << 4;
    const PRESS_RELEASE: i32 = 1 << 8 | 1 << 9;

    fn symbol<T: Copy>(name: &CStr) -> Option<T> {
        let found = lookup(name);
        // SAFETY: callers name GTK functions with the types above, and a function pointer has the size of a data pointer here.
        (!found.is_null()).then(|| unsafe { std::mem::transmute_copy::<*mut c_void, T>(&found) })
    }

    /// The widget with the X window under `box_`: its parent, the event box.
    fn frame(box_: *mut c_void) -> *mut c_void {
        let parent = symbol::<Parent>(c"gtk_widget_get_parent");
        // SAFETY: a live GtkWidget on its own thread.
        parent.map_or(box_, |get| unsafe { let p = get(box_); if p.is_null() { box_ } else { p } })
    }

    /// GdkEventButton and GdkEventMotion both hold x and y after the window,
    /// send_event and time: at 24 and 32.
    unsafe extern "C" fn event(_widget: *mut c_void, ev: *mut c_void, user: *mut c_void) -> i32 {
        // SAFETY: `user` is the provider connected with, alive until `disconnect`; `ev` is a GdkEvent.
        let (p, kind, x, y, button) = unsafe {
            let p = &*user.cast::<Provider>();
            let base = ev.cast::<u8>();
            (p, *base.cast::<i32>(), *base.add(24).cast::<f64>(), *base.add(32).cast::<f64>(), *base.add(52).cast::<u32>())
        };
        let Some(id) = *p.view.lock().unwrap_or_else(PoisonError::into_inner) else { return 0 };
        let st = state(p);
        #[expect(clippy::cast_possible_truncation, reason = "a pointer position in 0..1")]
        let at = (((x * st.scale) / f64::from(st.phys_w.max(1))) as f32, ((y * st.scale) / f64::from(st.phys_h.max(1))) as f32);
        let mut session = crate::primitives::session();
        // GDK_MOTION_NOTIFY 3, GDK_BUTTON_PRESS 4, GDK_BUTTON_RELEASE 7.
        match kind {
            4 if button == 1 => session.store.press(id, at),
            3 => {
                session.store.motion(id, at);
            }
            7 if button == 1 => session.store.release(id),
            _ => return 0,
        }
        drop(session);
        super::wake();
        1
    }

    pub fn connect(provider: *mut c_void, widget: *mut c_void) {
        let (Some(connect), Some(add)) = (symbol::<Connect>(c"g_signal_connect_data"), symbol::<AddEvents>(c"gtk_widget_add_events")) else { return };
        let frame = frame(widget);
        // SAFETY: GTK calls on a live widget, from Emacs's thread; `event` has the handler's signature.
        unsafe {
            add(frame, MOTION | PRESS_RELEASE);
            for name in [c"button-press-event", c"button-release-event", c"motion-notify-event"] {
                connect(frame, name.as_ptr(), event as *mut c_void, provider, std::ptr::null_mut(), 0);
            }
        }
    }

    pub fn disconnect(provider: *mut c_void, widget: *mut c_void) {
        let Some(off) = symbol::<Disconnect>(c"g_signal_handlers_disconnect_by_data") else { return };
        // SAFETY: the widget outlives the provider (egfx destroys the provider first).
        unsafe { off(frame(widget), provider) };
    }
}

/// A native window to draw to: an X11 window, or the Wayland surface egfx made.
#[derive(Clone, Copy)]
enum Native {
    X11 { display: *mut c_void, window: std::os::raw::c_ulong },
    Wayland { display: *mut c_void, surface: *mut c_void },
}

// SAFETY: an X display pointer and window id (Xlib is used from several
// threads here, which GDK, Emacs's toolkit, enables with XInitThreads), or a
// Wayland display and surface that egfx keeps alive and only passes on.
unsafe impl Send for Native {}

impl Native {
    /// The window's size right now, which is what a swapchain must match.
    /// X11 is asked; a Wayland surface's size is what egfx's host has laid out.
    fn size(self, emitter: Emitter) -> Option<(u32, u32)> {
        match self {
            Self::X11 { display, window } => {
                type GetGeometry = unsafe extern "C" fn(*mut c_void, std::os::raw::c_ulong, *mut std::os::raw::c_ulong, *mut i32, *mut i32, *mut u32, *mut u32, *mut u32, *mut u32) -> i32;
                // libX11's XGetGeometry, which the display's owner has loaded.
                let get = lookup(c"XGetGeometry");
                if get.is_null() {
                    return None;
                }
                // SAFETY: that symbol has this signature; the outputs are locals.
                unsafe {
                    let get = std::mem::transmute::<*mut c_void, GetGeometry>(get);
                    let (mut root, mut x, mut y, mut w, mut h, mut border, mut depth) = (0, 0, 0, 0, 0, 0, 0);
                    (get(display, window, &raw mut root, &raw mut x, &raw mut y, &raw mut w, &raw mut h, &raw mut border, &raw mut depth) != 0 && w > 0 && h > 0).then_some((w, h))
                }
            }
            Self::Wayland { .. } => {
                // SAFETY: plain-old-data out parameter, filled by the host, which is live.
                let mut st: abi::egfx_surface_state_t = unsafe { std::mem::zeroed() };
                // SAFETY: the host and surface outlive the view.
                unsafe {
                    if let Some(get) = (*emitter.host).get_surface_state {
                        get(emitter.surf, &raw mut st);
                    }
                }
                (st.phys_w > 0 && st.phys_h > 0).then(|| (u32::try_from(st.phys_w).unwrap_or(1), u32::try_from(st.phys_h).unwrap_or(1)))
            }
        }
    }

    /// The handles `wgpu` makes a surface of.
    fn raw(self) -> Result<(RawDisplayHandle, RawWindowHandle), String> {
        match self {
            Self::X11 { display, window } => {
                let display = std::ptr::NonNull::new(display).ok_or("egfx gave no X display")?;
                Ok((RawDisplayHandle::Xlib(XlibDisplayHandle::new(Some(display), 0)), RawWindowHandle::Xlib(XlibWindowHandle::new(window))))
            }
            Self::Wayland { display, surface } => {
                let display = std::ptr::NonNull::new(display).ok_or("egfx gave no Wayland display")?;
                let surface = std::ptr::NonNull::new(surface).ok_or("egfx gave no Wayland surface")?;
                Ok((RawDisplayHandle::Wayland(WaylandDisplayHandle::new(display)), RawWindowHandle::Wayland(WaylandWindowHandle::new(surface))))
            }
        }
    }
}

impl Gpu {
    #[must_use]
    pub fn owns(&self, id: u32) -> bool {
        self.targets.contains_key(&id)
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.targets.is_empty()
    }

    fn bind(&mut self, id: u32, window: Native, size_px: (u32, u32), emitter: Emitter) -> Result<(), String> {
        let (raw_display, raw_window) = window.raw()?;
        if self.shared.is_none() {
            let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
            self.shared = Some(Self::start(instance, raw_display, raw_window)?);
        }
        let shared = self.shared.as_ref().ok_or("no GPU")?;
        // SAFETY: egfx keeps the window alive until the provider's destroy,
        // which frees this view first.
        let surface = unsafe {
            shared.instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle {
                raw_display_handle: Some(raw_display),
                raw_window_handle: raw_window,
            })
        }
        .map_err(|e| format!("window surface: {e}"))?;
        let caps = surface.get_capabilities(&shared.adapter);
        let format = caps.formats.iter().copied().find(wgpu::TextureFormat::is_srgb).or_else(|| caps.formats.first().copied()).ok_or("surface has no formats")?;
        let present_mode = [wgpu::PresentMode::Mailbox, wgpu::PresentMode::Immediate, wgpu::PresentMode::Fifo]
            .into_iter()
            .find(|m| caps.present_modes.contains(m))
            .unwrap_or(wgpu::PresentMode::Fifo);
        let alpha_mode = caps.alpha_modes.first().copied().unwrap_or(wgpu::CompositeAlphaMode::Auto);
        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format,
            width: size_px.0.max(1),
            height: size_px.1.max(1),
            present_mode,
            desired_maximum_frame_latency: 2,
            alpha_mode,
            view_formats: vec![],
            color_space: wgpu::SurfaceColorSpace::Auto,
        };
        surface.configure(&shared.device, &config);
        self.targets.insert(id, Target { window, surface, config, pages: HashMap::new(), emitter });
        Ok(())
    }

    /// The device, made against the first window's adapter.
    fn start(instance: wgpu::Instance, display: RawDisplayHandle, window: RawWindowHandle) -> Result<Shared, String> {
        // SAFETY: the handles are egfx's live window, as in `bind`.
        let probe = unsafe {
            instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::RawHandle { raw_display_handle: Some(display), raw_window_handle: window })
        }
        .map_err(|e| format!("window surface: {e}"))?;
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: Some(&probe),
            force_fallback_adapter: false,
            apply_limit_buckets: false,
        }))
        .map_err(|e| format!("no GPU adapter: {e}"))?;
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor::default())).map_err(|e| format!("GPU device: {e}"))?;
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("document page"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("document sampler"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::MipmapFilterMode::Linear,
            ..Default::default()
        });
        Ok(Shared { instance, adapter, device, queue, layout, sampler, pipelines: HashMap::new() })
    }

    /// Tell view `id`'s Lisp side what happened to it.
    pub fn emit(&self, id: u32, event: &DocumentEvent) {
        if let Some(target) = self.targets.get(&id) {
            emit(target.emitter, id, event);
        }
    }
}

impl DocumentGpuHost for Gpu {
    fn document_target(&mut self, id: u32, logical: (u32, u32), scale: f32) -> Result<(u32, u32), String> {
        let shared = self.shared.as_ref().ok_or("no GPU")?;
        let target = self.targets.get_mut(&id).ok_or_else(|| format!("document surface {id} has no window"))?;
        let max = shared.device.limits().max_texture_dimension_2d;
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a window's size in device pixels")]
        let size = ((logical.0 as f32 * scale).round().max(1.0) as u32, (logical.1 as f32 * scale).round().max(1.0) as u32);
        // The swapchain must be the window's real size, whatever the store thinks.
        let size = target.window.size(target.emitter).unwrap_or(size);
        let size = (size.0.min(max), size.1.min(max));
        if (target.config.width, target.config.height) != size {
            target.config.width = size.0;
            target.config.height = size.1;
            target.surface.configure(&shared.device, &target.config);
        }
        Ok(size)
    }

    fn document_page_upload(&mut self, id: u32, key: PageKey, width: u32, height: u32, rgba: &[u8]) -> Result<(), String> {
        let shared = self.shared.as_ref().ok_or("no GPU")?;
        let target = self.targets.get_mut(&id).ok_or_else(|| format!("document surface {id} has no window"))?;
        let max = shared.device.limits().max_texture_dimension_2d;
        if width == 0 || height == 0 || width > max || height > max || rgba.len() != width as usize * height as usize * 4 {
            return Err(format!("document page {width}x{height} cannot be uploaded"));
        }
        let texture = shared.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("document page"),
            size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: PAGE_FORMAT,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        shared.queue.write_texture(
            texture.as_image_copy(),
            rgba,
            wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(width * 4), rows_per_image: Some(height) },
            texture.size(),
        );
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        let group = shared.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("document page"),
            layout: &shared.layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(&view) },
                wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::Sampler(&shared.sampler) },
            ],
        });
        target.pages.insert(key, group);
        Ok(())
    }

    fn document_page_drop(&mut self, id: u32, key: PageKey) {
        if let Some(target) = self.targets.get_mut(&id) {
            target.pages.remove(&key);
        }
    }

    fn document_draw(&mut self, id: u32, draw: &DocumentDraw) -> Result<(), String> {
        let started = std::time::Instant::now();
        let drawn = self.draw(id, draw);
        trace(started.elapsed());
        if drawn.is_err() {
            self.resync(id);
        }
        drawn
    }

    fn document_free(&mut self, id: u32) {
        self.targets.remove(&id);
    }
}

/// With DOCUMENTS_TRACE set, report the mean cost of a draw every 50 draws.
fn trace(took: Duration) {
    use std::sync::atomic::{AtomicU64, Ordering};
    static ON: OnceLock<bool> = OnceLock::new();
    static TOTAL: AtomicU64 = AtomicU64::new(0);
    static COUNT: AtomicU64 = AtomicU64::new(0);
    if !*ON.get_or_init(|| std::env::var_os("DOCUMENTS_TRACE").is_some()) {
        return;
    }
    let total = TOTAL.fetch_add(u64::try_from(took.as_micros()).unwrap_or(0), Ordering::Relaxed);
    let count = COUNT.fetch_add(1, Ordering::Relaxed) + 1;
    if count % 50 == 0 {
        eprintln!("documents: {count} draws, mean {} us (CPU side of draw + present)", total / count);
    }
}

impl Gpu {
    /// After a failed draw: make the swapchain the window's size again.
    fn resync(&mut self, id: u32) {
        let (Some(shared), Some(target)) = (self.shared.as_ref(), self.targets.get_mut(&id)) else { return };
        if let Some((w, h)) = target.window.size(target.emitter) {
            target.config.width = w;
            target.config.height = h;
            target.surface.configure(&shared.device, &target.config);
        }
    }

    fn draw(&mut self, id: u32, draw: &DocumentDraw) -> Result<(), String> {
        let shared = self.shared.as_mut().ok_or("no GPU")?;
        let format = self.targets.get(&id).ok_or_else(|| format!("document surface {id} has no window"))?.config.format;
        shared.pipelines(format);
        let shared = &*shared;
        let target = &self.targets[&id];
        let size = (target.config.width, target.config.height);

        let mut vertices = Vec::new();
        let mut groups = Vec::new();
        for placed in &draw.pages {
            if let Some(group) = target.pages.get(&placed.key) {
                vertices.extend(quad(placed.rect, size, [0.0; 4]));
                groups.push(group);
            }
        }
        for tint in &draw.tints {
            let [r, g, b, a] = tint.color;
            vertices.extend(quad(tint.rect, size, [linear(r), linear(g), linear(b), a]));
        }
        let tints = u32::try_from(draw.tints.len()).map_err(|_| "too many tints")?;

        let frame = match target.surface.get_current_texture() {
            wgpu::CurrentSurfaceTexture::Success(frame) | wgpu::CurrentSurfaceTexture::Suboptimal(frame) => frame,
            // Outdated, lost, occluded or timed out: reconfigure and draw next tick.
            other => {
                let why = match other {
                    wgpu::CurrentSurfaceTexture::Timeout => "timeout",
                    wgpu::CurrentSurfaceTexture::Occluded => "occluded",
                    wgpu::CurrentSurfaceTexture::Outdated => "outdated",
                    wgpu::CurrentSurfaceTexture::Lost => "lost",
                    _ => "unavailable",
                };
                return Err(format!("window surface {why} (configured {}x{})", target.config.width, target.config.height));
            }
        };
        let view = frame.texture.create_view(&wgpu::TextureViewDescriptor::default());
        let buffer = (!vertices.is_empty()).then(|| {
            let bytes: &[u8] = bytemuck::cast_slice(&vertices);
            let buffer = shared.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("document vertices"),
                size: bytes.len() as wgpu::BufferAddress,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            shared.queue.write_buffer(&buffer, 0, bytes);
            buffer
        });
        let [r, g, b] = draw.background;
        let mut encoder = shared.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("document draw") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("document pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color { r: f64::from(linear(r)), g: f64::from(linear(g)), b: f64::from(linear(b)), a: 1.0 }),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
                multiview_mask: None,
            });
            if let Some(buffer) = &buffer {
                let pipelines = &shared.pipelines[&format];
                pass.set_vertex_buffer(0, buffer.slice(..));
                pass.set_pipeline(&pipelines.page);
                let mut first = 0;
                for group in &groups {
                    pass.set_bind_group(0, *group, &[]);
                    pass.draw(first..first + QUAD, 0..1);
                    first += QUAD;
                }
                if tints > 0 {
                    pass.set_pipeline(&pipelines.tint);
                    pass.draw(first..first + QUAD * tints, 0..1);
                }
            }
        }
        shared.queue.submit(Some(encoder.finish()));
        shared.queue.present(frame);
        Ok(())
    }
}

// ---------------------------------------------------------------- events

fn quoted(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        if c == '"' || c == '\\' {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
    out
}

fn optional<T: std::fmt::Display>(value: Option<T>) -> String {
    value.map_or_else(|| "nil".into(), |v| v.to_string())
}

/// An event as the Lisp plist `documents-view--egfx-event` reads.
fn sexp(id: u32, event: &DocumentEvent) -> String {
    let body = match event {
        DocumentEvent::Ready { pages } => format!(":pages {pages}"),
        DocumentEvent::Failed { error, password } => format!(":error {} :password {}", quoted(error), if *password { "t" } else { "nil" }),
        DocumentEvent::Moved(p) => format!(":page {} :top {:?} :scale {:?}", p.page, p.top, p.scale),
        DocumentEvent::Link { page, y, uri } => format!(":page {} :y {} :uri {}", optional(*page), y.map_or_else(|| "nil".into(), |y| format!("{y:?}")), uri.as_deref().map_or_else(|| "nil".into(), quoted)),
        DocumentEvent::Selected { page, text, rects } => {
            let rects: Vec<String> = rects.iter().map(|r| format!("({:?} {:?} {:?} {:?})", r[0], r[1], r[2], r[3])).collect();
            format!(":page {page} :text {} :rects ({})", quoted(text), rects.join(" "))
        }
    };
    format!("({id} {} ({body}))", event.kind())
}

fn emit(emitter: Emitter, id: u32, event: &DocumentEvent) {
    let text = sexp(id, event);
    let key = c"sexp";
    let value = abi::egfx_val_t {
        kind: abi::EGFX_VAL_STRING,
        owned: false,
        as_: abi::egfx_val_t__bindgen_ty_1 { str_: abi::egfx_val_t__bindgen_ty_1__bindgen_ty_1 { ptr: text.as_ptr().cast::<c_char>(), len: text.len() } },
    };
    let field = abi::egfx_kv_t { key: key.as_ptr(), value };
    // SAFETY: the host API outlives the surface; the event is copied by egfx.
    unsafe {
        if let Some(emit) = (*emitter.host).emit_event {
            emit(emitter.surf, c"doc".as_ptr(), &raw const field, 1);
        }
    }
}

// ---------------------------------------------------------------- render thread

fn wake_state() -> &'static (Mutex<bool>, Condvar) {
    static WAKE: OnceLock<(Mutex<bool>, Condvar)> = OnceLock::new();
    WAKE.get_or_init(|| (Mutex::new(false), Condvar::new()))
}

/// Ask the render thread to look at the views now.
pub fn wake() {
    let (flag, signal) = wake_state();
    *flag.lock().unwrap_or_else(PoisonError::into_inner) = true;
    signal.notify_one();
}

fn ensure_thread() {
    static START: Once = Once::new();
    START.call_once(|| {
        let spawned = std::thread::Builder::new().name("documents-gpu".into()).spawn(|| {
            loop {
                let busy = {
                    let mut session = crate::primitives::session();
                    !session.gpu.is_empty() && session.tick().busy
                };
                let (flag, signal) = wake_state();
                let mut woken = flag.lock().unwrap_or_else(PoisonError::into_inner);
                if busy {
                    drop(woken);
                    std::thread::sleep(Duration::from_millis(3));
                } else if !*woken {
                    woken = signal.wait_timeout(woken, Duration::from_millis(100)).unwrap_or_else(PoisonError::into_inner).0;
                    *woken = false;
                } else {
                    *woken = false;
                }
            }
        });
        if let Err(e) = spawned {
            eprintln!("documents: no render thread: {e}");
        }
    });
}

// ---------------------------------------------------------------- provider

struct Provider {
    host: *const egfx_host_api_t,
    surf: *mut egfx_surface_t,
    view: Mutex<Option<u32>>,
    /// The GTK widget whose pointer events were connected, if any.
    widget: Mutex<usize>,
}

fn state(p: &Provider) -> abi::egfx_surface_state_t {
    // SAFETY: plain-old-data out parameter, filled by the host.
    let mut st: abi::egfx_surface_state_t = unsafe { std::mem::zeroed() };
    // SAFETY: the host and surface are live for the provider's life.
    unsafe {
        if let Some(get) = (*p.host).get_surface_state {
            get(p.surf, &raw mut st);
        }
    }
    st
}

unsafe extern "C" fn create(surf: *mut egfx_surface_t, host: *const egfx_host_api_t, _gpu: *const abi::egfx_gpu_desc_t, _args: *const c_char) -> *mut c_void {
    ensure_thread();
    Box::into_raw(Box::new(Provider { host, surf, view: Mutex::new(None), widget: Mutex::new(0) })).cast()
}

unsafe extern "C" fn resize(user: *mut c_void, _w: i32, _h: i32, scale: f64) {
    // SAFETY: `user` is the Box made by `create`.
    let p = unsafe { &*user.cast::<Provider>() };
    let Some(id) = *p.view.lock().unwrap_or_else(PoisonError::into_inner) else { return };
    let st = state(p);
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "window sizes")]
    let (w, h) = ((f64::from(st.phys_w) / scale).round().max(1.0) as u32, (f64::from(st.phys_h) / scale).round().max(1.0) as u32);
    {
        let mut session = crate::primitives::session();
        #[expect(clippy::cast_possible_truncation, reason = "a scale")]
        session.store.set_scale(scale as f32);
        session.update(id, DocumentChange::Resize { width: w, height: h });
    }
    wake();
}

unsafe extern "C" fn on_input(user: *mut c_void, ev: *const egfx_input_event_t) {
    // SAFETY: `user` is the Box made by `create`; `ev` is valid for the call.
    let (p, ev) = unsafe { (&*user.cast::<Provider>(), &*ev) };
    let Some(id) = *p.view.lock().unwrap_or_else(PoisonError::into_inner) else { return };
    let st = state(p);
    if std::env::var_os("DOCUMENTS_TRACE").is_some() && ev.type_ != abi::EGFX_EV_POINTER_MOVE {
        eprintln!("documents: input type {} code {} at {},{} d {},{} phase {} (window {}x{} scale {})", ev.type_, ev.code, ev.x, ev.y, ev.dx, ev.dy, ev.phase, st.phys_w, st.phys_h, st.scale);
    }
    #[expect(clippy::cast_possible_truncation, reason = "a pointer position in 0..1")]
    let across = |x: f64, y: f64| (((x * st.scale) / f64::from(st.phys_w.max(1))) as f32, ((y * st.scale) / f64::from(st.phys_h.max(1))) as f32);
    let mut session = crate::primitives::session();
    match ev.type_ {
        abi::EGFX_EV_POINTER_DOWN if ev.code == 1 => {
            let at = across(ev.x, ev.y);
            session.store.press(id, at);
        }
        abi::EGFX_EV_POINTER_MOVE => {
            let at = across(ev.x, ev.y);
            session.store.motion(id, at);
        }
        abi::EGFX_EV_POINTER_UP if ev.code == 1 => session.store.release(id),
        #[expect(clippy::cast_possible_truncation, reason = "a wheel delta")]
        abi::EGFX_EV_WHEEL => session.store.wheel(id, -(ev.dy as f32) * WHEEL_NOTCH),
        _ => return,
    }
    drop(session);
    wake();
}

unsafe extern "C" fn destroy(user: *mut c_void) {
    // SAFETY: `user` is the Box made by `create`, freed once here.
    let p = unsafe { Box::from_raw(user.cast::<Provider>()) };
    let widget = *p.widget.lock().unwrap_or_else(PoisonError::into_inner);
    if widget != 0 {
        pointer::disconnect(user, widget as *mut c_void);
    }
    if let Some(id) = p.view.lock().unwrap_or_else(PoisonError::into_inner).take() {
        crate::primitives::session().free(id);
    }
}

fn set_int(out: *mut abi::egfx_val_t, n: i64) {
    if out.is_null() {
        return;
    }
    // SAFETY: a valid out parameter from egfx.
    unsafe {
        (*out).kind = abi::EGFX_VAL_INT;
        (*out).owned = false;
        (*out).as_.i = n;
    }
}

fn fail(buf: *mut c_char, cap: usize, message: &str) -> bool {
    if !buf.is_null() && cap > 0 {
        let n = message.len().min(cap - 1);
        // SAFETY: `buf` has `cap` bytes.
        unsafe {
            std::ptr::copy_nonoverlapping(message.as_ptr(), buf.cast::<u8>(), n);
            *buf.add(n) = 0;
        }
    }
    false
}

/// `(egfx-native-call CANVAS "open" PATH PASSWORD)` makes the view and answers
/// its id; `"close"` lets go of it.
unsafe extern "C" fn call(user: *mut c_void, method: *const c_char, args: *const abi::egfx_val_t, nargs: usize, out: *mut abi::egfx_val_t, err: *mut c_char, cap: usize) -> bool {
    // SAFETY: `user` is the Box made by `create`; the strings are NUL-terminated.
    let (p, method) = unsafe { (&*user.cast::<Provider>(), CStr::from_ptr(method).to_string_lossy().into_owned()) };
    let text = |i: usize| -> Option<String> {
        if i >= nargs {
            return None;
        }
        // SAFETY: `args` has `nargs` values; a string's pointer and length are valid.
        unsafe {
            let v = &*args.add(i);
            (v.kind == abi::EGFX_VAL_STRING).then(|| String::from_utf8_lossy(std::slice::from_raw_parts(v.as_.str_.ptr.cast::<u8>(), v.as_.str_.len)).into_owned())
        }
    };
    let mut slot = p.view.lock().unwrap_or_else(PoisonError::into_inner);
    match method.as_str() {
        "open" => {
            if slot.is_some() {
                return fail(err, cap, "this canvas already shows a document");
            }
            let Some(path) = text(0) else { return fail(err, cap, "open needs a path") };
            let mut window: abi::egfx_raw_window_handle_t = unsafe { std::mem::zeroed() };
            // SAFETY: host API calls with live pointers.
            let got = unsafe { (*p.host).get_raw_handle.is_some_and(|get| get(p.surf, &raw mut window)) };
            if !got {
                return fail(err, cap, "no native window from egfx");
            }
            // SAFETY: the arm read is the one the platform field names.
            let found = unsafe {
                match window.platform {
                    abi::EGFX_PLATFORM_X11 => Ok(Native::X11 { display: window.handle.x11.display, window: window.handle.x11.window }),
                    abi::EGFX_PLATFORM_WAYLAND => Ok(Native::Wayland { display: window.handle.wayland.wl_display, surface: window.handle.wayland.wl_surface }),
                    abi::EGFX_PLATFORM_GTK => gtk_x11_window(window.handle.gtk.gtk_widget),
                    _ => Err("the GPU document view needs X11 or Wayland".to_owned()),
                }
            };
            let native = match found {
                Ok(x) => x,
                Err(e) => return fail(err, cap, &e),
            };
            let st = state(p);
            let scale = if st.scale > 0.0 { st.scale } else { 1.0 };
            #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "window sizes")]
            let logical = ((f64::from(st.phys_w) / scale).round().max(1.0) as u32, (f64::from(st.phys_h) / scale).round().max(1.0) as u32);
            #[expect(clippy::cast_possible_truncation, reason = "a scale")]
            let scale32 = scale as f32;
            let emitter = Emitter { host: p.host, surf: p.surf };
            let mut session = crate::primitives::session();
            let id = session.create(path.into(), text(1), logical, scale32);
            let size_px = (u32::try_from(st.phys_w).unwrap_or(1), u32::try_from(st.phys_h).unwrap_or(1));
            if let Err(e) = session.gpu.bind(id, native, size_px, emitter) {
                session.free(id);
                return fail(err, cap, &e);
            }
            drop(session);
            if window.platform == abi::EGFX_PLATFORM_GTK {
                // SAFETY: the gtk arm is the one this platform names.
                let widget = unsafe { window.handle.gtk.gtk_widget };
                pointer::connect(user, widget);
                *p.widget.lock().unwrap_or_else(PoisonError::into_inner) = widget as usize;
            }
            *slot = Some(id);
            set_int(out, id.into());
            wake();
            true
        }
        "close" => {
            if let Some(id) = slot.take() {
                crate::primitives::session().free(id);
            }
            true
        }
        _ => fail(err, cap, "unknown method"),
    }
}

struct Vtable(egfx_provider_vtable_t);
// SAFETY: immutable function pointers and a static string.
unsafe impl Sync for Vtable {}

static VTABLE: Vtable = Vtable(egfx_provider_vtable_t {
    abi_version: abi::EGFX_ABI_VERSION,
    name: c"romacs-documents".as_ptr(),
    create: Some(create),
    resize: Some(resize),
    render: None,
    grab_rgba: None,
    on_input: Some(on_input),
    destroy: Some(destroy),
    needs_redraw: None,
    call: Some(call),
});

/// Register the provider with egfx, given the pointer `(egfx-abi-handle)`
/// holds. False if egfx's ABI is not the one built against.
///
/// # Safety
/// `host` must be the `egfx_host_api_t` egfx published.
pub unsafe fn register(host: *const egfx_host_api_t) -> bool {
    // SAFETY: per the caller.
    unsafe {
        let Some(host) = host.as_ref() else { return false };
        if host.abi_version != abi::EGFX_ABI_VERSION {
            return false;
        }
        host.register_provider.is_some_and(|register| register(&raw const VTABLE.0))
    }
}
