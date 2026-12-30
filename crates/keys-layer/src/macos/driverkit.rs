//! Karabiner DriverKit VirtualHIDDevice backend.
//!
//! Seizes physical keyboards via the Karabiner dext and emits remapped keys
//! through a virtual HID keyboard. Requires:
//! - Karabiner-DriverKit-VirtualHIDDevice installed & activated
//! - VirtualHIDDevice daemon running
//! - keys-layer running as root (`sudo`)
//! - Input Monitoring + Accessibility for the binary

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use karabiner_driverkit::{
    driver_activated, fetch_devices, grab, is_sink_ready, register_device, regrab_input,
    release, send_key, wait_key, DKEvent,
};
use keys_layer_core::{load_config, Engine, InputEvent, KeyName, OutputEvent};

use super::caps_lock;
use super::hid_usage::{key_name_to_usage, usage_to_key_name, PAGE_KEYBOARD};
use super::media_keys;
use super::notify_port::release_input;
use super::reload::{self, ReloadHandles};

const VALUE_RELEASE: u64 = 0;
const VALUE_PRESS: u64 = 1;
const VALUE_REPEAT: u64 = 2;

/// HID Generic Desktop — mouse axes live here on composite BT devices.
const PAGE_GENERIC_DESKTOP: u32 = 0x01;

/// Set by the hotplug thread before `release_input`; main loop regrabs instead of exiting.
static HOTPLUG_RESEIZE: AtomicBool = AtomicBool::new(false);
/// Set when VirtualHID sink dies (sleep/wake or send_key rc=2); main loop recovers.
static SINK_RECOVER: AtomicBool = AtomicBool::new(false);
/// Whether physical keyboards are currently seized (watchdog must not double-release).
static INPUT_SEIZED: AtomicBool = AtomicBool::new(false);
/// Recoveries in the current window (circuit breaker).
static RECOVER_STREAK: AtomicU32 = AtomicU32::new(0);
/// When true, swap grave ↔ non_us_backslash for VirtualHID (see settings.iso_grave_swap).
static ISO_GRAVE_SWAP: AtomicBool = AtomicBool::new(false);

/// Keyboard product names suitable for `settings.devices` (excludes VirtualHID / pointers).
pub fn connected_keyboard_names() -> Result<Vec<String>, String> {
    ensure_root()?;

    if !driver_activated() {
        return Err(
            "Karabiner-DriverKit-VirtualHIDDevice is not activated.\n\
             See prerequisite.md / installation.md."
                .into(),
        );
    }

    let all = cached_hid_devices();
    if all.is_empty() {
        return Err(
            "no HID devices reported (is the VirtualHIDDevice daemon running?)".into(),
        );
    }

    let mut keyboards = Vec::new();
    for d in &all {
        if is_virtual_hid_name(&d.product_key) {
            continue;
        }
        if looks_like_pointer_peripheral(&d.product_key) {
            continue;
        }
        if !keyboards.iter().any(|n| n == &d.product_key) {
            keyboards.push(d.product_key.clone());
        }
    }
    keyboards.sort();
    Ok(keyboards)
}

/// Print HID product names useful for `settings.devices` (does not seize anything).
pub fn list_devices() -> Result<(), String> {
    list_devices_with_format(false)
}

/// One keyboard name per line (for menu bar / scripts).
pub fn list_devices_plain() -> Result<(), String> {
    list_devices_with_format(true)
}

fn list_devices_with_format(plain: bool) -> Result<(), String> {
    let keyboards = connected_keyboard_names()?;

    if plain {
        for name in &keyboards {
            println!("{name}");
        }
        return Ok(());
    }

    println!("Connected HID devices (DriverKit):");
    println!();
    println!("  Use a product-name substring in settings.devices, e.g.:");
    println!("    devices = [\"Apple Internal\"]");
    println!();

    if keyboards.is_empty() {
        println!("Keyboards (candidates for settings.devices):");
        println!("  (none)");
    } else {
        println!("Keyboards (candidates for settings.devices):");
        for name in &keyboards {
            println!("  • {name}");
        }
    }

    println!();
    println!("Also logged when the daemon runs: /var/log/keys-layer.log");
    Ok(())
}

