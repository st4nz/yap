use std::ffi::{CString, c_char, c_void};
use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU8, Ordering};
use std::thread;
use std::time::Duration;

#[derive(Clone, Copy, Debug)]
pub enum TriggerKey {
    RightOption = 0,
    RightCmd = 1,
    RightCtrl = 2,
    Fn = 3,
    F18 = 4,
    F19 = 5,
}

impl TriggerKey {
    pub fn parse(s: &str) -> Result<Self, String> {
        match s.to_ascii_lowercase().as_str() {
            "right-option" | "right-alt" | "ropt" | "ralt" => Ok(Self::RightOption),
            "right-cmd" | "right-command" | "rcmd" => Ok(Self::RightCmd),
            "right-ctrl" | "right-control" | "rctrl" => Ok(Self::RightCtrl),
            "fn" | "function" => Ok(Self::Fn),
            "f18" => Ok(Self::F18),
            "f19" => Ok(Self::F19),
            other => Err(format!(
                "unknown key '{other}' (use: right-option, right-cmd, right-ctrl, fn, f18, f19)"
            )),
        }
    }

    pub fn from_index(idx: i32) -> Self {
        match idx {
            1 => Self::RightCmd,
            2 => Self::RightCtrl,
            3 => Self::Fn,
            4 => Self::F18,
            5 => Self::F19,
            _ => Self::RightOption,
        }
    }

    pub fn index(self) -> u8 {
        self as u8
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::RightOption => "Right Option",
            Self::RightCmd => "Right Command",
            Self::RightCtrl => "Right Control",
            Self::Fn => "Fn",
            Self::F18 => "F18",
            Self::F19 => "F19",
        }
    }

    fn keycode(self) -> i64 {
        match self {
            Self::RightCmd => 54,    // kVK_RightCommand
            Self::RightOption => 61, // kVK_RightOption
            Self::RightCtrl => 62,   // kVK_RightControl
            Self::Fn => 63,          // kVK_Function
            Self::F18 => 79,         // kVK_F18
            Self::F19 => 80,         // kVK_F19
        }
    }

    fn modifier_mask(self) -> Option<u64> {
        match self {
            Self::RightCtrl => Some(1 << 18),   // kCGEventFlagMaskControl
            Self::RightOption => Some(1 << 19), // kCGEventFlagMaskAlternate
            Self::RightCmd => Some(1 << 20),    // kCGEventFlagMaskCommand
            Self::Fn => Some(1 << 23),          // kCGEventFlagMaskSecondaryFn
            Self::F18 | Self::F19 => None,
        }
    }
}

static ACTIVE_KEY: AtomicU8 = AtomicU8::new(0);

pub fn set_active_key(key: TriggerKey) {
    ACTIVE_KEY.store(key.index(), Ordering::Relaxed);
}

type CGEventRef = *mut c_void;
type CGEventTapProxy = *mut c_void;
type CFMachPortRef = *mut c_void;
type CFRunLoopSourceRef = *mut c_void;
type CFRunLoopRef = *mut c_void;
type CFStringRef = *const c_void;
type CFAllocatorRef = *const c_void;
type CGEventTapCallBack =
    extern "C" fn(CGEventTapProxy, u32, CGEventRef, *mut c_void) -> CGEventRef;

const K_CG_HID_EVENT_TAP: u32 = 0;
const K_CG_SESSION_EVENT_TAP: u32 = 1;
const K_CG_HEAD_INSERT_EVENT_TAP: u32 = 0;
const K_CG_EVENT_TAP_OPTION_LISTEN_ONLY: u32 = 1;

const K_CG_EVENT_KEY_DOWN: u32 = 10;
const K_CG_EVENT_KEY_UP: u32 = 11;
const K_CG_EVENT_FLAGS_CHANGED: u32 = 12;
const K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT: u32 = 0xFFFF_FFFE;
const K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT: u32 = 0xFFFF_FFFF;

