mod audio;
mod macos;

use std::io::{self, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::OnceLock;
use std::thread;
use std::time::{Duration, Instant};

use macos::TriggerKey;
use tinyasr::{Event, Models, Options, Session, Word};

const LANG: &str = "en";
const UI_READY: i32 = 0;
const UI_LISTENING: i32 = 1;
const UI_ERROR: i32 = 2;
const PARTIAL_DEBOUNCE: Duration = Duration::from_millis(40);

static AUTO_ENTER: AtomicBool = AtomicBool::new(false);
static CMD_TX: OnceLock<Sender<Cmd>> = OnceLock::new();

struct Config {
    model: PathBuf,
    vad: PathBuf,
    key: TriggerKey,
    threads: usize,
    idle_unload: Duration,
    enter: bool,
    stdout: bool,
    cli: bool,
}

enum Cmd {
    Start,
    Stop,
    Toggle,
}

fn resolve_default_model(filename: &str) -> PathBuf {
    if let Ok(exe) = std::env::current_exe() {
        // Inside Yap.app/Contents/MacOS/yap -> ../Resources/models/<filename>
        if let Some(macos_dir) = exe.parent() {
            let bundled = macos_dir.join("../Resources/models").join(filename);
            if bundled.exists() {
                return bundled;
            }
        }
    }
    PathBuf::from("models").join(filename)
}

fn parse_args() -> Result<Config, String> {
    let mut model = resolve_default_model("en-fa.tzf");
    let mut vad = resolve_default_model("silero_vad.onnx");
    let mut key = TriggerKey::RightOption;
    let mut threads: usize = 2;
    let mut idle_unload_secs: u64 = 120;
    let mut enter = false;
    let mut stdout = false;
    let mut cli = false;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--model" => model = PathBuf::from(next_arg(&mut args, "--model")?),
            "--vad" => vad = PathBuf::from(next_arg(&mut args, "--vad")?),
            "--key" => key = TriggerKey::parse(&next_arg(&mut args, "--key")?)?,
            "--threads" => {
                let v = next_arg(&mut args, "--threads")?;
                threads = v.parse().map_err(|_| format!("invalid --threads '{v}'"))?;
            }
            "--idle-unload" => {
                let v = next_arg(&mut args, "--idle-unload")?;
                idle_unload_secs = v
                    .parse()
                    .map_err(|_| format!("invalid --idle-unload '{v}'"))?;
            }
            "--enter" => enter = true,
            "--stdout" => {
                stdout = true;
                cli = true;
            }
            "--cli" => cli = true,
            "-h" | "--help" => {
                print_help();
                std::process::exit(0);
            }
            other => return Err(format!("unknown flag '{other}' (run with --help)")),
        }
    }

    Ok(Config {
        model,
        vad,
        key,
        threads: threads.max(1),
        idle_unload: Duration::from_secs(idle_unload_secs),
        enter,
        stdout,
        cli,
    })
}

fn next_arg(args: &mut impl Iterator<Item = String>, flag: &str) -> Result<String, String> {
    args.next().ok_or_else(|| format!("missing value for {flag}"))
}

fn print_help() {
    eprintln!(
        "\
yap — tiny offline English push-to-talk dictation powered by tinyasr

USAGE:
  yap [OPTIONS]

OPTIONS:
  --model <PATH>    Path to .tzf model [default: bundled or models/en-fa.tzf]
  --vad <PATH>      Path to silero_vad.onnx [default: bundled or models/silero_vad.onnx]
  --key <KEY>       Hold-to-talk key: right-option, right-cmd, right-ctrl, fn, f18, f19
                    [default: right-option]
  --threads <N>     Inference threads [default: 2]
  --idle-unload <S> Unload models after S idle seconds (0 disables) [default: 120]
  --enter           Press Return after pasting (sends straight to agent)
  --stdout          Print transcript to stdout instead of pasting (implies --cli)
  --cli             Run headless without the menu-bar icon
  -h, --help        Show this help"
    );
}

fn append_words(out: &mut String, words: &[Word]) {
    for w in words {
        if w.text.is_empty() {
            continue;
        }
        if !out.is_empty() && !w.join {
            out.push(' ');
        }
        out.push_str(&w.text);
    }
}

fn format_preview(committed: &str, open: &[Word], tail: &[Word]) -> String {
    let mut s = String::from(committed);
    append_words(&mut s, open);
    append_words(&mut s, tail);
    s
}