/// karabiner-driverkit prints `virtual_hid_keyboard_ready true` to stdout on every
/// VirtualHID status push (~100k lines/day), which launchd appends to
/// /var/log/keys-layer.log. Our own diagnostics use stderr, so send stdout to
/// /dev/null for the daemon.
fn silence_driver_stdout() {
    use std::os::unix::io::AsRawFd;
    if let Ok(null) = fs::OpenOptions::new().write(true).open("/dev/null") {
        unsafe {
            libc::dup2(null.as_raw_fd(), libc::STDOUT_FILENO);
        }
    }
}

/// Run the DriverKit remapper until the process exits (or grab fails).
pub fn run(config_path: &Path) -> Result<(), String> {
    ensure_root()?;
    silence_driver_stdout();
    // First line of a session: the menu and keys-layer-ctl scan from here for
    // Privacy denials, which are logged before the "running" banner below.
    eprintln!("keys-layer starting");

    if !driver_activated() {
        return Err(
            "Karabiner-DriverKit-VirtualHIDDevice is not activated.\n\
             Install the driver pkg, then run:\n\
             sudo /Applications/.Karabiner-VirtualHIDDevice-Manager.app/Contents/MacOS/Karabiner-VirtualHIDDevice-Manager forceActivate\n\
             Enable it under System Settings → General → Login Items & Extensions → Driver Extensions.\n\
             Start the daemon (or install Karabiner-Elements which manages it)."
                .into(),
        );
    }

    let config = load_config(config_path).map_err(|e| e.to_string())?;
    let device_patterns = config.settings.devices.clone();
    let disabled_patterns = config.settings.disabled_devices.clone();
    let f_row_media_hashes = Arc::new(Mutex::new(device_hashes_matching(
        &config.settings.f_row_media_devices,
    )));
    let disabled_hashes = Arc::new(Mutex::new(device_hashes_matching(&disabled_patterns)));
    {
        let n = f_row_media_hashes.lock().expect("media lock").len();
        if n > 0 {
            eprintln!("F-row media (Fn/Globe) enabled for {n} device(s)");
        }
    }
    {
        let n = disabled_hashes.lock().expect("disabled lock").len();
        if n > 0 {
            eprintln!("muted keyboards (no input): {n} device(s)");
        }
    }
    set_iso_grave_swap(config.settings.iso_grave_swap);
    let devices = Arc::new(Mutex::new(device_patterns.clone()));
    let disabled_devices = Arc::new(Mutex::new(disabled_patterns.clone()));
    let f_row_media_devices = Arc::new(Mutex::new(config.settings.f_row_media_devices.clone()));
    let suppress_native_caps = config.is_native_disabled(&KeyName::new("caps_lock"));
    let engine = Arc::new(Mutex::new(Engine::new(config)));
    let started = Instant::now();

    // Only clear Caps Lock when config asks to suppress it; otherwise leave state alone.
    if suppress_native_caps {
        caps_lock::force_caps_lock_off();
    }

    if device_patterns.is_empty() {
        eprintln!(
            "warning: settings.devices is empty — seizing all keyboard-class HID devices.\n\
             Bluetooth mice (Logitech MX / M720, etc.) often expose a Keyboard interface;\n\
             seizing them freezes the cursor. Prefer an allowlist, e.g.\n\
               devices = [\"Apple Internal\"]\n\
             or devices = [\"Moonlander\"]"
        );
    }

    let seize_patterns = seize_pattern_list(&device_patterns, &disabled_patterns);

    // List plugged-in boards for the menu even if the virtual keyboard is still
    // coming up. fetch_devices does not need the sink.
    start_connected_publisher(config_path.to_path_buf());

    // register_device must happen before grab(). grab() is what starts the
    // VirtualHID client — is_sink_ready() stays false until that client connects.
    let (seized, initial_hashes) = loop {
        match seize_devices(&seize_patterns) {
            Ok(seized) => break seized,
            Err(err) => {
                eprintln!("{err} — retrying without holding the keyboard");
                thread::sleep(Duration::from_secs(2));
            }
        }
    };
    eprintln!("seized keyboards: {}", seized.join(", "));
    let seized_hashes = Arc::new(Mutex::new(initial_hashes));

    if !grab() {
        release();
        return Err(
            "grab failed — grant Input Monitoring + Accessibility to this binary, \
             run as root, and ensure no other remapper has an exclusive grab."
                .into(),
        );
    }

    struct Guard;
    impl Drop for Guard {
        fn drop(&mut self) {
            release();
        }
    }
    let _guard = Guard;

    // Ready callback is async. If VirtualHID is late (login), release input and
    // let the main loop reseize — do not exit, and do not wait before grab().
    if wait_for_sink(Duration::from_secs(20)) {
        INPUT_SEIZED.store(true, Ordering::SeqCst);
    } else {
        eprintln!(
            "VirtualHID sink not ready after grab — releasing keyboards and retrying"
        );
        release_input();
        SINK_RECOVER.store(true, Ordering::SeqCst);
    }

    let engine_tick = Arc::clone(&engine);
    let started_tick = started;
    thread::spawn(move || loop {
        thread::sleep(Duration::from_millis(10));
        let now_ms = started_tick.elapsed().as_millis() as u64;
        // Emit while holding the engine lock so tick output cannot interleave
        // with (or reorder against) events handled on the main thread.
        let mut eng = engine_tick.lock().expect("engine lock");
        let outputs = eng.tick(now_ms);
        emit_outputs(&outputs);
        drop(eng);
    });

    start_sink_watchdog();
    start_hotplug_watcher(
        Arc::clone(&devices),
        Arc::clone(&disabled_devices),
        Arc::clone(&disabled_hashes),
        Arc::clone(&f_row_media_devices),
        Arc::clone(&f_row_media_hashes),
        Arc::clone(&seized_hashes),
    );

    reload::start(
        config_path.to_path_buf(),
        Arc::clone(&engine),
        ReloadHandles {
            f_row_media_hashes: Arc::clone(&f_row_media_hashes),
            f_row_media_devices: Arc::clone(&f_row_media_devices),
            devices: Arc::clone(&devices),
            disabled_devices: Arc::clone(&disabled_devices),
            disabled_hashes: Arc::clone(&disabled_hashes),
        },
    );

    eprintln!(
        "keys-layer (DriverKit) running — {}\n\
         Hold F / Caps for layers. Requires sudo + Karabiner VirtualHIDDevice.\n\
         Config hot-reloads on save (or SIGHUP). New keyboards are seized automatically.\n\
         After sleep, VirtualHID is released/reseized automatically if the sink drops.\n\
         Ctrl-C to quit.",
        config_path.display()
    );

    loop {
        let mut event = DKEvent {
            value: 0,
            page: 0,
            code: 0,
            device_hash: 0,
        };
        let got = wait_key(&mut event);
        if got == 0 {
            let hotplug = HOTPLUG_RESEIZE.swap(false, Ordering::SeqCst);
            let sink = SINK_RECOVER.swap(false, Ordering::SeqCst);
            if hotplug || sink {
                INPUT_SEIZED.store(false, Ordering::SeqCst);
                let ctx = match (hotplug, sink) {
                    (true, true) => "hotplug+sink-loss",
                    (true, false) => "hotplug",
                    _ => "sink-loss",
                };
                let releases = {
                    let mut eng = engine.lock().expect("engine lock");
                    eng.release_all_held()
                };
                emit_outputs(&releases);
                if let Err(err) = recover_input_after_release(ctx) {
                    // Stay in-process and retry — do not exit (menu owns lifecycle).
                    eprintln!("{err} — retrying (keyboards stay released until VirtualHID is stable)");
                    thread::sleep(Duration::from_secs(5));
                    SINK_RECOVER.store(true, Ordering::SeqCst);
                }
                continue;
            }
            // Unexpected pipe close with no recover flag — ask for another sink recover
            // instead of dying (common when release raced the watchdog).
            eprintln!(
                "input pipe closed unexpectedly — treating as sink-loss and retrying"
            );
            SINK_RECOVER.store(true, Ordering::SeqCst);
            thread::sleep(Duration::from_secs(1));
            continue;
        }

        // Do NOT call is_sink_ready() on every key — Karabiner logs each check and
        // the IPC stalls typing (lag / stuck keys). The watchdog sets SINK_RECOVER.
        if SINK_RECOVER.load(Ordering::SeqCst) {
            let releases = {
                let mut eng = engine.lock().expect("engine lock");
                eng.release_all_held()
            };
            emit_outputs(&releases);
            release_for_recovery(
                "virtual keyboard sink lost — releasing physical keyboards \
                 so the Mac stays usable (will reseize when VirtualHID returns)",
            );
            // release_input closes the pipe; next wait_key returns 0.
            continue;
        }

        // Never feed mouse axes into VirtualHID keyboard (drops motion while
        // the device stays seized — skipping here avoids log spam / bad emits).
        if is_pointer_motion(event.page, event.code) {
            continue;
        }

        // settings.disabled_devices — seize the board but drop every event.
        if disabled_hashes
            .lock()
            .expect("disabled lock")
            .contains(&event.device_hash)
        {
            continue;
        }

        // Track Fn / Globe before forwarding non-keyboard pages.
        if event.page != PAGE_KEYBOARD {
            media_keys::note_modifier_event(event.page, event.code, event.value);
            emit_hid(event.page, event.code, event.value);
            continue;
        }
        if event.code == 0xffff_ffff || event.code == 0x1 {
            continue;
        }
        if event.value > VALUE_REPEAT {
            continue;
        }

        // F1–F12: on configured devices, apply Mac Fn/Globe media behavior.
        // Other keyboards keep real F-keys.
        if is_function_row(event.code) {
            let media_device = f_row_media_hashes
                .lock()
                .expect("media lock")
                .contains(&event.device_hash);
            if media_device && media_keys::want_media_for_f_row() {
                if let Some((page, code)) = media_keys::media_hid_for_f_usage(event.code) {
                    emit_hid(page, code, event.value);
                    continue;
                }
            }
            emit_hid(event.page, event.code, event.value);
            continue;
        }

        let Some(key) = usage_to_key_name(event.code) else {
            passthrough(&mut event);
            continue;
        };

        let now_ms = started.elapsed().as_millis() as u64;
        let input = match event.value {
            VALUE_RELEASE => InputEvent::KeyUp(key.clone()),
            VALUE_PRESS | VALUE_REPEAT => InputEvent::KeyDown(key.clone()),
            _ => continue,
        };

        // Single lock: decide intercept + handle + emit without racing the tick
        // thread (send_key mutates a non-thread-safe key set in the driver).
        {
            let mut eng = engine.lock().expect("engine lock");
            if !(eng.should_intercept(&key) || eng.is_native_disabled(&key)) {
                passthrough(&mut event);
            } else {
                // Physical Caps is seized — block OS toggle only when native=disable.
                // With native=enable, a quick tap emits caps_lock (IOHID toggle below).
                if key.as_str() == "caps_lock" && eng.is_native_disabled(&key) {
                    caps_lock::force_caps_lock_off();
                }
                let outputs = eng.handle(input, now_ms);
                emit_outputs(&outputs);
            }
        }
    }
}

