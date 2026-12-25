#![cfg(target_os = "macos")]

use crate::engine::matcher::{search_items, search_spotlight_files, SearchableItem};
use crate::engine::quick_eval::{
    generate_uuid_v4_string, is_hex_color, is_ipv4_addr, is_ipv4_cidr, is_unit_convert_query,
    parse_port_direct_query, parse_unix_timestamp_query, quick_offline_en_zh, try_eval_quick_math,
};
use crate::storage::crypto::generate_totp_code;
use crate::{
    bring_all_detached_windows_to_front, execute_system_command_internal, global_app_handle,
    handle_global_mouse_down_for_workbench, hotkey_token_to_keycode, kill_port_process_sync,
    now_unix_ms, open_super_panel_in_workbench, open_workbench_entry, scan_listening_ports_sync,
    spawn_detached_plugin_window_internal, toggle_launcher_window, write_macos_clipboard_text,
    AppState, PortListenEntry,
};
use std::collections::HashSet;
use std::ffi::{c_char, CStr, CString};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use tauri::{AppHandle, Manager};

extern "C" {
    pub fn omnibox_macos_init_native_core();
    pub fn omnibox_macos_register_hotkey(
        key_code: u32,
        carbon_modifiers: u32,
        enable_double_cmd: bool,
    ) -> i32;
    pub fn omnibox_macos_sync_launcher_config(config_json: *const c_char);
    pub fn omnibox_macos_show_native_launcher(
        initial_query_or_null: *const c_char,
        select_all: bool,
    );
    pub fn omnibox_macos_hide_native_launcher();
    pub fn omnibox_macos_is_native_launcher_visible() -> bool;
    pub fn omnibox_macos_is_native_launcher_key() -> bool;
    pub fn omnibox_macos_get_native_launcher_top_left(
        out_cocoa_x: *mut f64,
        out_cocoa_top_y: *mut f64,
        out_valid: *mut bool,
    );
    pub fn omnibox_macos_show_native_toast(message_utf8: *const c_char);
    pub fn omnibox_macos_refresh_native_results();
}

static PORT_CACHE: OnceLock<Mutex<(u64, Vec<PortListenEntry>, bool)>> = OnceLock::new();
static LOCAL_IP_CACHE: OnceLock<Mutex<(u64, String, bool)>> = OnceLock::new();

fn port_cache_lock() -> &'static Mutex<(u64, Vec<PortListenEntry>, bool)> {
    PORT_CACHE.get_or_init(|| Mutex::new((0, Vec::new(), false)))
}

fn local_ip_cache_lock() -> &'static Mutex<(u64, String, bool)> {
    LOCAL_IP_CACHE.get_or_init(|| Mutex::new((0, String::new(), false)))
}

fn get_cached_local_ip_async_refresh() -> String {
    let now = now_unix_ms();
    let mut need_refresh = false;
    let cur_ip = if let Ok(mut guard) = local_ip_cache_lock().lock() {
        if (guard.1.is_empty() || now.saturating_sub(guard.0) > 15_000) && !guard.2 {
            guard.2 = true;
            need_refresh = true;
        }
        guard.1.clone()
    } else {
        String::new()
    };

    if need_refresh {
        std::thread::spawn(move || {
            let ip = execute_system_command_internal("sys:copy-local-ip".to_string())
                .unwrap_or_default();
            let mut changed = false;
            if let Ok(mut guard) = local_ip_cache_lock().lock() {
                if !ip.is_empty() && guard.1 != ip {
                    guard.1 = ip;
                    changed = true;
                }
                guard.0 = now_unix_ms();
                guard.2 = false;
            }
            if changed {
                unsafe {
                    omnibox_macos_refresh_native_results();
                }
            }
        });
    }
    cur_ip
}

fn get_cached_ports_async_refresh(force: bool) -> Vec<PortListenEntry> {
    let now = now_unix_ms();
    let mut need_refresh = false;
    let snapshot = if let Ok(mut guard) = port_cache_lock().lock() {
        if (force || now.saturating_sub(guard.0) > 2_500) && !guard.2 {
            guard.2 = true;
            need_refresh = true;
        }
        guard.1.clone()
    } else {
        Vec::new()
    };

    if need_refresh {
        std::thread::spawn(move || {
            let list = scan_listening_ports_sync(false).unwrap_or_default();
            if let Ok(mut guard) = port_cache_lock().lock() {
                guard.0 = now_unix_ms();
                guard.1 = list;
                guard.2 = false;
            }
            unsafe {
                omnibox_macos_refresh_native_results();
            }
        });
    }
    snapshot
}