fn compute_diff<'a>(typed: &str, desired: &'a str) -> (usize, &'a str) {
    let mut t_chars = typed.chars();
    let mut d_indices = desired.char_indices();
    let mut common_bytes = 0usize;
    let mut common_chars = 0usize;

    loop {
        match (t_chars.next(), d_indices.next()) {
            (Some(tc), Some((di, dc))) if tc == dc => {
                common_chars += 1;
                common_bytes = di + dc.len_utf8();
            }
            _ => break,
        }
    }

    let backspaces = typed.chars().count() - common_chars;
    (backspaces, &desired[common_bytes..])
}

fn sync_live_text(typed: &mut String, desired: &str, live_typing: bool) {
    if !live_typing || desired == typed.as_str() {
        return;
    }
    let (backspaces, suffix) = compute_diff(typed, desired);
    if backspaces == 0 && suffix.is_empty() {
        return;
    }
    macos::apply_live_diff(backspaces, suffix);
    typed.clear();
    typed.push_str(desired);
}

struct LiveSync {
    typed: String,
    pending: Option<String>,
    last_sync: Option<Instant>,
    enabled: bool,
}

impl LiveSync {
    fn new(enabled: bool) -> Self {
        Self {
            typed: String::new(),
            pending: None,
            last_sync: None,
            enabled,
        }
    }

    fn queue_partial(&mut self, desired: String, now: Instant) {
        if !self.enabled {
            return;
        }
        if self.should_flush(now) {
            self.pending = None;
            sync_live_text(&mut self.typed, &desired, true);
            self.last_sync = Some(now);
        } else {
            self.pending = Some(desired);
        }
    }

    fn flush_if_due(&mut self, now: Instant) {
        if !self.enabled || !self.should_flush(now) {
            return;
        }
        if let Some(desired) = self.pending.take() {
            sync_live_text(&mut self.typed, &desired, true);
            self.last_sync = Some(now);
        }
    }

    fn sync_now(&mut self, desired: &str, now: Instant) {
        self.pending = None;
        if !self.enabled {
            return;
        }
        sync_live_text(&mut self.typed, desired, true);
        self.last_sync = Some(now);
    }

    fn should_flush(&self, now: Instant) -> bool {
        self.last_sync
            .map_or(true, |t| now.duration_since(t) >= PARTIAL_DEBOUNCE)
    }
}

fn load_models(cfg: &Config) -> Result<Models, String> {
    let mut models = Models::load_file(&cfg.model, &cfg.vad).map_err(|e| {
        format!(
            "error loading models ({}, {}): {e}",
            cfg.model.display(),
            cfg.vad.display()
        )
    })?;
    models.set_threads(cfg.threads);
    if !models.langs().iter().any(|l| l.eq_ignore_ascii_case(LANG)) {
        return Err(format!(
            "model does not contain '{LANG}' (has: {})",
            models.langs().join(", ")
        ));
    }
    Ok(models)
}

fn wait_for_start(
    rx: &Receiver<Cmd>,
    models: &mut Option<Models>,
    idle_unload: Duration,
) -> Option<()> {
    loop {
        let result = if models.is_some() && !idle_unload.is_zero() {
            rx.recv_timeout(idle_unload)
        } else {
            rx.recv().map_err(|_| RecvTimeoutError::Disconnected)
        };
        match result {
            Ok(Cmd::Start | Cmd::Toggle) => return Some(()),
            Ok(Cmd::Stop) => {}
            Err(RecvTimeoutError::Timeout) => {
                if models.take().is_some() {
                    macos::release_idle_memory();
                    eprintln!("[yap] models unloaded (idle)");
                }
            }
            Err(RecvTimeoutError::Disconnected) => return None,
        }
    }
}