fn ensure_root() -> Result<(), String> {
    let uid = unsafe { libc::geteuid() };
    if uid != 0 {
        return Err(
            "DriverKit backend must run as root (Karabiner IPC is root-only).\n\
             Try: sudo keys-layer\n\
             or:  sudo keys-layer ~/.config/keys-layer/config.toml"
                .into(),
        );
    }
    Ok(())
}

fn wait_for_sink(timeout: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if is_sink_ready() {
            return true;
        }
        thread::sleep(Duration::from_millis(100));
    }
    is_sink_ready()
}

/// Release seized keyboards once and ask the main loop to wait for VirtualHID.
fn release_for_recovery(reason: &str) {
    SINK_RECOVER.store(true, Ordering::SeqCst);
    if INPUT_SEIZED.swap(false, Ordering::SeqCst) {
        eprintln!("{reason}");
        release_input();
    }
}

/// After `release_input`, wait for the sink and reseize registered devices.
///
/// Safety: if VirtualHID flaps (common after sleep), we **stay released** for a
/// cooldown instead of reseizing into a half-dead sink (that bricks the keyboard).
/// Callers must retry on `Err` — do not exit the process (that turns remapping off).
fn recover_input_after_release(context: &str) -> Result<(), String> {
    let streak = RECOVER_STREAK.fetch_add(1, Ordering::SeqCst) + 1;
    if streak > 3 {
        // Short cooldown — long 5‑minute sleeps felt like "turned off after wake".
        let cooldown = Duration::from_secs(15);
        eprintln!(
            "{context}: {streak} recoveries in a row — keeping keyboards RELEASED \
             for {}s so the Mac stays usable, then retrying.",
            cooldown.as_secs()
        );
        thread::sleep(cooldown);
        RECOVER_STREAK.store(0, Ordering::SeqCst);
    }

    eprintln!("{context}: waiting for VirtualHID sink (common after sleep/wake)…");
    if !wait_for_sink(Duration::from_secs(120)) {
        return Err(format!(
            "{context}: virtual keyboard sink did not recover within 120s"
        ));
    }
    // After wake the sink often flickers ready→false; poll instead of a single check.
    eprintln!("{context}: sink seen — waiting for it to stay ready…");
    if !wait_for_sink_stable(Duration::from_secs(45), Duration::from_secs(2)) {
        eprintln!("{context}: sink not stable after settle — staying released");
        return Err(format!(
            "{context}: sink unstable after wake; left keyboards released"
        ));
    }
    if !regrab_input() {
        return Err(format!("{context}: regrab failed after sink recovery"));
    }
    // Verify sink still up right after grab; if not, release again immediately.
    thread::sleep(Duration::from_millis(500));
    if !is_sink_ready() {
        eprintln!("{context}: sink dropped right after regrab — releasing again");
        release_input();
        INPUT_SEIZED.store(false, Ordering::SeqCst);
        SINK_RECOVER.store(true, Ordering::SeqCst);
        return Err(format!(
            "{context}: sink died immediately after regrab; left keyboards released"
        ));
    }
    INPUT_SEIZED.store(true, Ordering::SeqCst);
    RECOVER_STREAK.store(0, Ordering::SeqCst);
    eprintln!("{context}: reseized keyboards — remapping active again");
    Ok(())
}