pub fn register_global_hotkey_macos(hotkey_str: &str) {
    let trimmed = hotkey_str.trim();
    if trimmed == "Double Command" || trimmed.contains("⌘⌘") {
        unsafe {
            omnibox_macos_register_hotkey(0, 0, true);
        }
        return;
    }

    // Carbon modifier flags:
    // cmdKey = 1 << 8 (256), shiftKey = 1 << 9 (512), optionKey = 1 << 11 (2048), controlKey = 1 << 12 (4096)
    let mut carbon_mods: u32 = 0;
    let mut key_code: Option<u16> = None;

    for part in trimmed.split('+').map(|s| s.trim()) {
        if part.is_empty() {
            continue;
        }
        match part.to_uppercase().as_str() {
            "COMMAND" | "CMD" | "META" | "⌘" => carbon_mods |= 1 << 8,
            "SHIFT" | "⇧" => carbon_mods |= 1 << 9,
            "OPTION" | "ALT" | "OPT" | "⌥" => carbon_mods |= 1 << 11,
            "CTRL" | "CONTROL" | "⌃" => carbon_mods |= 1 << 12,
            other => {
                key_code = hotkey_token_to_keycode(other);
            }
        }
    }

    // Default fallback to `Option + Space` (kVK_Space = 49, optionKey = 1 << 11)
    let (final_kc, final_mods) = match key_code {
        Some(kc) if carbon_mods != 0 || kc >= 96 => (kc as u32, carbon_mods),
        _ => (49_u32, 1_u32 << 11),
    };

    unsafe {
        omnibox_macos_register_hotkey(final_kc, final_mods, false);
    }
}

pub fn sync_native_launcher_settings(app_handle: &AppHandle) {
    let settings_val = app_handle
        .try_state::<AppState>()
        .and_then(|st| {
            st.db
                .lock()
                .ok()
                .and_then(|db| db.kv_get("system", "user-settings").ok().flatten())
        })
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok())
        .unwrap_or_else(|| serde_json::json!({}));

    let trigger_str = settings_val["superPanelMouseTrigger"]
        .as_str()
        .unwrap_or("长按鼠标右键");
    let trigger_mode: u32 = match trigger_str {
        "长按鼠标中键" => 1,
        "Ctrl + 鼠标右键" => 2,
        _ => 0,
    };

    let cfg = serde_json::json!({
        "themeMode": settings_val["themeMode"].as_str().unwrap_or("light"),
        "windowOpacity": settings_val["windowOpacity"].as_f64().unwrap_or(98.0),
        "hideOnBlur": settings_val["hideOnBlur"].as_bool().unwrap_or(true),
        "showRecentInSearch": settings_val["showRecentInSearch"].as_bool().unwrap_or(true),
        "searchBarMode": settings_val["searchBarMode"].as_str().unwrap_or("聚合模式"),
        "searchPlaceholder": settings_val["searchPlaceholder"].as_str().unwrap_or("搜索功能 / 本机应用 / 粘贴文本或输入算式"),
        "spaceToOpen": settings_val["spaceToOpen"].as_bool().unwrap_or(false),
        "autoClearWindow": settings_val["autoClearWindow"].as_str().unwrap_or("立即清空"),
        "autoPasteWindow": settings_val["autoPasteWindow"].as_str().unwrap_or("不自动粘贴"),
        "superPanelEnabled": settings_val["enableSuperPanel"].as_bool().unwrap_or(true),
        "superPanelHoldMs": settings_val["superPanelHoldMs"].as_u64().unwrap_or(250),
        "superPanelTriggerMode": trigger_mode,
    });

    if let Ok(c_str) = CString::new(cfg.to_string()) {
        unsafe {
            omnibox_macos_sync_launcher_config(c_str.as_ptr());
        }
    }
}

pub fn show_native_launcher_panel(initial_query: Option<&str>, select_all: bool) {
    match initial_query {
        Some(q) => {
            if let Ok(c_q) = CString::new(q) {
                unsafe {
                    omnibox_macos_show_native_launcher(c_q.as_ptr(), select_all);
                }
            }
        }
        None => unsafe {
            omnibox_macos_show_native_launcher(std::ptr::null(), select_all);
        },
    }
}

pub fn hide_native_launcher_panel() {
    unsafe {
        omnibox_macos_hide_native_launcher();
    }
}

pub fn show_native_toast_msg(msg: &str) {
    if let Ok(c_msg) = CString::new(msg) {
        unsafe {
            omnibox_macos_show_native_toast(c_msg.as_ptr());
        }
    }
}

fn short_grid_label(title: &str) -> String {
    let base = if let Some(idx) = title.find(" (") {
        &title[..idx]
    } else {
        title
    };
    base.replace("uTools 插件中心与沙箱挂载", "插件市场")
        .replace("插件应用市场", "插件市场")
        .replace("AI 助手与指令工作台", "AI 助手")
        .replace("2FA 验证码管理", "2FA 令牌")
        .replace("IP 与网络工作台", "IP 工作台")
        .replace("端口与进程管理", "端口管理")
        .replace("换算与格式工作台", "单位换算")
        .replace("文本对比", "文本比对")
        .replace("Google Chrome", "Chrome")
        .trim()
        .to_string()
}

fn format_local_datetime_simple(unix_sec: i64) -> String {
    // Fast thread-safe local date formatting via macOS `date -r` only when user types a 10/13-digit timestamp,
    // or pure UTC+8 arithmetic fallback (<0.001ms!)
    let local_sec = unix_sec + 8 * 3600;
    let days = local_sec.div_euclid(86_400);
    let rem = local_sec.rem_euclid(86_400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    // Howard Hinnant civil_from_days algorithm
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };

    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        year, m, d, hour, min, sec
    )
}