fn worker_loop(cfg: Config, rx: Receiver<Cmd>) {
    let use_ui = !cfg.cli;
    let mut models: Option<Models> = None;

    while wait_for_start(&rx, &mut models, cfg.idle_unload).is_some() {
        let can_type = !cfg.stdout && macos::has_accessibility();
        if !cfg.stdout && !can_type {
            eprintln!("[yap] Accessibility not granted — requesting permission");
            macos::request_accessibility();
            if use_ui {
                macos::ui_set_state(UI_ERROR, Some("Allow AX"));
            }
            continue;
        }

        // Start capturing before lazy-loading so the first syllable isn't clipped.
        let mut capture = match audio::start_capture() {
            Ok(c) => c,
            Err(e) => {
                eprintln!("[yap] {e}");
                if use_ui {
                    macos::ui_set_state(UI_ERROR, Some("Mic error — check Privacy Settings"));
                }
                continue;
            }
        };

        eprint!("\r\x1b[2K[listening]");
        let _ = io::stderr().flush();
        if use_ui {
            macos::ui_set_state(UI_LISTENING, Some("Listening…"));
        }

        if models.is_none() {
            match load_models(&cfg) {
                Ok(m) => models = Some(m),
                Err(e) => {
                    eprintln!("\r\x1b[2K[yap] {e}");
                    if use_ui {
                        macos::ui_set_state(UI_ERROR, Some("Model error"));
                    }
                    continue;
                }
            }
        }
        let models_ref = models.as_ref().unwrap();

        let mut session = match Session::new(models_ref, LANG, Options::default()) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("[yap] {e}");
                if use_ui {
                    macos::ui_set_state(UI_ERROR, Some("Model error"));
                }
                continue;
            }
        };

        let mut committed = String::new();
        let mut live = LiveSync::new(can_type);
        let mut batch = Vec::with_capacity(1024);
        let mut stop = false;

        while !stop {
            match rx.recv_timeout(Duration::from_millis(20)) {
                Ok(Cmd::Stop | Cmd::Toggle) => stop = true,
                Ok(Cmd::Start) => {}
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
            }

            batch.clear();
            capture.drain_into(&mut batch);
            if !batch.is_empty() {
                if use_ui {
                    macos::ui_set_mic_level(audio::mic_level());
                }
                for ev in session.push(&batch) {
                    handle_event(ev, &mut committed, &mut live);
                }
            }
            live.flush_if_due(Instant::now());
        }

        // Stop mic immediately (turns off orange dot) and flush buffered audio.
        capture.stop();
        if use_ui {
            macos::ui_set_mic_level(0.0);
        }
        batch.clear();
        capture.drain_into(&mut batch);
        drop(capture);
        if !batch.is_empty() {
            for ev in session.push(&batch) {
                handle_event(ev, &mut committed, &mut live);
            }
        }

        for ev in session.finish() {
            handle_event(ev, &mut committed, &mut live);
        }
        drop(session);
        macos::release_idle_memory();

        let text = committed.trim().to_string();
        if text.is_empty() {
            // Clear any stray partial hypothesis typed before VAD decided there was no speech.
            live.sync_now("", Instant::now());
            eprintln!("\r\x1b[2K[no speech]");
            if use_ui {
                macos::ui_set_state(UI_READY, None);
            }
            continue;
        }

        // Reconcile the live-typed text with the final punctuated transcript.
        live.sync_now(&text, Instant::now());

        eprintln!("\r\x1b[2K> {text}");
        if use_ui {
            macos::ui_set_last_text(&text);
            macos::ui_set_state(UI_READY, None);
        }
        if cfg.stdout {
            println!("{text}");
            let _ = io::stdout().flush();
        } else if can_type {
            if AUTO_ENTER.load(Ordering::Relaxed) {
                thread::sleep(Duration::from_millis(20));
                macos::press_enter();
            }
        } else {
            // Fallback when Accessibility is disabled: save to clipboard so nothing is lost.
            let _ = macos::copy_to_clipboard(&text);
            eprintln!("[yap] Accessibility disabled — final text copied to clipboard");
            if use_ui {
                macos::ui_set_state(UI_ERROR, Some("Copied — enable Accessibility"));
            }
        }
    }
}

fn handle_event(ev: Event, committed: &mut String, live: &mut LiveSync) {
    let now = Instant::now();
    match ev {
        Event::Commit(words) => {
            append_words(committed, &words);
            live.sync_now(committed, now);
        }
        Event::Replace(words) => {
            committed.clear();
            append_words(committed, &words);
            live.sync_now(committed, now);
        }
        Event::Partial { open, tail } => {
            let preview = format_preview(committed, &open, &tail);
            if !preview.is_empty() {
                let shown: String = preview
                    .chars()
                    .rev()
                    .take(72)
                    .collect::<Vec<_>>()
                    .into_iter()
                    .rev()
                    .collect();
                eprint!("\r\x1b[2K[listening] {shown}");
                let _ = io::stderr().flush();
                live.queue_partial(preview, now);
            }
        }
        Event::Eou { .. } => {}
    }
}