/// Wait until `is_sink_ready()` has been continuously true for `stable_for`.
fn wait_for_sink_stable(timeout: Duration, stable_for: Duration) -> bool {
    let start = Instant::now();
    let mut ready_since: Option<Instant> = None;
    while start.elapsed() < timeout {
        if is_sink_ready() {
            let since = ready_since.get_or_insert_with(Instant::now);
            if since.elapsed() >= stable_for {
                return true;
            }
        } else {
            ready_since = None;
        }
        thread::sleep(Duration::from_millis(200));
    }
    false
}

/// Poll VirtualHID + wall-clock jumps (sleep/wake). Prefer releasing early over
/// leaving the user with a dead keyboard.
fn start_sink_watchdog() {
    thread::spawn(|| {
        let mut last_wall = SystemTime::now();
        loop {
            thread::sleep(Duration::from_secs(1));
            maybe_truncate_log();
            let now_wall = SystemTime::now();
            let wall_gap = now_wall
                .duration_since(last_wall)
                .unwrap_or_default();
            last_wall = now_wall;

            // Sleep pauses this thread; on wake wall clock jumped by >> 1s.
            if wall_gap > Duration::from_secs(3) && INPUT_SEIZED.load(Ordering::SeqCst) {
                release_for_recovery(&format!(
                    "sink watchdog: wall-clock jump {}s (sleep/wake) — releasing \
                     keyboards; will reseize when VirtualHID is stable",
                    wall_gap.as_secs()
                ));
                continue;
            }

            if INPUT_SEIZED.load(Ordering::SeqCst) && !is_sink_ready() {
                release_for_recovery(
                    "sink watchdog: VirtualHID disconnected — releasing keyboards; \
                     will reseize when the sink returns",
                );
            }
        }
    });
}