fn json_to_c_char_ptr(val: &serde_json::Value) -> *mut c_char {
    let s = serde_json::to_string(val).unwrap_or_else(|_| "[]".to_string());
    CString::new(s)
        .unwrap_or_else(|_| CString::new("[]").unwrap())
        .into_raw()
}

// ============================================================================
// Exported C-ABI Functions Called Directly by `macos_launcher.m`
// ============================================================================

#[no_mangle]
pub extern "C" fn rust_free_cstring(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn rust_on_global_hotkey_triggered() {
    if let Some(handle) = global_app_handle() {
        toggle_launcher_window(handle);
    }
}

#[no_mangle]
pub extern "C" fn rust_on_app_became_active() {
    if let Some(handle) = global_app_handle() {
        let main_vis = handle
            .get_webview_window("main")
            .and_then(|w| w.is_visible().ok())
            .unwrap_or(false);
        if !main_vis && !unsafe { omnibox_macos_is_native_launcher_visible() } {
            let _ = bring_all_detached_windows_to_front(handle, false);
        }
    }
}

#[no_mangle]
pub extern "C" fn rust_on_global_mouse_down(cg_x: f64, cg_y: f64) {
    if let Some(handle) = global_app_handle() {
        handle_global_mouse_down_for_workbench(handle, cg_x, cg_y);
    }
}

#[no_mangle]
pub extern "C" fn rust_on_super_panel_triggered() {
    if let Some(handle) = global_app_handle() {
        open_super_panel_in_workbench(handle);
    }
}

#[no_mangle]
pub extern "C" fn rust_native_get_recent_items_json(expanded: bool) -> *mut c_char {
    let Some(handle) = global_app_handle() else {
        return json_to_c_char_ptr(&serde_json::json!({ "totalCount": 0, "items": [] }));
    };
    let Some(state) = handle.try_state::<AppState>() else {
        return json_to_c_char_ptr(&serde_json::json!({ "totalCount": 0, "items": [] }));
    };

    let (frecency, settings_val) = if let Ok(db) = state.db.lock() {
        let frec = db.get_frecency_map();
        let set_val = db
            .kv_get("system", "user-settings")
            .ok()
            .flatten()
            .and_then(|r| serde_json::from_str::<serde_json::Value>(&r).ok())
            .unwrap_or_else(|| serde_json::json!({}));
        (frec, set_val)
    } else {
        (Default::default(), serde_json::json!({}))
    };

    let auto_pin = settings_val["autoPinFeature"].as_bool().unwrap_or(true);
    let is_list_mode = settings_val["searchBarMode"].as_str() == Some("列表模式");
    let disabled_set: HashSet<String> = settings_val["disabledAppIds"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();

    let all_items: Vec<SearchableItem> = state
        .items
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();

    let mut market_entry: Option<serde_json::Value> = None;
    let mut rest_entries: Vec<(i64, serde_json::Value)> = Vec::new();
    let mut order_idx: i64 = 0;

    for item in &all_items {
        if item.category == "command" || item.id == "plugin:user-center" {
            continue;
        }
        if item.category == "app" && disabled_set.contains(&item.id) {
            continue;
        }
        if item.id == "plugin:utools-hub" {
            market_entry = Some(serde_json::json!({
                "id": item.id,
                "title": "插件市场",
                "shortTitle": "插件市场",
                "subtitle": item.subtitle,
                "category": item.category,
                "icon": item.icon,
                "action_payload": item.action_payload,
            }));
            continue;
        }

        order_idx += 1;
        let freq = *frecency.get(&item.id).unwrap_or(&0);
        let score = if item.category == "plugin" {
            if auto_pin {
                500 + freq * 50
            } else {
                500 - order_idx
            }
        } else if auto_pin {
            300 + freq * 50
        } else {
            300 - order_idx
        };

        let short = short_grid_label(&item.title);
        rest_entries.push((
            score,
            serde_json::json!({
                "id": item.id,
                "title": item.title,
                "shortTitle": short,
                "subtitle": item.subtitle,
                "category": item.category,
                "icon": item.icon,
                "action_payload": item.action_payload,
            }),
        ));
    }

    if auto_pin {
        rest_entries.sort_by(|a, b| b.0.cmp(&a.0));
    }

    let mut combined: Vec<serde_json::Value> = Vec::with_capacity(rest_entries.len() + 1);
    if let Some(m) = market_entry {
        combined.push(m);
    }
    for (_, val) in rest_entries {
        combined.push(val);
    }

    let total_count = combined.len();
    let limit = if expanded {
        total_count
    } else if is_list_mode {
        6
    } else {
        10
    };
    let sliced: Vec<serde_json::Value> = combined.into_iter().take(limit).collect();

    json_to_c_char_ptr(&serde_json::json!({
        "totalCount": total_count,
        "items": sliced
    }))
}

#[no_mangle]
pub extern "C" fn rust_native_search_query_json(query_utf8: *const c_char) -> *mut c_char {
    if query_utf8.is_null() {
        return json_to_c_char_ptr(&serde_json::json!([]));
    }
    let raw_query = unsafe { CStr::from_ptr(query_utf8) }.to_string_lossy();
    let trimmed = raw_query.trim();
    if trimmed.is_empty() {
        return json_to_c_char_ptr(&serde_json::json!([]));
    }

    let Some(handle) = global_app_handle() else {
        return json_to_c_char_ptr(&serde_json::json!([]));
    };
    let Some(state) = handle.try_state::<AppState>() else {
        return json_to_c_char_ptr(&serde_json::json!([]));
    };

    let lower = trimmed.to_lowercase();

    // 0. Spotlight File Search Mode (`f <query>` or `find <query>`)
    if lower == "f" || lower == "find" {
        return json_to_c_char_ptr(&serde_json::json!([{
            "id": "file-mode:hint",
            "title": "Spotlight 本地文件聚焦搜索模式",
            "subtitle": "请继续输入空格与文件名关键词（如：f Cargo.toml / f package.json / f report）",
            "category": "file",
            "icon": "FolderGit2",
            "action_payload": "",
            "badge": "Spotlight"
        }]));
    }
    if lower.starts_with("f ") || lower.starts_with("find ") {
        let file_q = if lower.starts_with("find ") {
            trimmed[5..].trim()
        } else {
            trimmed[2..].trim()
        };
        if file_q.is_empty() {
            return json_to_c_char_ptr(&serde_json::json!([]));
        }
        let files = search_spotlight_files(file_q);
        let arr: Vec<serde_json::Value> = files
            .into_iter()
            .map(|f| {
                serde_json::json!({
                    "id": f.id,
                    "title": f.title,
                    "subtitle": f.subtitle,
                    "category": f.category,
                    "icon": f.icon,
                    "action_payload": f.action_payload,
                    "badge": f.badge,
                })
            })
            .collect();
        return json_to_c_char_ptr(&serde_json::Value::Array(arr));
    }

    // Load user settings, frecency, TOTP entries, and external uTools plugins from SQLite (<0.1ms)
    let (frecency, settings_val, totp_raw, ext_raw) = if let Ok(db) = state.db.lock() {
        (
            db.get_frecency_map(),
            db.kv_get("system", "user-settings")
                .ok()
                .flatten()
                .and_then(|r| serde_json::from_str::<serde_json::Value>(&r).ok())
                .unwrap_or_else(|| serde_json::json!({})),
            db.kv_get("authenticator", "totp-accounts").ok().flatten(),
            db.kv_get("utools-hub", "installed-plugins").ok().flatten(),
        )
    } else {
        (Default::default(), serde_json::json!({}), None, None)
    };

    let disabled_set: HashSet<String> = settings_val["disabledAppIds"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    let max_limit = settings_val["maxResultsCount"].as_u64().unwrap_or(14) as usize;
    let direct_totp = settings_val["directTotpInSearch"].as_bool().unwrap_or(true);
    let quick_translate = settings_val["quickTranslate"].as_bool().unwrap_or(true);
    let ai_quick_ask = settings_val["aiQuickAskEnabled"].as_bool().unwrap_or(true);

    let mut final_results: Vec<serde_json::Value> = Vec::new();

    // 1. Smart Port Query (`:3000`, `port 8080`, `kill 3000`, `端口 5173`)
    if let Some(port_num) = parse_port_direct_query(trimmed) {
        let port_list = get_cached_ports_async_refresh(false);
        let matched_ports: Vec<&PortListenEntry> =
            port_list.iter().filter(|p| p.port == port_num).collect();
        if !matched_ports.is_empty() {
            for pe in matched_ports {
                final_results.push(serde_json::json!({
                    "id": "quick:port-studio",
                    "title": format!("端口 :{} 正在监听 · {} (PID {})", pe.port, pe.display_name, pe.pid),
                    "subtitle": format!("{} {} · 内存 {:.1} MB · 运行 {} （按 Enter 进入管理）", pe.protocol, pe.raw_endpoint, pe.memory_mb, pe.elapsed_time),
                    "category": "plugin",
                    "icon": "Server",
                    "action_payload": format!("port:{}", pe.port),
                    "badge": if pe.is_public_exposed { "0.0.0.0 暴露" } else { "127.0.0.1 本机" }
                }));
                if !pe.is_system_protected {
                    final_results.push(serde_json::json!({
                        "id": "quick:port-kill",
                        "title": format!("立即释放端口 :{} — 终止 {} (PID {})", pe.port, pe.display_name, pe.pid),
                        "subtitle": format!("向进程 PID {} 发送终止信号并释放 :{} 端口（按 Enter 立即执行）", pe.pid, pe.port),
                        "category": "command",
                        "icon": "OctagonX",
                        "action_payload": format!("{}:{}:{}", pe.pid, pe.port, pe.display_name),
                        "badge": "Kill 进程"
                    }));
                }
            }
        } else {
            final_results.push(serde_json::json!({
                "id": "quick:port-studio",
                "title": format!("查询端口 :{} 监听状态", port_num),
                "subtitle": if !port_list.is_empty() {
                    format!("当前未检测到进程监听 :{} 端口（空闲） · 按 Enter 打开「端口与进程管理」", port_num)
                } else {
                    format!("正在扫描本机 :{} 端口占用情况... · 按 Enter 打开「端口与进程管理」", port_num)
                },
                "category": "plugin",
                "icon": "Server",
                "action_payload": format!("port:{}", port_num),
                "badge": "端口监控"
            }));
        }
    }

    // 2. Smart IPv4 / CIDR / Hex Color / Unix Timestamp / Unit Convert / JSON / Math / UUID / Now / Quick Translate
    if is_ipv4_cidr(trimmed) {
        final_results.push(serde_json::json!({
            "id": "quick:ip-studio",
            "title": format!("CIDR 子网划分计算：{}", trimmed),
            "subtitle": "打开「IP 与网络工作台」计算网络地址、广播地址、可用主机范围与 VLSM 拆分",
            "category": "plugin",
            "icon": "Globe",
            "action_payload": trimmed,
            "badge": "CIDR 直达"
        }));
    } else if is_ipv4_addr(trimmed) {
        final_results.push(serde_json::json!({
            "id": "quick:ip-studio",
            "title": format!("查询 IP 归属地 / 划分子网：{}", trimmed),
            "subtitle": "打开「IP 与网络工作台」查询全球地理位置、ASN 运营商或进行 CIDR 划分",
            "category": "plugin",
            "icon": "Globe",
            "action_payload": trimmed,
            "badge": "IP 直达"
        }));
    } else if is_hex_color(trimmed) {
        final_results.push(serde_json::json!({
            "id": "quick:unit-converter",
            "title": format!("颜色格式转换 ({})", trimmed.to_uppercase()),
            "subtitle": "打开「换算与格式工作台」查看 RGB / RGBA / HSL / CMYK / CSS 色值",
            "category": "plugin",
            "icon": "ArrowLeftRight",
            "action_payload": trimmed,
            "badge": "颜色转换"
        }));
    } else if let Some(unix_sec) = parse_unix_timestamp_query(trimmed) {
        let dt_str = format_local_datetime_simple(unix_sec);
        final_results.push(serde_json::json!({
            "id": "quick:unit-converter",
            "title": format!("时间戳转换：{} → {}", trimmed, dt_str),
            "subtitle": "打开「换算与格式工作台」查看 ISO8601、当天零点/末刻与多时区对照",
            "category": "plugin",
            "icon": "ArrowLeftRight",
            "action_payload": trimmed,
            "badge": "时间转换"
        }));
    } else if is_unit_convert_query(trimmed) {
        final_results.push(serde_json::json!({
            "id": "quick:unit-converter",
            "title": format!("全量单位换算 / 财务大写：{}", trimmed),
            "subtitle": "打开「换算与格式工作台」同屏查看公制、市制、英制单位换算矩阵",
            "category": "plugin",
            "icon": "ArrowLeftRight",
            "action_payload": trimmed,
            "badge": "换算直达"
        }));
    }

    if (trimmed.starts_with('{') && trimmed.ends_with('}'))
        || (trimmed.starts_with('[') && trimmed.ends_with(']'))
    {
        if serde_json::from_str::<serde_json::Value>(trimmed).is_ok() {
            final_results.push(serde_json::json!({
                "id": "quick:json",
                "title": "在 JSON 助手中打开并美化此 JSON",
                "subtitle": format!("已识别合法 JSON 结构 ({} 字符) — 按 Enter 立即格式化与分析", trimmed.len()),
                "category": "clipboard",
                "icon": "Braces",
                "action_payload": trimmed,
                "badge": "JSON 感知"
            }));
        }
    }

    if let Some(math_ans) = try_eval_quick_math(trimmed) {
        final_results.push(serde_json::json!({
            "id": "quick:math",
            "title": format!("= {}", math_ans),
            "subtitle": format!("算式实时求值：{} （按 Enter 复制结果，按 Tab 送入计算稿纸）", trimmed),
            "category": "calc",
            "icon": "Calculator",
            "action_payload": math_ans,
            "raw_expr": trimmed,
            "badge": "算式直达"
        }));
    }

    if lower == "uuid" || lower == "guid" {
        let uid = generate_uuid_v4_string();
        final_results.push(serde_json::json!({
            "id": "quick:uuid",
            "title": format!("UUID v4: {}", uid),
            "subtitle": "已生成标准随机 UUID v4 — 按 Enter 立即复制到剪贴板",
            "category": "command",
            "icon": "KeyRound",
            "action_payload": uid,
            "badge": "指令直达"
        }));
    } else if lower == "now" {
        let now_sec = (now_unix_ms() / 1000) as i64;
        let dt_str = format_local_datetime_simple(now_sec);
        final_results.push(serde_json::json!({
            "id": "quick:timestamp",
            "title": format!("当前时间戳：{} ({})", now_sec, dt_str),
            "subtitle": "秒级 Unix 时间戳 — 按 Enter 立即复制到剪贴板",
            "category": "command",
            "icon": "Clock",
            "action_payload": now_sec.to_string(),
            "badge": "指令直达"
        }));
    }

    if quick_translate && trimmed.len() >= 2 {
        if let Some(zh) = quick_offline_en_zh(trimmed) {
            final_results.push(serde_json::json!({
                "id": "quick:translate",
                "title": format!("译：{}", zh),
                "subtitle": format!("英文快速翻译 ({}) — 按 Enter 立即复制中文释义", trimmed),
                "category": "clipboard",
                "icon": "Globe",
                "action_payload": zh,
                "badge": "快速翻译"
            }));
        }
    }

    // 3. Custom Aliases Exact/Prefix Priority + Core Plugins + Local Apps + System Commands
    let all_items: Vec<SearchableItem> = state
        .items
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();

    let mut seen_ids: HashSet<String> = HashSet::new();
    if let Some(aliases_obj) = settings_val["aliases"].as_object() {
        for (alias_k, target_v) in aliases_obj {
            let ak = alias_k.trim().to_lowercase();
            if ak.is_empty() {
                continue;
            }
            if ak == lower || ak.starts_with(&lower) {
                if let Some(target_id) = target_v.as_str() {
                    if let Some(found) = all_items.iter().find(|it| it.id == target_id) {
                        if !disabled_set.contains(&found.id) && seen_ids.insert(found.id.clone()) {
                            final_results.push(serde_json::json!({
                                "id": found.id,
                                "title": found.title,
                                "subtitle": found.subtitle,
                                "category": found.category,
                                "icon": found.icon,
                                "action_payload": found.action_payload,
                                "badge": format!("别名: {}", ak)
                            }));
                        }
                    }
                }
            }
        }
    }

    // 4. Direct 2FA TOTP Live Code Search
    if direct_totp {
        if let Some(raw_totp_str) = totp_raw {
            if let Ok(totp_arr) = serde_json::from_str::<Vec<serde_json::Value>>(&raw_totp_str) {
                let is_2fa_kw = matches!(lower.as_str(), "2fa" | "totp" | "otp" | "验证码" | "令牌");
                for entry in totp_arr {
                    let issuer = entry["issuer"].as_str().unwrap_or("");
                    let account = entry["account"].as_str().unwrap_or("");
                    let secret = entry["secret"].as_str().unwrap_or("");
                    let period = entry["period"].as_u64().unwrap_or(30);
                    let digits = entry["digits"].as_u64().unwrap_or(6) as u32;
                    let id = entry["id"].as_str().unwrap_or("");

                    if secret.is_empty() {
                        continue;
                    }
                    if is_2fa_kw
                        || issuer.to_lowercase().contains(&lower)
                        || account.to_lowercase().contains(&lower)
                    {
                        if let Ok((code, remaining)) = generate_totp_code(secret, period, digits) {
                            final_results.push(serde_json::json!({
                                "id": format!("totp:{}", id),
                                "title": format!("{} ({})", issuer, account),
                                "subtitle": "2FA 动态验证码 — 按 Enter 立即复制 6 位验证码",
                                "category": "totp",
                                "icon": "ShieldCheck",
                                "action_payload": code,
                                "totpCode": code,
                                "totpRemaining": remaining,
                                "badge": "2FA 令牌"
                            }));
                        }
                    }
                }
            }
        }
    }

    // 5. External Mounted uTools Plugins
    if let Some(raw_ext_str) = ext_raw {
        if let Ok(ext_arr) = serde_json::from_str::<Vec<serde_json::Value>>(&raw_ext_str) {
            for ext in ext_arr {
                let ext_id = ext["id"].as_str().unwrap_or("");
                let name = ext["pluginName"].as_str().unwrap_or("");
                let desc = ext["description"].as_str().unwrap_or("");
                let cmds_match = ext["cmds"]
                    .as_array()
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str())
                            .any(|c| c.to_lowercase().contains(&lower))
                    })
                    .unwrap_or(false);
                if !ext_id.is_empty() && (name.to_lowercase().contains(&lower) || cmds_match) {
                    final_results.push(serde_json::json!({
                        "id": ext_id,
                        "title": name,
                        "subtitle": desc,
                        "category": "plugin",
                        "icon": "Blocks",
                        "action_payload": ext_id,
                        "badge": "扩展插件"
                    }));
                }
            }
        }
    }

    // 6. Standard Rust Matcher (`search_items`: Pinyin + Initials + Subsequence + Frecency)
    let matched = search_items(&all_items, trimmed, &frecency);
    let need_ip_enrich = matched
        .iter()
        .any(|m| m.id == "cmd:copy-local-ip" || m.id == "plugin:ip-studio");
    let cached_ip = if need_ip_enrich {
        get_cached_local_ip_async_refresh()
    } else {
        String::new()
    };

    for mut m in matched {
        if m.category == "app" && disabled_set.contains(&m.id) {
            continue;
        }
        if !seen_ids.insert(m.id.clone()) {
            continue;
        }
        if !cached_ip.is_empty() {
            if m.id == "cmd:copy-local-ip" {
                m.title = format!("查询并复制本机局域网 IP · {}", cached_ip);
                m.subtitle = format!(
                    "当前局域网 IPv4 地址：{} （按 Enter 立即复制到剪贴板）",
                    cached_ip
                );
            } else if m.id == "plugin:ip-studio" {
                m.subtitle = format!(
                    "本机出口 IP: {} · 查询公网出口 IP、多网卡路由与 CIDR 子网划分",
                    cached_ip
                );
            }
        }
        final_results.push(serde_json::json!({
            "id": m.id,
            "title": m.title,
            "subtitle": m.subtitle,
            "category": m.category,
            "icon": m.icon,
            "action_payload": m.action_payload,
            "badge": m.badge,
        }));
        if final_results.len() >= max_limit {
            break;
        }
    }

    // 7. AI Quick Ask Item (`? ...` / `ai ...` or fallback when <= 2 matches)
    let is_explicit_ai =
        trimmed.starts_with('?') || trimmed.starts_with('？') || lower.starts_with("ai ");
    if ai_quick_ask && trimmed.chars().count() >= 2 && (is_explicit_ai || final_results.len() <= 2) {
        let clean_q = if trimmed.starts_with('?') || trimmed.starts_with('？') {
            trimmed[trimmed.chars().next().unwrap().len_utf8()..].trim()
        } else if lower.starts_with("ai ") {
            trimmed[3..].trim()
        } else {
            trimmed
        };
        let prompt = if clean_q.is_empty() { trimmed } else { clean_q };
        let provider = settings_val["aiProvider"].as_str().unwrap_or("OpenAI");
        let model = settings_val["aiModelName"].as_str().unwrap_or("AI 模型");
        let ai_item = serde_json::json!({
            "id": "quick:ai-ask",
            "title": format!("向 {} 提问：{}", provider, prompt),
            "subtitle": format!("使用 {} 即时解答此问题（按 Enter 发送）", model),
            "category": "command",
            "icon": "Sparkles",
            "action_payload": prompt,
            "badge": "AI 助手"
        });
        if is_explicit_ai {
            final_results.insert(0, ai_item);
        } else {
            final_results.push(ai_item);
        }
    }

    json_to_c_char_ptr(&serde_json::Value::Array(final_results))
}