const K_CG_KEYBOARD_EVENT_AUTOREPEAT: u32 = 8;
const K_CG_KEYBOARD_EVENT_KEYCODE: u32 = 9;

const K_CG_EVENT_FLAG_MASK_COMMAND: u64 = 1 << 20;
const K_VK_ANSI_V: u16 = 9;
const K_VK_RETURN: u16 = 36;
const K_VK_DELETE: u16 = 51;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventTapCreate(
        tap: u32,
        place: u32,
        options: u32,
        events_of_interest: u64,
        callback: CGEventTapCallBack,
        user_info: *mut c_void,
    ) -> CFMachPortRef;
    fn CGEventTapEnable(tap: CFMachPortRef, enable: bool);
    fn CGEventGetIntegerValueField(event: CGEventRef, field: u32) -> i64;
    fn CGEventGetFlags(event: CGEventRef) -> u64;
    fn CGEventCreateKeyboardEvent(
        source: *const c_void,
        virtual_key: u16,
        key_down: bool,
    ) -> CGEventRef;
    fn CGEventKeyboardSetUnicodeString(
        event: CGEventRef,
        string_length: usize,
        unicode_string: *const u16,
    );
    fn CGEventSetFlags(event: CGEventRef, flags: u64);
    fn CGEventPost(tap: u32, event: CGEventRef);
}

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXIsProcessTrusted() -> bool;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFRunLoopCommonModes: CFStringRef;
    fn CFMachPortCreateRunLoopSource(
        allocator: CFAllocatorRef,
        port: CFMachPortRef,
        order: isize,
    ) -> CFRunLoopSourceRef;
    fn CFRunLoopGetCurrent() -> CFRunLoopRef;
    fn CFRunLoopAddSource(rl: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef);
    fn CFRunLoopRun();
    fn CFRelease(cf: *const c_void);
}

unsafe extern "C" {
    fn vk_ui_init(
        initial_key_index: i32,
        initial_auto_enter: i32,
        key_cb: extern "C" fn(i32),
        enter_cb: extern "C" fn(i32),
        start_cb: extern "C" fn(),
        stop_cb: extern "C" fn(),
        toggle_cb: extern "C" fn(),
        quit_cb: extern "C" fn(),
    );
    fn vk_ui_run();
    fn vk_ui_set_state(state: i32, detail_utf8: *const c_char);
    fn vk_ui_set_last_text(text_utf8: *const c_char);
    fn vk_ui_set_mic_level(level: f32);
    fn vk_request_accessibility() -> i32;
}

pub fn ui_init(
    key: TriggerKey,
    auto_enter: bool,
    key_cb: extern "C" fn(i32),
    enter_cb: extern "C" fn(i32),
    start_cb: extern "C" fn(),
    stop_cb: extern "C" fn(),
    toggle_cb: extern "C" fn(),
    quit_cb: extern "C" fn(),
) {
    unsafe {
        vk_ui_init(
            key.index() as i32,
            if auto_enter { 1 } else { 0 },
            key_cb,
            enter_cb,
            start_cb,
            stop_cb,
            toggle_cb,
            quit_cb,
        );
    }
}

pub fn ui_run() {
    unsafe { vk_ui_run() };
}

pub fn ui_set_state(state: i32, detail: Option<&str>) {
    let c = detail.and_then(|s| CString::new(s).ok());
    let ptr = c.as_ref().map_or(std::ptr::null(), |s| s.as_ptr());
    unsafe { vk_ui_set_state(state, ptr) };
}

pub fn ui_set_last_text(text: &str) {
    if let Ok(c) = CString::new(text) {
        unsafe { vk_ui_set_last_text(c.as_ptr()) };
    }
}

pub fn ui_set_mic_level(level: f32) {
    unsafe { vk_ui_set_mic_level(level.clamp(0.0, 1.0)) };
}

struct TapState {
    tap: CFMachPortRef,
    pressed: bool,
    on_press: Box<dyn FnMut()>,
    on_release: Box<dyn FnMut()>,
}