/// Hashes of connected keyboards whose product name matches any pattern.
/// Empty `patterns` → no matches (used for `f_row_media_devices = []`).
pub(super) fn device_hashes_matching(patterns: &[String]) -> HashSet<u64> {
    if patterns.is_empty() {
        return HashSet::new();
    }
    matching_devices(patterns)
        .into_iter()
        .map(|d| d.hash)
        .collect()
}

/// Patterns to register with VirtualHID: remap allowlist ∪ muted boards.
/// Empty remap list still means “all keyboards” (ignore disabled for the empty
/// sentinel — muted boards are a subset of the full seize set).
fn seize_pattern_list(devices: &[String], disabled: &[String]) -> Vec<String> {
    if devices.is_empty() {
        return Vec::new();
    }
    let mut out = devices.to_vec();
    for d in disabled {
        if !out
            .iter()
            .any(|p| p.eq_ignore_ascii_case(d) || d.to_lowercase().contains(&p.to_lowercase()))
        {
            out.push(d.clone());
        }
    }
    out
}

fn is_virtual_hid_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("karabiner") || lower.contains("virtualhid")
}

/// BT mice often advertise a Keyboard usage page; seizing them steals X/Y reports
/// and freezes the cursor (Kanata #1636). Keep real keyboards (incl. Apple
/// "Keyboard / Trackpad"); skip pointer-first peripherals.
fn looks_like_pointer_peripheral(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    if n.contains("keyboard") {
        return false;
    }
    if n.contains("mouse") || n.contains("trackball") {
        return true;
    }
    if n.contains("trackpad") {
        return true;
    }
    const KNOWN: &[&str] = &[
        "mx master",
        "mx anywhere",
        "m720",
        "m585",
        "m590",
        "m510",
        "m705",
        "m215",
        "m185",
        "g pro x superlight",
        "g502",
        "g304",
        "g305",
        "magic mouse",
        "magic trackpad",
        "surface mouse",
        "thinkpad bluetooth laser",
    ];
    KNOWN.iter().any(|p| n.contains(p))
}