#[no_mangle]
pub extern "C" fn rust_native_execute_item(
    item_json_utf8: *const c_char,
    cmd_held: bool,
    tab_pressed: bool,
) {
    if item_json_utf8.is_null() {
        return;
    }
    let raw = unsafe { CStr::from_ptr(item_json_utf8) }.to_string_lossy();
    let Ok(item) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return;
    };

    let id = item["id"].as_str().unwrap_or("").to_string();
    let category = item["category"].as_str().unwrap_or("").to_string();
    let title = item["title"].as_str().unwrap_or("").to_string();
    let payload = item["action_payload"].as_str().unwrap_or("").to_string();

    if id == "file-mode:hint" || (payload.is_empty() && id != "quick:ai-ask") {
        return;
    }

    let Some(handle) = global_app_handle() else {
        return;
    };

    // Record usage frecency in SQLite
    if let Some(state) = handle.try_state::<AppState>() {
        if let Ok(db) = state.db.lock() {
            let _ = db.record_usage(&id);
        }
    }

    // 1. Local Application or File -> Pure native launch / Reveal in Finder (0 WebView overhead!)
    if category == "app" || category == "file" {
        hide_native_launcher_panel();
        if cmd_held {
            let _ = Command::new("open").arg("-R").arg(&payload).spawn();
        } else if payload.ends_with(".app") {
            let _ = Command::new("open").arg("-a").arg(&payload).spawn();
        } else {
            let _ = Command::new("open").arg(&payload).spawn();
        }
        return;
    }

    // 2. Math expression: Tab -> Send into CalcPad workbench; Enter -> Copy immediately + Native Toast
    if id == "quick:math" {
        if tab_pressed {
            let raw_expr = item["raw_expr"].as_str().unwrap_or(&payload).to_string();
            open_workbench_entry(handle, Some("calc-pad"), Some(&raw_expr), None, None);
        } else {
            write_macos_clipboard_text(&payload);
            show_native_toast_msg(&format!("已复制计算结果：{}", payload));
        }
        return;
    }

    // 3. Instant Clipboard Items (UUID / Timestamp / Offline Translate / 2FA TOTP)
    if id == "quick:uuid" || id == "quick:timestamp" || id == "quick:translate" {
        write_macos_clipboard_text(&payload);
        show_native_toast_msg(&format!("已复制到剪贴板：{}", payload));
        return;
    }
    if category == "totp" {
        write_macos_clipboard_text(&payload);
        show_native_toast_msg(&format!("已复制 {} 验证码：{}", title, payload));
        return;
    }

    // 4. One-Click Port Kill (`quick:port-kill`)
    if id == "quick:port-kill" {
        let parts: Vec<&str> = payload.splitn(3, ':').collect();
        if parts.len() >= 2 {
            let pid_num = parts[0].parse::<u32>().unwrap_or(0);
            let port_str = parts[1].to_string();
            let proc_name = parts.get(2).copied().unwrap_or("").to_string();
            if pid_num > 1 {
                std::thread::spawn(move || {
                    let res = match kill_port_process_sync(pid_num, false, false) {
                        Ok(msg) => Ok(msg),
                        Err(e) if e.contains("PERMISSION_DENIED_NEED_ADMIN") => {
                            kill_port_process_sync(pid_num, true, true)
                        }
                        Err(e) => Err(e),
                    };
                    match res {
                        Ok(_) => {
                            let _ = get_cached_ports_async_refresh(true);
                            show_native_toast_msg(&format!(
                                "已终止 {} (PID {})，端口 :{} 已释放",
                                proc_name, pid_num, port_str
                            ));
                        }
                        Err(err) => {
                            show_native_toast_msg(&format!("终止失败：{}", err));
                        }
                    }
                });
            }
        }
        return;
    }

    // 5. AI Quick Ask (`quick:ai-ask`)
    if id == "quick:ai-ask" {
        open_workbench_entry(handle, None, None, Some(&payload), None);
        return;
    }

    // 6. Smart Direct Payloads -> Open Target Workbench with Initial Payload
    if id == "quick:json" {
        open_workbench_entry(handle, Some("json-studio"), Some(&payload), None, None);
        return;
    }
    if id == "quick:ip-studio" {
        open_workbench_entry(handle, Some("ip-studio"), Some(&payload), None, None);
        return;
    }
    if id == "quick:port-studio" {
        open_workbench_entry(handle, Some("port-studio"), Some(&payload), None, None);
        return;
    }
    if id == "quick:unit-converter" {
        open_workbench_entry(handle, Some("unit-converter"), Some(&payload), None, None);
        return;
    }

    // 7. System Commands (`sys:*`)
    if category == "command" && payload.starts_with("sys:") {
        if payload == "sys:lock-screen" {
            hide_native_launcher_panel();
            let _ = execute_system_command_internal(payload);
            return;
        }
        match execute_system_command_internal(payload.clone()) {
            Ok(res_msg) => {
                if payload == "sys:copy-local-ip" {
                    let ip = res_msg.trim();
                    write_macos_clipboard_text(ip);
                    show_native_toast_msg(&format!("已复制本机局域网 IP：{}", ip));
                } else {
                    show_native_toast_msg(&res_msg);
                }
            }
            Err(e) => {
                show_native_toast_msg(&format!("指令执行失败：{}", e));
            }
        }
        return;
    }

    // 8. External uTools Plugin (`ext:*`)
    if id.starts_with("ext:") {
        if cmd_held {
            hide_native_launcher_panel();
            let h_clone = handle.clone();
            let ext_id = id.clone();
            let win_title = title.clone();
            tauri::async_runtime::spawn(async move {
                let _ = spawn_detached_plugin_window_internal(
                    "utools-runner".to_string(),
                    Some(ext_id),
                    win_title,
                    h_clone,
                )
                .await;
            });
        } else {
            open_workbench_entry(handle, Some("utools-runner"), None, None, Some(&id));
        }
        return;
    }

    // 9. Built-in Core Workbench Plugin (`category == "plugin"`)
    if category == "plugin" {
        if cmd_held {
            rust_native_open_shortcut_plugin_impl(handle, &payload, true);
        } else {
            open_workbench_entry(handle, Some(&payload), None, None, None);
        }
    }
}