extern "C" fn event_callback(
    _proxy: CGEventTapProxy,
    event_type: u32,
    event: CGEventRef,
    user_info: *mut c_void,
) -> CGEventRef {
    let state = unsafe { &mut *(user_info as *mut TapState) };

    if event_type == K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT
        || event_type == K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT
    {
        if !state.tap.is_null() {
            unsafe { CGEventTapEnable(state.tap, true) };
        }
        return event;
    }

    let key = TriggerKey::from_index(ACTIVE_KEY.load(Ordering::Relaxed) as i32);
    let code = unsafe { CGEventGetIntegerValueField(event, K_CG_KEYBOARD_EVENT_KEYCODE) };
    if code != key.keycode() {
        return event;
    }

    if let Some(mask) = key.modifier_mask() {
        if event_type == K_CG_EVENT_FLAGS_CHANGED {
            let down = (unsafe { CGEventGetFlags(event) } & mask) != 0;
            if down && !state.pressed {
                state.pressed = true;
                (state.on_press)();
            } else if !down && state.pressed {
                state.pressed = false;
                (state.on_release)();
            }
        }
    } else if event_type == K_CG_EVENT_KEY_DOWN {
        let repeat = unsafe { CGEventGetIntegerValueField(event, K_CG_KEYBOARD_EVENT_AUTOREPEAT) };
        if repeat == 0 && !state.pressed {
            state.pressed = true;
            (state.on_press)();
        }
    } else if event_type == K_CG_EVENT_KEY_UP && state.pressed {
        state.pressed = false;
        (state.on_release)();
    }

    event
}

pub struct EventTapHandle {
    tap: CFMachPortRef,
    source: CFRunLoopSourceRef,
    _state: Box<TapState>,
}

impl Drop for EventTapHandle {
    fn drop(&mut self) {
        unsafe {
            if !self.source.is_null() {
                CFRelease(self.source);
            }
            if !self.tap.is_null() {
                CFRelease(self.tap);
            }
        }
    }
}

pub fn attach_key_listener(
    initial_key: TriggerKey,
    on_press: impl FnMut() + 'static,
    on_release: impl FnMut() + 'static,
) -> Result<EventTapHandle, String> {
    set_active_key(initial_key);
    let mask = (1u64 << K_CG_EVENT_FLAGS_CHANGED)
        | (1u64 << K_CG_EVENT_KEY_DOWN)
        | (1u64 << K_CG_EVENT_KEY_UP);

    let mut state = Box::new(TapState {
        tap: std::ptr::null_mut(),
        pressed: false,
        on_press: Box::new(on_press),
        on_release: Box::new(on_release),
    });

    let state_ptr = &mut *state as *mut TapState as *mut c_void;
    let tap = unsafe {
        CGEventTapCreate(
            K_CG_SESSION_EVENT_TAP,
            K_CG_HEAD_INSERT_EVENT_TAP,
            K_CG_EVENT_TAP_OPTION_LISTEN_ONLY,
            mask,
            event_callback,
            state_ptr,
        )
    };
    if tap.is_null() {
        return Err(
            "Input Monitoring permission required (System Settings -> Privacy & Security)"
                .into(),
        );
    }
    state.tap = tap;

    let source = unsafe { CFMachPortCreateRunLoopSource(std::ptr::null(), tap, 0) };
    if source.is_null() {
        unsafe { CFRelease(tap) };
        return Err("failed to create CFRunLoopSource".into());
    }

    unsafe {
        let rl = CFRunLoopGetCurrent();
        CFRunLoopAddSource(rl, source, kCFRunLoopCommonModes);
        CGEventTapEnable(tap, true);
    }

    Ok(EventTapHandle {
        tap,
        source,
        _state: state,
    })
}

pub fn run_headless_loop() {
    unsafe { CFRunLoopRun() };
}

