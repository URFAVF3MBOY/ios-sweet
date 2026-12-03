//! sweetmtl-bridge: plain C functions over metal2vulkan-runtime, for SweetMTL.bundle's Objective-C classes.
//!
//! Every object goes out as an owned pointer (`Box<T>`, freed by its `smtl_*_release`); calls return 0 for
//! success or a negative number, and the last error's text is kept per thread (`smtl_last_error`).
//!
//! The Vulkan driver: iOS has no Vulkan loader, so the runtime is told (DeviceOptions::loader) to open this
//! bundle's own binary, whose exported `vkGetInstanceProcAddr` below hands every request to Turnip's
//! `vk_icdGetInstanceProcAddr` (libvulkan_freedreno.dylib, opened by `smtl_device_new`).

use metal2vulkan_runtime::{BlitCommandEncoder, Buffer, CommandBuffer, CommandQueue, Device, DeviceOptions, ResourceOptions};
use std::cell::RefCell;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::PathBuf;
use std::ptr;
use std::sync::OnceLock;

mod vktrace;
mod render;
mod heap;

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
}

pub(crate) fn fail<E: std::fmt::Display>(what: &str, e: E) -> i32 {
    let text = format!("{what}: {e}");
    trace(&format!("failed: {text}"));
    // A lost device answers nothing again: the window server would keep its last frame (a frozen, half-drawn
    // screen, seen 2026-11-13 opening Control Center). Ending the process lets launchd start a new one.
    if text.contains("device was lost") && std::path::Path::new("/var/local/sweetmtl-clients").exists() {
        trace("the Vulkan device was lost: ending the process so that it starts again");
        std::process::abort();
    }
    LAST_ERROR.with(|l| *l.borrow_mut() = CString::new(text.replace('\0', " ")).unwrap_or_default());
    -1
}

/// The last error of this thread, or "" (valid until the thread's next failing call).
#[no_mangle]
pub extern "C" fn smtl_last_error() -> *const c_char {
    LAST_ERROR.with(|l| l.borrow().as_ptr())
}

/// While /var/local/sweetmtl-trace exists: a line into /var/tmp/sweetmtl-PROGRAM-PID.log (for processes whose
/// stderr and os_log nobody reads, such as the window server). Decided once per process.
pub(crate) fn trace(line: &str) {
    use std::io::Write;
    static FILE: OnceLock<Option<std::sync::Mutex<std::fs::File>>> = OnceLock::new();
    let file = FILE.get_or_init(|| {
        if !std::path::Path::new("/var/local/sweetmtl-trace").exists() {
            return None;
        }
        // SAFETY: getprogname returns this process's NUL-terminated name.
        let me = unsafe { CStr::from_ptr(getprogname()) }.to_string_lossy().into_owned();
        let path = format!("/var/tmp/sweetmtl-{me}-{}.log", std::process::id());
        // the runtime's own notices (why a texture is a shadow, ...) go to stderr, which nobody reads in a daemon:
        // into a file beside the trace
        let err = format!("/var/tmp/sweetmtl-{me}-{}.stderr\0", std::process::id());
        // SAFETY: a NUL-terminated path; the descriptor then stands in for stderr.
        unsafe {
            let fd = libc::open(err.as_ptr() as *const c_char, libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND, 0o644);
            if fd >= 0 {
                libc::dup2(fd, 2);
            }
        }
        std::fs::OpenOptions::new().create(true).append(true).open(path).ok().map(std::sync::Mutex::new)
    });
    if let Some(f) = file {
        if let Ok(mut f) = f.lock() {
            let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
            let _ = writeln!(f, "{t:.3} {line}");
        }
    }
}