#[no_mangle]
pub extern "C" fn rust_native_open_shortcut_plugin(
    plugin_id_utf8: *const c_char,
    detach_window: bool,
) {
    if plugin_id_utf8.is_null() {
        return;
    }
    let plugin_id = unsafe { CStr::from_ptr(plugin_id_utf8) }
        .to_string_lossy()
        .to_string();
    if let Some(handle) = global_app_handle() {
        rust_native_open_shortcut_plugin_impl(handle, &plugin_id, detach_window);
    }
}

fn rust_native_open_shortcut_plugin_impl(
    handle: &AppHandle,
    plugin_id: &str,
    detach_window: bool,
) {
    if detach_window {
        hide_native_launcher_panel();
        let title = match plugin_id {
            "calc-pad" => "计算稿纸 (Calc Pad)",
            "json-studio" => "JSON 助手 (JSON Studio)",
            "diff-viewer" => "文本对比 (Diff Viewer)",
            "authenticator" => "2FA 验证码管理 (Authenticator)",
            "password-vault" => "密码本 (Password Vault)",
            "ip-studio" => "IP 与网络工作台 (IP Studio)",
            "port-studio" => "端口与进程管理 (Port Studio)",
            "unit-converter" => "换算与格式工作台 (Unit & Format)",
            "ai-studio" => "AI 助手与指令工作台 (AI Studio)",
            "utools-hub" => "uTools 插件中心",
            "user-center" => "个人中心与偏好设置",
            _ => "OmniBox 独立窗口",
        }
        .to_string();
        let h_clone = handle.clone();
        let pid = plugin_id.to_string();
        tauri::async_runtime::spawn(async move {
            let _ = spawn_detached_plugin_window_internal(pid, None, title, h_clone).await;
        });
    } else {
        open_workbench_entry(handle, Some(plugin_id), None, None, None);
    }
}