unsafe extern "C" {
    fn malloc_zone_pressure_relief(zone: *mut c_void, goal: usize) -> usize;
}

pub fn release_idle_memory() {
    unsafe {
        let _ = malloc_zone_pressure_relief(std::ptr::null_mut(), 0);
    }
}

pub fn has_accessibility() -> bool {
    unsafe { AXIsProcessTrusted() }
}

pub fn request_accessibility() -> bool {
    unsafe { vk_request_accessibility() != 0 }
}

pub fn apply_live_diff(backspaces: usize, text: &str) {
    for _ in 0..backspaces {
        send_key(K_VK_DELETE, 0);
        thread::sleep(Duration::from_millis(2));
    }
    if text.is_empty() {
        return;
    }

    // Split into <= 16 UTF-16 code units per event (macOS drops/truncates long strings).
    // Always force flags=0 so holding Right Option / Cmd / Ctrl / Fn never modifies typed chars.
    let utf16: Vec<u16> = text.encode_utf16().collect();
    let mut i = 0;
    while i < utf16.len() {
        let mut end = (i + 16).min(utf16.len());
        // Don't split a UTF-16 surrogate pair across events.
        if end < utf16.len() && (0xD800..=0xDBFF).contains(&utf16[end - 1]) {
            end -= 1;
        }
        let chunk = &utf16[i..end];
        send_unicode_chunk(chunk);
        i = end;
        if i < utf16.len() {
            thread::sleep(Duration::from_millis(1));
        }
    }
}

pub fn press_enter() {
    send_key(K_VK_RETURN, 0);
}

#[allow(dead_code)]
pub fn paste_text(text: &str, press_enter_after: bool) -> Result<(), String> {
    copy_to_clipboard(text)?;
    thread::sleep(Duration::from_millis(15));
    send_key(K_VK_ANSI_V, K_CG_EVENT_FLAG_MASK_COMMAND);
    if press_enter_after {
        thread::sleep(Duration::from_millis(25));
        send_key(K_VK_RETURN, 0);
    }
    Ok(())
}

pub fn copy_to_clipboard(text: &str) -> Result<(), String> {
    let mut child = Command::new("pbcopy")
        .stdin(Stdio::piped())
        .spawn()
        .map_err(|e| format!("pbcopy failed: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(text.as_bytes())
            .map_err(|e| format!("pbcopy write failed: {e}"))?;
    }
    let status = child.wait().map_err(|e| format!("pbcopy wait failed: {e}"))?;
    if !status.success() {
        return Err("pbcopy exited with non-zero status".into());
    }
    Ok(())
}

fn send_unicode_chunk(units: &[u16]) {
    unsafe {
        let down = CGEventCreateKeyboardEvent(std::ptr::null(), 0, true);
        let up = CGEventCreateKeyboardEvent(std::ptr::null(), 0, false);
        if !down.is_null() {
            CGEventSetFlags(down, 0);
            CGEventKeyboardSetUnicodeString(down, units.len(), units.as_ptr());
            CGEventPost(K_CG_HID_EVENT_TAP, down);
            CFRelease(down);
        }
        if !up.is_null() {
            CGEventSetFlags(up, 0);
            CGEventKeyboardSetUnicodeString(up, units.len(), units.as_ptr());
            CGEventPost(K_CG_HID_EVENT_TAP, up);
            CFRelease(up);
        }
    }
}

fn send_key(keycode: u16, flags: u64) {
    unsafe {
        let down = CGEventCreateKeyboardEvent(std::ptr::null(), keycode, true);
        let up = CGEventCreateKeyboardEvent(std::ptr::null(), keycode, false);
        if !down.is_null() {
            CGEventSetFlags(down, flags);
            CGEventPost(K_CG_HID_EVENT_TAP, down);
            CFRelease(down);
        }
        if !up.is_null() {
            CGEventSetFlags(up, flags);
            CGEventPost(K_CG_HID_EVENT_TAP, up);
            CFRelease(up);
        }
    }
}