#[cfg(test)]
mod tests {
    use super::{compute_diff, LiveSync, PARTIAL_DEBOUNCE};
    use std::time::Instant;

    #[test]
    fn diff_appends_and_revises_utf8_cleanly() {
        assert_eq!(compute_diff("", "Hello"), (0, "Hello"));
        assert_eq!(compute_diff("Hello", "Hello world"), (0, " world"));
        assert_eq!(compute_diff("I want to", "I want two"), (1, "wo"));
        assert_eq!(compute_diff("don't", "don’t stop"), (2, "’t stop"));
        assert_eq!(compute_diff("same", "same"), (0, ""));
        assert_eq!(compute_diff("oops", ""), (4, ""));
    }

    #[test]
    fn live_sync_debounces_until_interval_elapsed() {
        let mut sync = LiveSync::new(false);
        let t0 = Instant::now();
        sync.last_sync = Some(t0);
        sync.enabled = true;

        sync.pending = Some("one".into());
        sync.flush_if_due(t0);
        assert_eq!(sync.pending.as_deref(), Some("one"));
        assert!(!sync.should_flush(t0 + PARTIAL_DEBOUNCE / 2));
        assert!(sync.should_flush(t0 + PARTIAL_DEBOUNCE));
    }
}

extern "C" fn on_key_selected(idx: i32) {
    let key = TriggerKey::from_index(idx);
    macos::set_active_key(key);
}

extern "C" fn on_enter_toggled(value: i32) {
    AUTO_ENTER.store(value != 0, Ordering::Relaxed);
}

extern "C" fn on_start_pressed() {
    if let Some(tx) = CMD_TX.get() {
        let _ = tx.send(Cmd::Start);
    }
}

extern "C" fn on_stop_released() {
    if let Some(tx) = CMD_TX.get() {
        let _ = tx.send(Cmd::Stop);
    }
}

extern "C" fn on_toggle_clicked() {
    if let Some(tx) = CMD_TX.get() {
        let _ = tx.send(Cmd::Toggle);
    }
}

extern "C" fn on_quit() {}

fn main() {
    let cfg = match parse_args() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    };

    AUTO_ENTER.store(cfg.enter, Ordering::Relaxed);
    let key = cfg.key;
    let use_ui = !cfg.cli;

    if use_ui {
        macos::ui_init(
            key,
            cfg.enter,
            on_key_selected,
            on_enter_toggled,
            on_start_pressed,
            on_stop_released,
            on_toggle_clicked,
            on_quit,
        );
        if !macos::request_accessibility() {
            macos::ui_set_state(UI_ERROR, Some("Allow AX"));
        }
    }

    if !cfg.model.exists() || !cfg.vad.exists() {
        let msg = format!(
            "missing models ({}, {}) — run ./scripts/download-models.sh",
            cfg.model.display(),
            cfg.vad.display()
        );
        eprintln!("{msg}");
        if use_ui {
            macos::ui_set_state(UI_ERROR, Some("Missing models in Resources/models"));
            macos::ui_run();
        }
        std::process::exit(1);
    }

    eprintln!(
        "yap ready — English | threads={} | idle-unload={}s | hold {} to talk (Ctrl+C to quit)",
        cfg.threads,
        cfg.idle_unload.as_secs(),
        key.label()
    );

    let (tx, rx) = mpsc::channel::<Cmd>();
    let _ = CMD_TX.set(tx.clone());
    let tx_press = tx.clone();
    let tx_release = tx;

    thread::spawn(move || worker_loop(cfg, rx));

    let _tap = match macos::attach_key_listener(
        key,
        move || {
            let _ = tx_press.send(Cmd::Start);
        },
        move || {
            let _ = tx_release.send(Cmd::Stop);
        },
    ) {
        Ok(h) => h,
        Err(e) => {
            eprintln!("error: {e}");
            if use_ui {
                macos::ui_set_state(UI_ERROR, Some("Enable Input Monitoring in Settings"));
                macos::ui_run();
            }
            std::process::exit(1);
        }
    };

    if use_ui {
        macos::ui_run();
    } else {
        macos::run_headless_loop();
    }
}