fn is_pointer_motion(page: u32, code: u32) -> bool {
    // Generic Desktop: X, Y, Z, Wheel, Motion Wakeup, …
    page == PAGE_GENERIC_DESKTOP
        && matches!(code, 0x30 | 0x31 | 0x32 | 0x33 | 0x34 | 0x35 | 0x36 | 0x37 | 0x38 | 0x48)
}

/// `fetch_devices` in karabiner-driverkit leaks one IOKit port per keyboard
/// on every call. Cache so a long session cannot drain the process port space
/// (that is what eventually stalls HID and kills the keyboard).
fn cached_hid_devices() -> Vec<karabiner_driverkit::DeviceData> {
    struct Snap {
        at: Instant,
        rows: Vec<(String, u32, u32, u64)>,
    }
    fn rows_to_devices(rows: &[(String, u32, u32, u64)]) -> Vec<karabiner_driverkit::DeviceData> {
        rows.iter()
            .map(|(product_key, vendor_id, product_id, hash)| karabiner_driverkit::DeviceData {
                product_key: product_key.clone(),
                vendor_id: *vendor_id,
                product_id: *product_id,
                hash: *hash,
            })
            .collect()
    }

    static CACHE: Mutex<Option<Snap>> = Mutex::new(None);
    const TTL: Duration = Duration::from_secs(30);

    let mut guard = CACHE.lock().expect("hid cache");
    if let Some(snap) = guard.as_ref() {
        if snap.at.elapsed() < TTL {
            return rows_to_devices(&snap.rows);
        }
    }
    let fresh = fetch_devices();
    *guard = Some(Snap {
        at: Instant::now(),
        rows: fresh
            .iter()
            .map(|d| (d.product_key.clone(), d.vendor_id, d.product_id, d.hash))
            .collect(),
    });
    fresh
}

fn maybe_truncate_log() {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    let mut last = LAST.lock().expect("log truncate");
    if last.is_some_and(|t| t.elapsed() < Duration::from_secs(60)) {
        return;
    }
    *last = Some(Instant::now());
    drop(last);
    let path = "/var/log/keys-layer.log";
    if fs::metadata(path).map(|m| m.len()).unwrap_or(0) > 2_000_000 && fs::write(path, "").is_ok() {
        eprintln!("truncated /var/log/keys-layer.log (kept under 2MB)");
    }
}

fn matching_devices(patterns: &[String]) -> Vec<karabiner_driverkit::DeviceData> {
    let available = cached_hid_devices()
        .into_iter()
        .filter(|d| !is_virtual_hid_name(&d.product_key))
        .filter(|d| !looks_like_pointer_peripheral(&d.product_key))
        .collect::<Vec<_>>();
    if patterns.is_empty() {
        return available;
    }
    available
        .into_iter()
        .filter(|d| {
            let name = d.product_key.to_lowercase();
            patterns
                .iter()
                .any(|p| name.contains(&p.to_lowercase()))
        })
        .collect()
}