/// The caller's stack into the trace file, one frame a line as image + offset (who asked for the device).
fn trace_stack() {
    extern "C" {
        fn backtrace(frames: *mut *mut c_void, size: i32) -> i32;
        fn dladdr(addr: *const c_void, info: *mut DlInfo) -> i32;
    }
    #[repr(C)]
    struct DlInfo {
        fname: *const c_char,
        fbase: *mut c_void,
        sname: *const c_char,
        saddr: *mut c_void,
    }
    let mut frames = [ptr::null_mut::<c_void>(); 48];
    // SAFETY: backtrace fills at most `size` entries of the array.
    let n = unsafe { backtrace(frames.as_mut_ptr(), frames.len() as i32) }.max(0) as usize;
    for (i, &f) in frames[..n].iter().enumerate() {
        let mut info = DlInfo { fname: ptr::null(), fbase: ptr::null_mut(), sname: ptr::null(), saddr: ptr::null_mut() };
        // SAFETY: dladdr writes `info` for an address; the strings it gives live as long as the image.
        let line = if unsafe { dladdr(f, &mut info) } != 0 && !info.fname.is_null() {
            let file = unsafe { CStr::from_ptr(info.fname) }.to_string_lossy();
            let file = file.rsplit('/').next().unwrap_or("").to_string();
            let sym = if info.sname.is_null() { String::new() } else { unsafe { CStr::from_ptr(info.sname) }.to_string_lossy().into_owned() };
            format!("  #{i} {file} +{:#x} {sym}", f as usize - info.fbase as usize)
        } else {
            format!("  #{i} {f:p}")
        };
        trace(&line);
    }
}

/// A line of the Objective-C side into the trace file (see `trace`).
#[no_mangle]
pub unsafe extern "C" fn smtl_trace(line: *const c_char) {
    if !line.is_null() {
        trace(&CStr::from_ptr(line).to_string_lossy());
    }
}

/// SWEETMTL_TIME=1: each timed bridge call prints how long it took (stderr).
pub(crate) fn timed<T>(what: &str, f: impl FnOnce() -> T) -> T {
    static ON: OnceLock<bool> = OnceLock::new();
    if !*ON.get_or_init(|| std::env::var_os("SWEETMTL_TIME").is_some()) {
        return f();
    }
    let t = std::time::Instant::now();
    let r = f();
    eprintln!("sweetmtl: {what} {:.3} ms", t.elapsed().as_secs_f64() * 1000.0);
    r
}

// ---- the Vulkan entry point (this binary acts as the runtime's "loader") ----

type Gipa = unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_void;
static TURNIP_GIPA: OnceLock<usize> = OnceLock::new();
/// Turnip's dlopen handle: sweetdrm's own exports (IOSurface descriptors) are looked up in it.
pub(crate) static TURNIP_HANDLE: OnceLock<usize> = OnceLock::new();

/// Turnip's vk_icdGetInstanceProcAddr, for every instance-level and global request.
#[no_mangle]
pub unsafe extern "C" fn vkGetInstanceProcAddr(instance: *mut c_void, name: *const c_char) -> *mut c_void {
    match TURNIP_GIPA.get() {
        Some(&f) => {
            let f: Gipa = std::mem::transmute(f);
            vktrace::instance_proc(name, f(instance, name))
        }
        None => ptr::null_mut(),
    }
}

