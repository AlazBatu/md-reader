use notify::{Config, Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
#[cfg(target_os = "macos")]
use tauri::menu::PredefinedMenuItem;
use tauri::menu::{MenuBuilder, MenuItemBuilder, SubmenuBuilder};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_opener::OpenerExt;

const MARKDOWN_EXTS: &[&str] = &[
    "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdtxt", "mdtext", "txt",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Prefs {
    pub theme: String,
    pub font: String,
    pub font_size: i32,
    pub recent_paths: Vec<String>,
}

impl Default for Prefs {
    fn default() -> Self {
        Self {
            theme: "auto".into(),
            font: "sans".into(),
            font_size: 17,
            recent_paths: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PrefsUpdate {
    pub theme: Option<String>,
    pub font: Option<String>,
    pub font_size: Option<i32>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecentItem {
    pub name: String,
    pub path: String,
    pub display_path: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DocumentPayload {
    pub path: String,
    pub file_name: String,
    pub base_dir: String,
    pub content: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InitialState {
    pub platform: String,
    pub prefs: Prefs,
    pub recents: Vec<RecentItem>,
    pub document: Option<DocumentPayload>,
}

pub struct AppState {
    prefs: Mutex<Prefs>,
    current_file: Mutex<Option<PathBuf>>,
    last_content: Arc<Mutex<Option<String>>>,
    watcher: Mutex<Option<RecommendedWatcher>>,
    pending_open: Mutex<Option<PathBuf>>,
}

impl AppState {
    fn new(initial_file: Option<PathBuf>) -> Self {
        Self {
            prefs: Mutex::new(load_prefs()),
            current_file: Mutex::new(None),
            last_content: Arc::new(Mutex::new(None)),
            watcher: Mutex::new(None),
            pending_open: Mutex::new(initial_file),
        }
    }
}

fn prefs_file_path() -> Option<PathBuf> {
    dirs::config_dir().map(|d| d.join("mdreader").join("prefs.json"))
}

fn load_prefs() -> Prefs {
    let Some(path) = prefs_file_path() else {
        return Prefs::default();
    };
    fs::read_to_string(&path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Prefs>(&raw).ok())
        .map(|mut p| {
            p.font_size = p.font_size.clamp(13, 26);
            p.recent_paths.retain(|rp| Path::new(rp).is_file());
            p.recent_paths.truncate(8);
            p
        })
        .unwrap_or_default()
}

fn persist_prefs(prefs: &Prefs) {
    if let Some(path) = prefs_file_path() {
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(prefs) {
            let _ = fs::write(path, json);
        }
    }
}

fn format_recents(paths: &[String]) -> Vec<RecentItem> {
    let home = dirs::home_dir()
        .map(|h| h.to_string_lossy().to_string())
        .unwrap_or_default();

    paths
        .iter()
        .filter(|p| Path::new(p).is_file())
        .map(|p| {
            let path_obj = Path::new(p);
            let name = path_obj
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_else(|| p.clone());
            let display_path = if !home.is_empty() && p.starts_with(&home) {
                format!("~{}", &p[home.len()..])
            } else {
                p.clone()
            };
            RecentItem {
                name,
                path: p.clone(),
                display_path,
            }
        })
        .collect()
}

fn read_text_file(path: &Path) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|e| format!("Failed to read file: {e}"))?;
    Ok(match String::from_utf8(bytes) {
        Ok(s) => s,
        Err(e) => String::from_utf8_lossy(e.as_bytes()).into_owned(),
    })
}

fn is_markdown_like(path: &Path) -> bool {
    match path.extension().and_then(|e| e.to_str()) {
        Some(ext) => MARKDOWN_EXTS.contains(&ext.to_ascii_lowercase().as_str()),
        None => true,
    }
}

fn open_and_watch(
    app: &AppHandle,
    state: &AppState,
    raw_path: PathBuf,
) -> Result<DocumentPayload, String> {
    let canonical = fs::canonicalize(&raw_path).unwrap_or(raw_path);
    if !canonical.is_file() {
        return Err(format!("Not a file: {}", canonical.display()));
    }

    let content = read_text_file(&canonical)?;
    let file_name = canonical
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "MDReader".into());
    let base_dir = canonical
        .parent()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let path_str = canonical.to_string_lossy().to_string();

    // Update current file & cached content
    if let Ok(mut cf) = state.current_file.lock() {
        *cf = Some(canonical.clone());
    }
    if let Ok(mut lc) = state.last_content.lock() {
        *lc = Some(content.clone());
    }

    // Record in recent files
    if let Ok(mut prefs) = state.prefs.lock() {
        prefs.recent_paths.retain(|p| p != &path_str);
        prefs.recent_paths.insert(0, path_str.clone());
        prefs.recent_paths.truncate(8);
        persist_prefs(&prefs);
    }

    // Update native window title
    if let Some(win) = app.get_webview_window("main") {
        let _ = win.set_title(&file_name);
    }

    // Attach parent-directory watcher (handles atomic saves from editors)
    attach_file_watcher(app.clone(), state, canonical.clone());

    Ok(DocumentPayload {
        path: path_str,
        file_name,
        base_dir,
        content,
    })
}

fn attach_file_watcher(app: AppHandle, state: &AppState, target: PathBuf) {
    let Some(parent) = target.parent().map(|p| p.to_path_buf()) else {
        return;
    };
    let target_name = target.file_name().map(|n| n.to_os_string());
    let last_content = Arc::clone(&state.last_content);
    let last_emit = Arc::new(Mutex::new(Instant::now() - Duration::from_secs(1)));

    let target_for_cb = target.clone();
    let watcher_res = RecommendedWatcher::new(
        move |res: Result<Event, notify::Error>| {
            let Ok(event) = res else { return };
            match event.kind {
                EventKind::Modify(_) | EventKind::Create(_) | EventKind::Any => {}
                _ => return,
            }

            let matches_target = event.paths.iter().any(|p| {
                p == &target_for_cb
                    || (target_name.is_some() && p.file_name().map(|n| n.to_os_string()) == target_name)
            });
            if !matches_target {
                return;
            }

            // Simple debounce (120ms)
            if let Ok(mut ts) = last_emit.lock() {
                if ts.elapsed() < Duration::from_millis(120) {
                    return;
                }
                *ts = Instant::now();
            }

            let Ok(new_content) = read_text_file(&target_for_cb) else {
                return;
            };
            if let Ok(mut lc) = last_content.lock() {
                if lc.as_deref() == Some(new_content.as_str()) {
                    return;
                }
                *lc = Some(new_content.clone());
            }

            let payload = DocumentPayload {
                path: target_for_cb.to_string_lossy().to_string(),
                file_name: target_for_cb
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| "MDReader".into()),
                base_dir: target_for_cb
                    .parent()
                    .map(|p| p.to_string_lossy().to_string())
                    .unwrap_or_default(),
                content: new_content,
            };
            let _ = app.emit("file-changed", payload);
        },
        Config::default(),
    );

    if let Ok(mut watcher) = watcher_res {
        if watcher.watch(&parent, RecursiveMode::NonRecursive).is_ok() {
            if let Ok(mut slot) = state.watcher.lock() {
                *slot = Some(watcher);
            }
        }
    }
}

#[tauri::command]
fn get_initial_state(app: AppHandle, state: State<'_, AppState>) -> InitialState {
    let pending = state
        .pending_open
        .lock()
        .ok()
        .and_then(|mut p| p.take())
        .or_else(|| state.current_file.lock().ok().and_then(|p| p.clone()));
    let doc = pending.and_then(|path| open_and_watch(&app, &state, path).ok());

    let prefs = state.prefs.lock().map(|p| p.clone()).unwrap_or_default();
    let recents = format_recents(&prefs.recent_paths);
    let platform = if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "windows") {
        "windows"
    } else {
        "linux"
    }
    .to_string();

    InitialState {
        platform,
        prefs,
        recents,
        document: doc,
    }
}

#[tauri::command]
fn open_file_path(
    app: AppHandle,
    state: State<'_, AppState>,
    path: String,
) -> Result<DocumentPayload, String> {
    open_and_watch(&app, &state, PathBuf::from(path))
}

#[tauri::command]
fn open_relative_path(
    app: AppHandle,
    state: State<'_, AppState>,
    base_dir: String,
    href: String,
) -> Result<Option<DocumentPayload>, String> {
    let clean = href.split('#').next().unwrap_or(&href);
    let clean = clean.split('?').next().unwrap_or(clean);
    if clean.is_empty() {
        return Ok(None);
    }
    let candidate = Path::new(&base_dir).join(clean);
    if !candidate.exists() {
        return Ok(None);
    }
    if candidate.is_file() && is_markdown_like(&candidate) {
        let doc = open_and_watch(&app, &state, candidate)?;
        Ok(Some(doc))
    } else {
        let _ = app.opener().open_path(candidate.to_string_lossy().to_string(), None::<&str>);
        Ok(None)
    }
}

#[tauri::command]
fn reload_current_file(
    app: AppHandle,
    state: State<'_, AppState>,
) -> Result<Option<DocumentPayload>, String> {
    let path = state.current_file.lock().ok().and_then(|p| p.clone());
    match path {
        Some(p) => Ok(Some(open_and_watch(&app, &state, p)?)),
        None => Ok(None),
    }
}

#[tauri::command]
fn open_file_dialog(
    app: AppHandle,
    state: State<'_, AppState>,
) -> Result<Option<DocumentPayload>, String> {
    let picked = app
        .dialog()
        .file()
        .set_title("Open Markdown File")
        .add_filter("Markdown", MARKDOWN_EXTS)
        .blocking_pick_file();

    let Some(file_path) = picked else {
        return Ok(None);
    };
    let path_buf = file_path
        .into_path()
        .map_err(|e| format!("Invalid file path: {e}"))?;
    let doc = open_and_watch(&app, &state, path_buf)?;
    Ok(Some(doc))
}

#[tauri::command]
fn open_external_url(app: AppHandle, url: String) -> Result<(), String> {
    app.opener()
        .open_url(url, None::<&str>)
        .map_err(|e| format!("Failed to open URL: {e}"))
}

#[tauri::command]
fn reveal_current_file(app: AppHandle, state: State<'_, AppState>) -> Result<(), String> {
    let Some(path) = state.current_file.lock().ok().and_then(|p| p.clone()) else {
        return Ok(());
    };
    app.opener()
        .reveal_item_in_dir(path)
        .map_err(|e| format!("Failed to reveal file: {e}"))
}

#[tauri::command]
fn save_prefs(state: State<'_, AppState>, update: PrefsUpdate) -> Prefs {
    if let Ok(mut prefs) = state.prefs.lock() {
        if let Some(theme) = update.theme {
            prefs.theme = theme;
        }
        if let Some(font) = update.font {
            prefs.font = font;
        }
        if let Some(sz) = update.font_size {
            prefs.font_size = sz.clamp(13, 26);
        }
        persist_prefs(&prefs);
        return prefs.clone();
    }
    Prefs::default()
}

#[tauri::command]
fn clear_recents(state: State<'_, AppState>) {
    if let Ok(mut prefs) = state.prefs.lock() {
        prefs.recent_paths.clear();
        persist_prefs(&prefs);
    }
}

fn build_menu(app: &AppHandle) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    let open_item = MenuItemBuilder::with_id("file-open", "Open…")
        .accelerator("CmdOrCtrl+O")
        .build(app)?;
    let reload_item = MenuItemBuilder::with_id("file-reload", "Reload")
        .accelerator("CmdOrCtrl+R")
        .build(app)?;
    let reveal_item = MenuItemBuilder::with_id("file-reveal", "Reveal in File Manager")
        .accelerator("CmdOrCtrl+Shift+R")
        .build(app)?;
    let print_item = MenuItemBuilder::with_id("file-print", "Print / Save PDF…")
        .accelerator("CmdOrCtrl+P")
        .build(app)?;

    let file_menu = SubmenuBuilder::new(app, "File")
        .item(&open_item)
        .separator()
        .item(&reload_item)
        .item(&reveal_item)
        .separator()
        .item(&print_item)
        .separator()
        .close_window()
        .build()?;

    let find_item = MenuItemBuilder::with_id("edit-find", "Find in Document…")
        .accelerator("CmdOrCtrl+F")
        .build(app)?;
    let edit_menu = SubmenuBuilder::new(app, "Edit")
        .copy()
        .select_all()
        .separator()
        .item(&find_item)
        .build()?;

    let toc_item = MenuItemBuilder::with_id("view-toc", "Table of Contents")
        .accelerator("CmdOrCtrl+T")
        .build(app)?;
    let font_item = MenuItemBuilder::with_id("view-font", "Toggle Sans / Serif")
        .accelerator("CmdOrCtrl+Shift+F")
        .build(app)?;
    let zoom_in = MenuItemBuilder::with_id("view-zoom-in", "Increase Font Size")
        .accelerator("CmdOrCtrl+=")
        .build(app)?;
    let zoom_out = MenuItemBuilder::with_id("view-zoom-out", "Decrease Font Size")
        .accelerator("CmdOrCtrl+-")
        .build(app)?;
    let zoom_reset = MenuItemBuilder::with_id("view-zoom-reset", "Default Font Size")
        .accelerator("CmdOrCtrl+0")
        .build(app)?;

    let theme_auto = MenuItemBuilder::with_id("theme-auto", "System (Auto)").build(app)?;
    let theme_light = MenuItemBuilder::with_id("theme-light", "Light").build(app)?;
    let theme_sepia = MenuItemBuilder::with_id("theme-sepia", "Sepia (Paper)").build(app)?;
    let theme_dark = MenuItemBuilder::with_id("theme-dark", "Dark").build(app)?;
    let theme_menu = SubmenuBuilder::new(app, "Theme")
        .item(&theme_auto)
        .item(&theme_light)
        .item(&theme_sepia)
        .item(&theme_dark)
        .build()?;

    let view_menu = SubmenuBuilder::new(app, "View")
        .item(&toc_item)
        .item(&font_item)
        .separator()
        .item(&zoom_in)
        .item(&zoom_out)
        .item(&zoom_reset)
        .separator()
        .item(&theme_menu)
        .build()?;

    let mut builder = MenuBuilder::new(app);
    #[cfg(target_os = "macos")]
    {
        let app_menu = SubmenuBuilder::new(app, "MDReader")
            .about(None)
            .separator()
            .hide()
            .hide_others()
            .show_all()
            .separator()
            .quit()
            .build()?;
        builder = builder.item(&app_menu);
    }

    builder = builder
        .item(&file_menu)
        .item(&edit_menu)
        .item(&view_menu);

    #[cfg(target_os = "macos")]
    {
        let window_menu = SubmenuBuilder::new(app, "Window")
            .item(&PredefinedMenuItem::minimize(app, None)?)
            .item(&PredefinedMenuItem::maximize(app, None)?)
            .build()?;
        builder = builder.item(&window_menu);
    }

    builder.build()
}

fn parse_cli_file() -> Option<PathBuf> {
    std::env::args()
        .skip(1)
        .find(|a| !a.starts_with('-'))
        .map(PathBuf::from)
        .filter(|p| p.is_file())
}

pub fn run() {
    let initial_file = parse_cli_file();

    let app = tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(AppState::new(initial_file))
        .invoke_handler(tauri::generate_handler![
            get_initial_state,
            open_file_path,
            open_relative_path,
            reload_current_file,
            open_file_dialog,
            open_external_url,
            reveal_current_file,
            save_prefs,
            clear_recents,
        ])
        .setup(|app| {
            let mut win_builder = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("MDReader")
                .inner_size(900.0, 740.0)
                .min_inner_size(480.0, 420.0)
                .center()
                .resizable(true);

            #[cfg(target_os = "macos")]
            {
                win_builder = win_builder
                    .title_bar_style(tauri::TitleBarStyle::Overlay)
                    .hidden_title(true);
            }

            win_builder.build()?;

            let menu = build_menu(app.handle())?;
            app.set_menu(menu)?;

            app.on_menu_event(|handle, event| {
                let id = event.id().as_ref();
                match id {
                    "file-open" => {
                        let _ = handle.emit("menu-action", "open");
                    }
                    "file-reload" => {
                        let _ = handle.emit("menu-action", "reload");
                    }
                    "file-reveal" => {
                        let state = handle.state::<AppState>();
                        let _ = reveal_current_file(handle.clone(), state);
                    }
                    "file-print" => {
                        let _ = handle.emit("menu-action", "print");
                    }
                    "edit-find" => {
                        let _ = handle.emit("menu-action", "find");
                    }
                    "view-toc" => {
                        let _ = handle.emit("menu-action", "toc");
                    }
                    "view-font" => {
                        let _ = handle.emit("menu-action", "font");
                    }
                    "view-zoom-in" => {
                        let _ = handle.emit("menu-action", "zoom-in");
                    }
                    "view-zoom-out" => {
                        let _ = handle.emit("menu-action", "zoom-out");
                    }
                    "view-zoom-reset" => {
                        let _ = handle.emit("menu-action", "zoom-reset");
                    }
                    "theme-auto" | "theme-light" | "theme-sepia" | "theme-dark" => {
                        let _ = handle.emit("menu-action", id);
                    }
                    _ => {}
                }
            });

            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building MDReader");

    app.run(|handle, event| {
        #[cfg(target_os = "macos")]
        if let tauri::RunEvent::Opened { urls } = event {
            if let Some(first) = urls.into_iter().find_map(|u| u.to_file_path().ok()) {
                let state = handle.state::<AppState>();
                if let Ok(doc) = open_and_watch(handle, &state, first.clone()) {
                    if handle.emit("file-opened", doc).is_err() {
                        if let Ok(mut pending) = state.pending_open.lock() {
                            *pending = Some(first);
                        }
                    }
                }
                if let Some(win) = handle.get_webview_window("main") {
                    let _ = win.set_focus();
                }
            }
        }
        #[cfg(not(target_os = "macos"))]
        let _ = (handle, event);
    });
}