/// Register keyboards to seize (always by hash/name — never `register_device("")`,
/// which would grab newly appeared mouse keyboard interfaces too).
/// Empty `patterns` → all non-pointer keyboard-class devices.
/// Returns (human-readable names, device hashes registered).
fn seize_devices(patterns: &[String]) -> Result<(Vec<String>, HashSet<u64>), String> {
    // One-shot log of pointer peripherals we refuse to seize.
    for d in cached_hid_devices() {
        if !is_virtual_hid_name(&d.product_key) && looks_like_pointer_peripheral(&d.product_key) {
            eprintln!(
                "skipping likely mouse/pointer (will not seize): {}",
                d.product_key
            );
        }
    }

    let matched = matching_devices(patterns);
    if matched.is_empty() {
        let available = cached_hid_devices()
            .into_iter()
            .filter(|d| !is_virtual_hid_name(&d.product_key))
            .collect::<Vec<_>>();
        if available.is_empty() {
            return Err(
                "no HID keyboards found (is the VirtualHIDDevice daemon running?)".into(),
            );
        }
        if !patterns.is_empty() {
            let names: Vec<_> = available.iter().map(|d| d.product_key.as_str()).collect();
            return Err(format!(
                "no keyboards matched devices = {patterns:?}\n\
                 Connected: {}\n\
                 Tip: use a product-name substring, e.g. devices = [\"Moonlander\"]",
                names.join(", ")
            ));
        }
        return Err(
            "no keyboards left to seize after skipping mouse/pointer devices.\n\
             Set settings.devices to your keyboard name explicitly."
                .into(),
        );
    }

    let mut seized_names = Vec::new();
    let mut hashes = HashSet::new();
    for device in &matched {
        let hash_id = format!("0x{:X}", device.hash);
        let ok = register_device(&hash_id) || register_device(&device.product_key);
        if ok {
            hashes.insert(device.hash);
            if !seized_names.iter().any(|s| s == &device.product_key) {
                seized_names.push(device.product_key.clone());
            }
        }
    }

    if seized_names.is_empty() {
        return Err(if patterns.is_empty() {
            "failed to register any keyboards with Karabiner DriverKit \
             (is the VirtualHIDDevice daemon running?)"
                .into()
        } else {
            format!("failed to register devices matching {patterns:?}")
        });
    }

    Ok((seized_names, hashes))
}

/// Publish connected keyboard names for the menu bar (no admin to read).
fn publish_connected_keyboards(config_path: &Path) {
    let names = match connected_keyboard_names() {
        Ok(n) => n,
        Err(_) => return,
    };
    let Some(dir) = config_path.parent() else {
        return;
    };
    let path = dir.join("connected_keyboards");
    let body = if names.is_empty() {
        String::new()
    } else {
        format!("{}\n", names.join("\n"))
    };
    if fs::write(&path, &body).is_err() {
        return;
    }
    // Match config.toml ownership so the menu (user) can always read it.
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        if let Ok(meta) = fs::metadata(config_path) {
            let uid = meta.uid();
            let gid = meta.gid();
            if let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()) {
                unsafe {
                    libc::chown(c_path.as_ptr(), uid, gid);
                }
            }
            let _ = fs::set_permissions(&path, PermissionsExt::from_mode(0o644));
        }
    }
}

fn start_connected_publisher(config_path: PathBuf) {
    thread::spawn(move || loop {
        publish_connected_keyboards(&config_path);
        // karabiner-driverkit leaks one IOKit port per device on every
        // fetch_devices() call. Keep this slow.
        thread::sleep(Duration::from_secs(30));
    });
}

/// Watch for newly connected keyboards and reseize without restarting the process.
fn start_hotplug_watcher(
    devices: Arc<Mutex<Vec<String>>>,
    disabled_devices: Arc<Mutex<Vec<String>>>,
    disabled_hashes: Arc<Mutex<HashSet<u64>>>,
    f_row_media_devices: Arc<Mutex<Vec<String>>>,
    f_row_media_hashes: Arc<Mutex<HashSet<u64>>>,
    seized_hashes: Arc<Mutex<HashSet<u64>>>,
) {
    thread::spawn(move || {
        // Track by product name so hash churn / VirtualHID rebuilds do not loop.
        let mut known_names: HashSet<String> = {
            let matched = {
                let remap = devices.lock().expect("devices lock").clone();
                let muted = disabled_devices.lock().expect("disabled lock").clone();
                matching_devices(&seize_pattern_list(&remap, &muted))
            };
            matched.into_iter().map(|d| d.product_key).collect()
        };

        loop {
            thread::sleep(Duration::from_secs(15));

            let remap = devices.lock().expect("devices lock").clone();
            let muted = disabled_devices.lock().expect("disabled lock").clone();
            let patterns = seize_pattern_list(&remap, &muted);
            let matched = matching_devices(&patterns);

            *disabled_hashes.lock().expect("disabled hashes") =
                device_hashes_matching(&muted);

            let newcomers: Vec<(u64, String)> = matched
                .iter()
                .filter(|d| !known_names.contains(&d.product_key))
                .map(|d| (d.hash, d.product_key.clone()))
                .collect();
            if newcomers.is_empty() {
                let mut known = seized_hashes.lock().expect("seized lock");
                known.clear();
                for d in &matched {
                    known.insert(d.hash);
                }
                continue;
            }

            let mut known = seized_hashes.lock().expect("seized lock");
            let mut new_names = Vec::new();

            // Always register newcomers by hash — never register_device("")
            // (that would seize BT mice that just appeared as keyboard-class).
            for (hash, name) in &newcomers {
                let hash_id = format!("0x{:X}", hash);
                let ok = register_device(&hash_id) || register_device(name);
                if ok {
                    known.insert(*hash);
                    known_names.insert(name.clone());
                    new_names.push(name.clone());
                } else {
                    eprintln!("hotplug: failed to register {name}");
                }
            }
            drop(known);

            if new_names.is_empty() {
                continue;
            }

            new_names.sort();
            new_names.dedup();
            eprintln!(
                "hotplug: new keyboard(s) — {} (reseizing…)",
                new_names.join(", ")
            );

            let media_patterns = f_row_media_devices.lock().expect("media devices").clone();
            *f_row_media_hashes.lock().expect("media hashes") =
                device_hashes_matching(&media_patterns);

            HOTPLUG_RESEIZE.store(true, Ordering::SeqCst);
            if INPUT_SEIZED.swap(false, Ordering::SeqCst) {
                release_input();
            }
            // Cooldown so a flaky regrab cannot spin.
            thread::sleep(Duration::from_secs(3));
        }
    });
}