fn open_turnip(path: &CStr) -> Result<(), String> {
    if TURNIP_GIPA.get().is_some() {
        return Ok(());
    }
    // SAFETY: plain dlopen/dlsym of a C library path.
    unsafe {
        let h = libc::dlopen(path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
        if h.is_null() {
            let e = libc::dlerror();
            let why = if e.is_null() { "?".into() } else { CStr::from_ptr(e).to_string_lossy().into_owned() };
            return Err(format!("dlopen {}: {why}", path.to_string_lossy()));
        }
        let f = libc::dlsym(h, c"vk_icdGetInstanceProcAddr".as_ptr());
        if f.is_null() {
            return Err(format!("no vk_icdGetInstanceProcAddr in {}", path.to_string_lossy()));
        }
        let _ = TURNIP_GIPA.set(f as usize);
        let _ = TURNIP_HANDLE.set(h as usize);
    }
    Ok(())
}

/// The path of the binary that holds this code (the bundle's executable): the runtime's "loader".
fn own_binary() -> Option<PathBuf> {
    // SAFETY: dladdr on a function of this image.
    unsafe {
        let mut info: libc::Dl_info = std::mem::zeroed();
        if libc::dladdr(vkGetInstanceProcAddr as *const c_void, &mut info) == 0 || info.dli_fname.is_null() {
            return None;
        }
        Some(PathBuf::from(CStr::from_ptr(info.dli_fname).to_string_lossy().into_owned()))
    }
}

// ---- device ----

/// A device on Turnip at `turnip` (the path of libvulkan_freedreno.dylib); `cache` is the shader cache
/// directory or NULL for the runtime's default. NULL on failure (smtl_last_error says why).
#[no_mangle]
pub unsafe extern "C" fn smtl_device_new(turnip: *const c_char, cache: *const c_char) -> *mut Device {
    sweetmtl_add_device_protocols(); // before MTLAddDevice checks the new device (and no load-time hook needed)
    if turnip.is_null() {
        fail("smtl_device_new", "no Turnip path");
        return ptr::null_mut();
    }
    if let Err(e) = open_turnip(CStr::from_ptr(turnip)) {
        fail("smtl_device_new", e);
        return ptr::null_mut();
    }
    let mut options = DeviceOptions::default();
    // /var/local/sweetmtl-lower-worker: render encoder calls lowered to Vulkan on the runtime's own thread
    // instead of inside each call. Measured 2026-11-14 on the window server: its display thread's CPU fell
    // (6.0 -> 4.9 s in 8 s of scrolling) but home-screen swipes dropped from ~56 to ~45 swaps/s (each frame
    // waits for the hand-over before it is submitted), so off by default.
    if std::path::Path::new("/var/local/sweetmtl-lower-worker").exists() {
        options.policy.render_lowering = metal2vulkan::device::RenderLoweringPolicy::Worker;
    }
    options.loader = own_binary();
    if !cache.is_null() {
        options.shader_cache.directory = Some(PathBuf::from(CStr::from_ptr(cache).to_string_lossy().into_owned()));
    } else {
        // a cache of translated shaders and pipelines per program, so that a restarted window server does not
        // compile CoreAnimation's ~140 pipelines again (each 5-360 ms, compiled while it draws)
        let me = CStr::from_ptr(getprogname()).to_string_lossy().into_owned();
        let tmp = std::env::var("TMPDIR").unwrap_or_else(|_| "/var/tmp".into());
        let dir = PathBuf::from(tmp).join(format!("sweetmtl-cache-{me}"));
        if std::fs::create_dir_all(&dir).is_ok() {
            options.shader_cache.directory = Some(dir);
        }
    }
    match Device::system_default_with(&options) {
        Ok(d) => {
            trace("device made");
            trace_stack();
            Box::into_raw(Box::new(d))
        }
        Err(e) => {
            fail("Device::system_default_with", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_device_release(d: *mut Device) {
    if !d.is_null() {
        drop(Box::from_raw(d));
    }
}

/// The device's name into `out` (NUL-terminated, cut to `len`).
#[no_mangle]
pub unsafe extern "C" fn smtl_device_name(d: *const Device, out: *mut c_char, len: usize) {
    if d.is_null() || out.is_null() || len == 0 {
        return;
    }
    let name = (*d).name().as_bytes();
    let n = name.len().min(len - 1);
    ptr::copy_nonoverlapping(name.as_ptr(), out as *mut u8, n);
    *out.add(n) = 0;
}

#[no_mangle]
pub unsafe extern "C" fn smtl_device_registry_id(d: *const Device) -> u64 {
    if d.is_null() { 0 } else { (*d).registry_id() }
}

// ---- queue, buffers ----

#[no_mangle]
pub unsafe extern "C" fn smtl_queue_new(d: *const Device) -> *mut CommandQueue {
    match (*d).new_command_queue() {
        Ok(q) => Box::into_raw(Box::new(q)),
        Err(e) => {
            fail("new_command_queue", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_queue_release(q: *mut CommandQueue) {
    if !q.is_null() {
        drop(Box::from_raw(q));
    }
}

/// MTLResourceOptions: storage mode in bits 4-7 (0 shared, 1 managed, 2 private, 3 memoryless).
pub(crate) fn resource_options(raw: u64) -> ResourceOptions {
    match (raw >> 4) & 0xf {
        2 => ResourceOptions::private(),
        _ => ResourceOptions::shared(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_buffer_new(d: *const Device, length: u64, options: u64) -> *mut Buffer {
    match (*d).new_buffer(length, resource_options(options)) {
        Ok(b) => Box::into_raw(Box::new(b)),
        Err(e) => {
            fail("new_buffer", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_buffer_release(b: *mut Buffer) {
    if !b.is_null() {
        drop(Box::from_raw(b));
    }
}

/// The CPU's view of a shared buffer, or NULL (private).
#[no_mangle]
pub unsafe extern "C" fn smtl_buffer_contents(b: *const Buffer) -> *mut c_void {
    match (*b).contents() {
        Some(p) => p.as_ptr() as *mut c_void,
        None => ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_buffer_length(b: *const Buffer) -> u64 {
    (*b).length()
}

// ---- command buffers ----

#[no_mangle]
pub unsafe extern "C" fn smtl_cmdbuf_new(q: *const CommandQueue) -> *mut CommandBuffer {
    match timed("command_buffer", || (*q).command_buffer()) {
        Ok(c) => Box::into_raw(Box::new(c)),
        Err(e) => {
            fail("command_buffer", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_cmdbuf_release(c: *mut CommandBuffer) {
    if !c.is_null() {
        drop(Box::from_raw(c));
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_cmdbuf_commit(c: *const CommandBuffer) -> i32 {
    static COMMITS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = COMMITS.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
    if n.is_power_of_two() {
        trace(&format!("{n} command buffers committed"));
    }
    if n % 256 == 0 {
        // the runtime's counters of what its commits did (passes, copies, shadows, barriers), for the trace
        trace(&format!("after {n} command buffers: {:?}", (*c).device().work_counts()));
    }
    // The window server presents a frame right after committing it, and the display driver waits for the GPU
    // only on work the kernel already has: metal2vulkan's commit submits nothing itself (its scheduler thread
    // does, a little later), so a swap could reach the panel before its frame was even submitted (half-drawn
    // frames). In a client process (/var/local/sweetmtl-clients) the commit returns once the kernel has it.
    static UNTIL_SUBMITTED: OnceLock<bool> = OnceLock::new();
    let until_submitted = *UNTIL_SUBMITTED.get_or_init(|| {
        std::env::var_os("SWEETMTL").is_none() && std::path::Path::new("/var/local/sweetmtl-clients").exists()
    });
    let submitted = until_submitted.then(|| std::sync::Arc::new((std::sync::Mutex::new(false), std::sync::Condvar::new())));
    if let Some(flag) = &submitted {
        let flag = std::sync::Arc::clone(flag);
        let handler: metal2vulkan_runtime::Handler = Box::new(move |_| {
            *flag.0.lock().unwrap_or_else(|e| e.into_inner()) = true;
            flag.1.notify_all();
        });
        if let Err(e) = (*c).add_submission_handler(handler) {
            trace(&format!("no submission handler: {e}"));
        }
    }
    static TIMES: OnceLock<bool> = OnceLock::new();
    if *TIMES.get_or_init(|| std::path::Path::new("/var/local/sweetmtl-gputime").exists()) {
        let handler: metal2vulkan_runtime::Handler = Box::new(|cb| gpu_time_noted(cb));
        let _ = (*c).add_completed_handler(handler);
    }
    if let Err(e) = timed("commit", || (*c).commit()) {
        return fail("commit", e);
    }
    if let Some(flag) = submitted {
        let done = flag.0.lock().unwrap_or_else(|e| e.into_inner());
        let (done, timeout) = flag
            .1
            .wait_timeout_while(done, std::time::Duration::from_millis(100), |d| !*d)
            .unwrap_or_else(|e| e.into_inner());
        if timeout.timed_out() && !*done {
            static LATE: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
            if LATE.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 8 {
                trace("a commit was not submitted within 100 ms");
            }
        }
    }
    // While /var/local/sweetmtl-sync exists: the commit returns once the GPU is done. The window server presents a
    // frame right after committing it (its scheduled handlers, then the swap); Apple's driver holds the display
    // back until the GPU has written the surface, my scanout does not, so half-drawn frames reached the panel.
    static SYNC: OnceLock<bool> = OnceLock::new();
    if *SYNC.get_or_init(|| std::path::Path::new("/var/local/sweetmtl-sync").exists()) {
        if let Err(e) = (*c).wait_until_completed() {
            return fail("commit (waiting for the GPU)", e);
        }
    }
    0
}

#[no_mangle]
pub unsafe extern "C" fn smtl_cmdbuf_wait(c: *const CommandBuffer) -> i32 {
    let r = timed("wait", || (*c).wait_until_completed());
    if std::env::var_os("SWEETMTL_COUNTS").is_some() {
        // the runtime's own counters of what its commit path did (copies, shadows, barriers), all of them
        eprintln!("sweetmtl: work counts {:?}", (*c).device().work_counts());
    }
    match r {
        Ok(()) => 0,
        Err(e) => fail("wait_until_completed", e),
    }
}

/// While tracing: the GPU's time on the command buffers seen complete (Vulkan timestamps, metal2vulkan's
/// gpu_start_time / gpu_end_time), every 2 s a line: how many, the GPU busy (their spans merged, one queue), the
/// longest. For telling whether a frame's GPU work fits in a refresh.
fn gpu_time_noted(c: &CommandBuffer) {
    use std::sync::Mutex;
    struct Window {
        began: Option<std::time::Instant>,
        count: u32,
        busy: f64,
        longest: f64,
        last_end: f64,
        untimed: u32,
    }
    static W: Mutex<Window> =
        Mutex::new(Window { began: None, count: 0, busy: 0.0, longest: 0.0, last_end: 0.0, untimed: 0 });
    static ON: OnceLock<bool> = OnceLock::new();
    let times = c.gpu_start_time().and_then(|s| c.gpu_end_time().map(|e| (s, e)));
    let mut w = W.lock().unwrap_or_else(|e| e.into_inner());
    let now = std::time::Instant::now();
    let began = *w.began.get_or_insert(now);
    match times {
        Ok((start, end)) if end >= start => {
            w.count += 1;
            w.longest = w.longest.max(end - start);
            // spans on one queue: what lies past the last end counted
            let from = start.max(w.last_end);
            if end > from {
                w.busy += end - from;
            }
            w.last_end = w.last_end.max(end);
        }
        _ => w.untimed += 1,
    }
    let span = now.duration_since(began).as_secs_f64();
    if span >= 2.0 {
        trace(&format!(
            "GPU: {} command buffers in {:.2} s, busy {:.0} ms ({:.0} %), longest {:.2} ms, {} untimed",
            w.count, span, w.busy * 1000.0, 100.0 * w.busy / span, w.longest * 1000.0, w.untimed
        ));
        w.began = Some(now);
        w.count = 0;
        w.busy = 0.0;
        w.longest = 0.0;
        w.untimed = 0;
    }
}

/// MTLCommandBufferStatus as Metal numbers it (0 not enqueued ... 4 completed, 5 error).
#[no_mangle]
pub unsafe extern "C" fn smtl_cmdbuf_status(c: *const CommandBuffer) -> u64 {
    use metal2vulkan_runtime::CommandBufferStatus as S;
    match (*c).status() {
        S::NotEnqueued => 0,
        S::Enqueued => 1,
        S::Committed => 2,
        S::Scheduled => 3,
        S::Completed => 4,
        _ => 5,
    }
}

// ---- blit ----

#[no_mangle]
pub unsafe extern "C" fn smtl_blit_new(c: *const CommandBuffer) -> *mut BlitCommandEncoder {
    match timed("blit_new", || (*c).blit_command_encoder()) {
        Ok(b) => Box::into_raw(Box::new(b)),
        Err(e) => {
            fail("blit_command_encoder", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_blit_fill(e: *mut BlitCommandEncoder, b: *const Buffer, start: u64, end: u64, value: u8) -> i32 {
    match timed("fill", || (*e).fill_buffer(&*b, start..end, value)) {
        Ok(()) => 0,
        Err(err) => fail("fill_buffer", err),
    }
}

/// endEncoding: consumes the encoder (no release afterwards).
#[no_mangle]
pub unsafe extern "C" fn smtl_blit_end(e: *mut BlitCommandEncoder) -> i32 {
    match timed("blit_end", || Box::from_raw(e).end_encoding()) {
        Ok(()) => 0,
        Err(err) => fail("end_encoding", err),
    }
}

// ---- Metal.framework's checks on a plugin device ----

extern "C" {
    fn objc_getClass(name: *const c_char) -> *mut c_void;
    fn objc_getProtocol(name: *const c_char) -> *mut c_void;
    fn class_addProtocol(cls: *mut c_void, protocol: *mut c_void) -> bool;
}

/// MTLAddDevice (Metal 16.5) asserts that a new device conforms to MTLDevice and to the private MTLDeviceSPI.
/// SweetMTLDevice lists MTLDevice in its source; MTLDeviceSPI has no header, so it is added here, when the bundle
/// loads (seen 2026-11-13: "failed assertion [newDevice conformsToProtocol:@protocol(MTLDeviceSPI)]").
#[no_mangle]
pub extern "C" fn sweetmtl_add_device_protocols() {
    // SAFETY: plain Objective-C runtime calls with NUL-terminated names; a missing class or protocol is skipped.
    unsafe {
        let cls = objc_getClass(c"SweetMTLDevice".as_ptr());
        for name in [c"MTLDevice", c"MTLDeviceSPI"] {
            let p = objc_getProtocol(name.as_ptr());
            if !cls.is_null() && !p.is_null() {
                class_addProtocol(cls, p);
            }
        }
    }
}

extern "C" {
    fn class_setSuperclass(cls: *mut c_void, superclass: *mut c_void) -> *mut c_void;
    fn getprogname() -> *const c_char;
}

/// The same choice as SweetMTL.m's process_wanted: SWEETMTL=1, or the program named in /var/local/sweetmtl-clients.
fn process_wanted() -> bool {
    if std::env::var("SWEETMTL").map(|v| v.starts_with('1')).unwrap_or(false) {
        return true;
    }
    // SAFETY: getprogname returns this process's NUL-terminated name.
    let me = unsafe { CStr::from_ptr(getprogname()) }.to_string_lossy().into_owned();
    std::fs::read_to_string("/var/local/sweetmtl-clients")
        .map(|t| t.lines().any(|l| !l.trim().is_empty() && l.trim() == me))
        .unwrap_or(false)
}

/// When the bundle loads: the protocols, and in a process that gets no device, SweetMTLDevice made a plain
/// NSObject subclass. Metal 16.5's plugin loader skips a class that is not an _MTLDevice without a word, but a
/// device class whose init answers nil crashes it inside MTLCreateSystemDefaultDevice (seen 2026-11-13: the
/// window server, not a client, crashed every 10 s once the kernel named the plugin; mtltest without
/// SWEETMTL=1 too). So a non-client sees no Metal device, as before the plugin existed.
extern "C" fn sweetmtl_load() {
    sweetmtl_add_device_protocols();
    if process_wanted() {
        return;
    }
    // SAFETY: Objective-C runtime calls on classes that exist (checked); no SweetMTLDevice was made yet.
    unsafe {
        let cls = objc_getClass(c"SweetMTLDevice".as_ptr());
        let root = objc_getClass(c"NSObject".as_ptr());
        if !cls.is_null() && !root.is_null() {
            class_setSuperclass(cls, root);
        }
    }
}

#[used]
#[link_section = "__DATA,__mod_init_func"]
static LOAD: extern "C" fn() = sweetmtl_load;

// ---- libraries, functions, compute pipelines (milestone 2) ----

use metal2vulkan_runtime::{ComputeCommandEncoder, ComputePipelineState, Function, Library, PipelineOptions, Size};

/// A library from a metallib's bytes (newLibraryWithData:).
#[no_mangle]
pub unsafe extern "C" fn smtl_library_new_data(d: *const Device, bytes: *const u8, len: usize) -> *mut Library {
    match (*d).new_library_with_data(std::slice::from_raw_parts(bytes, len)) {
        Ok(l) => Box::into_raw(Box::new(l)),
        Err(e) => {
            fail("new_library_with_data", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_library_release(l: *mut Library) {
    if !l.is_null() {
        drop(Box::from_raw(l));
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_function_new(l: *const Library, name: *const c_char) -> *mut Function {
    let name = CStr::from_ptr(name).to_string_lossy();
    match (*l).new_function_with_name(&name) {
        Ok(f) => Box::into_raw(Box::new(f)),
        Err(e) => {
            fail("new_function_with_name", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_function_release(f: *mut Function) {
    if !f.is_null() {
        drop(Box::from_raw(f));
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_pipeline_new(d: *const Device, f: *const Function) -> *mut ComputePipelineState {
    match (*d).new_compute_pipeline_state_with_function(&*f, &PipelineOptions::default()) {
        Ok(p) => Box::into_raw(Box::new(p)),
        Err(e) => {
            fail("new_compute_pipeline_state_with_function", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_pipeline_release(p: *mut ComputePipelineState) {
    if !p.is_null() {
        drop(Box::from_raw(p));
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_pipeline_max_threads(p: *const ComputePipelineState) -> u32 {
    (*p).max_total_threads_per_threadgroup()
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_pipeline_width(p: *const ComputePipelineState) -> u32 {
    (*p).thread_execution_width()
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_new(c: *const CommandBuffer) -> *mut ComputeCommandEncoder {
    match (*c).compute_command_encoder() {
        Ok(e) => Box::into_raw(Box::new(e)),
        Err(e) => {
            fail("compute_command_encoder", e);
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_set_pipeline(e: *mut ComputeCommandEncoder, p: *const ComputePipelineState) -> i32 {
    match (*e).set_compute_pipeline_state(&*p) {
        Ok(()) => 0,
        Err(err) => fail("set_compute_pipeline_state", err),
    }
}

/// setBuffer:offset:atIndex: (b may be NULL).
#[no_mangle]
pub unsafe extern "C" fn smtl_compute_set_buffer(e: *mut ComputeCommandEncoder, b: *const Buffer, offset: u64, index: u32) -> i32 {
    let b = if b.is_null() { None } else { Some(&*b) };
    match (*e).set_buffer(b, offset, index) {
        Ok(()) => 0,
        Err(err) => fail("set_buffer", err),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_set_bytes(e: *mut ComputeCommandEncoder, bytes: *const u8, len: usize, index: u32) -> i32 {
    match (*e).set_bytes(std::slice::from_raw_parts(bytes, len), index) {
        Ok(()) => 0,
        Err(err) => fail("set_bytes", err),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_dispatch_groups(e: *mut ComputeCommandEncoder, gx: u64, gy: u64, gz: u64, tx: u64, ty: u64, tz: u64) -> i32 {
    match (*e).dispatch_threadgroups(Size::new(gx, gy, gz), Size::new(tx, ty, tz)) {
        Ok(()) => 0,
        Err(err) => fail("dispatch_threadgroups", err),
    }
}

#[no_mangle]
pub unsafe extern "C" fn smtl_compute_dispatch_threads(e: *mut ComputeCommandEncoder, x: u64, y: u64, z: u64, tx: u64, ty: u64, tz: u64) -> i32 {
    match (*e).dispatch_threads(Size::new(x, y, z), Size::new(tx, ty, tz)) {
        Ok(()) => 0,
        Err(err) => fail("dispatch_threads", err),
    }
}

/// endEncoding: consumes the encoder.
#[no_mangle]
pub unsafe extern "C" fn smtl_compute_end(e: *mut ComputeCommandEncoder) -> i32 {
    match Box::from_raw(e).end_encoding() {
        Ok(()) => 0,
        Err(err) => fail("end_encoding", err),
    }
}