fn passthrough(event: &mut DKEvent) {
    if event.page == PAGE_KEYBOARD {
        event.code = fix_iso_virtual_usage(event.code);
    }
    emit_hid(event.page, event.code, event.value);
}

/// Serializes every `send_key` call (driver key sets are not thread-safe).
static SEND_LOCK: Mutex<()> = Mutex::new(());

fn emit_hid(page: u32, code: u32, value: u64) {
    let _send = SEND_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut value = value;
    if value == VALUE_REPEAT {
        value = VALUE_PRESS;
    }
    let mut event = DKEvent {
        value,
        page,
        code,
        device_hash: 0,
    };
    let rc = send_key(&mut event);
    if rc == 2 {
        eprintln!("warning: virtual keyboard sink not ready (event dropped)");
        release_for_recovery(
            "send_key: VirtualHID sink not ready — releasing keyboards for recovery",
        );
    } else if rc == 1 && code != 0xffff_ffff {
        eprintln!("warning: unrecognized HID page={page:#x} code={code:#x}");
    }
}

pub(super) fn emit_outputs(outputs: &[OutputEvent]) {
    let _send = SEND_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    for out in outputs {
        let (name, value) = match out {
            OutputEvent::KeyDown(k) | OutputEvent::KeyRepeat(k) => (k, VALUE_PRESS),
            OutputEvent::KeyUp(k) => (k, VALUE_RELEASE),
        };

        if name.as_str() == "caps_lock" {
            if value == VALUE_PRESS {
                let on = caps_lock::get_caps_lock_state().unwrap_or(false);
                let _ = caps_lock::set_caps_lock_state(!on);
            }
            continue;
        }

        let Some(code) = key_name_to_usage(name) else {
            eprintln!("warning: unknown output key: {name}");
            continue;
        };

        let mut event = DKEvent {
            value,
            page: PAGE_KEYBOARD,
            code: fix_iso_virtual_usage(code),
            device_hash: 0,
        };

        let rc = send_key(&mut event);
        if rc == 2 {
            eprintln!("warning: virtual keyboard sink not ready");
            release_for_recovery(
                "send_key: VirtualHID sink not ready — releasing keyboards for recovery",
            );
        } else if rc == 1 {
            eprintln!("warning: unrecognized HID usage for {name}");
        }
    }
}

fn is_function_row(code: u32) -> bool {
    (0x3A..=0x45).contains(&code)
}

/// Optionally swap grave ↔ non_us_backslash for VirtualHID.
///
/// Older ISO VirtualHID setups needed this so ANSI boards type `/~ instead of
/// §/±. Current VirtualHID often reports as ANSI — swapping then *causes*
/// §/±. Controlled by `settings.iso_grave_swap` (default false).
pub(super) fn set_iso_grave_swap(enabled: bool) {
    ISO_GRAVE_SWAP.store(enabled, Ordering::SeqCst);
    if enabled {
        eprintln!("iso_grave_swap: on (grave ↔ non_us_backslash)");
    }
}

fn fix_iso_virtual_usage(code: u32) -> u32 {
    if !ISO_GRAVE_SWAP.load(Ordering::SeqCst) {
        return code;
    }
    match code {
        0x35 => 0x64,
        0x64 => 0x35,
        other => other,
    }
}

#[allow(dead_code)]
fn _touch_keyname(_: &KeyName) {}
