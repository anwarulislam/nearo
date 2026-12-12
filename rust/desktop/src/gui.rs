use crate::{network, profile, web, workspace};
use std::sync::{Arc, Mutex};
use tao::{
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder},
    window::WindowBuilder,
};
use wry::{WebContext, WebViewBuilder};

#[cfg(windows)]
fn attach_terminal() {
    use windows_sys::Win32::{
        Foundation::INVALID_HANDLE_VALUE,
        System::Console::{AttachConsole, GetStdHandle, ATTACH_PARENT_PROCESS, STD_OUTPUT_HANDLE},
    };
    // GUI-subsystem programs only need a console for terminal entry points.
    // Preserve the stdout handle when a caller already redirected it.
    unsafe {
        let output = GetStdHandle(STD_OUTPUT_HANDLE);
        if output.is_null() || output == INVALID_HANDLE_VALUE {
            AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }
}

pub fn run() -> profile::Result<()> {
    #[cfg(windows)]
    if std::env::args_os()
        .skip(1)
        .any(|arg| matches!(arg.to_str(), Some("--browser" | "--help" | "-h")))
    {
        attach_terminal();
    }
    let mut args = std::env::args_os().skip(1);
    let mut dir = dirs::data_local_dir()
        .ok_or("No application data directory")?
        .join("Nearo")
        .join("desktop");
    #[cfg(target_os = "macos")]
    let mut control_name = None;
    let mut explicit = false;
    let mut browser = false;
    let mut local = false;
    let mut demo = false;
    let mut demo_page = "Overview";
    #[cfg(target_os = "macos")]
    if std::env::current_exe()?
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| plist::Value::from_file(p.join("Info.plist")).ok())
        .and_then(|p| p.as_dictionary()?.get("NearoDemoData")?.as_boolean())
        == Some(true)
    {
        demo = true;
    }
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--browser") => browser = true,
            Some("--demo" | "-NearoDemoData") => demo = true,
            Some("--demo-section" | "-NearoDemoSection") => {
                let section = args.next().ok_or("Missing demo section")?;
                demo_page = crate::demo::PAGES
                    .iter()
                    .copied()
                    .find(|p| section.to_str().is_some_and(|s| s.eq_ignore_ascii_case(p)))
                    .ok_or("Unknown demo section")?;
                demo = true;
            }
            #[cfg(target_os = "macos")]
            Some("--serve") => {
                browser = true;
                control_name = Some("desktop".to_string());
            }
            #[cfg(target_os = "macos")]
            Some("--profile") => {
                control_name = Some(
                    args.next()
                        .ok_or("Missing profile")?
                        .into_string()
                        .map_err(|_| "Invalid profile name")?,
                );
            }
            Some("--local-only") => local = true,
            Some("--profile-dir") => {
                explicit = true;
                dir = args.next().ok_or("Missing profile directory")?.into();
            }
            Some("--help" | "-h") => {
                println!(
                    "Usage: nearo-desktop [--browser] [--demo] [--demo-section SECTION] [--local-only] [--profile-dir DIRECTORY]"
                );
                return Ok(());
            }
            _ => return Err("Unknown option. Use --help.".into()),
        }
    }
    #[cfg(target_os = "macos")]
    let shipping = !explicit
        && std::env::current_exe()?
            .parent()
            .and_then(|p| p.parent())
            .is_some_and(|p| p.join("Info.plist").is_file());
    #[cfg(not(target_os = "macos"))]
    let _ = explicit;
    #[cfg(not(target_os = "macos"))]
    let shipping = false;
    let rt = tokio::runtime::Runtime::new()?;
    if demo {
        let url = rt.block_on(crate::demo::serve(demo_page))?;
        if browser {
            println!("{url}");
            return rt.block_on(std::future::pending());
        }
        return open_window(
            url,
            None,
            rt,
            false,
            #[cfg(target_os = "macos")]
            Box::new(|| true),
            Box::new(|_| Err("This action requires a live workspace.".into())),
        );
    }
    let webview_data = Some(dir.join("webview"));
    #[cfg(target_os = "macos")]
    if shipping && !browser && !local {
        use nearo_service::control::Endpoint;
        let endpoint = Endpoint::new("desktop")?;
        if endpoint.has_owner().unwrap_or(false) {
            let (reply, _) = endpoint.request(&serde_json::json!({"action":"web"}))?;
            let url = reply["webURL"]
                .as_str()
                .ok_or("Quit the previous Nearo service to upgrade")?;
            let parts = url::Url::parse(url)?;
            if parts.scheme() != "http"
                || parts.host_str() != Some("127.0.0.1")
                || parts.fragment().is_none()
            {
                return Err("Invalid local service address".into());
            }
            let status_endpoint = Endpoint::new("desktop")?;
            return open_window(
                url.into(),
                webview_data,
                rt,
                shipping,
                Box::new(move || {
                    status_endpoint
                        .request(&serde_json::json!({"action":"phoneConnected"}))
                        .is_ok_and(|(v, _)| v["connected"] == true)
                }),
                Box::new(move |op| {
                    endpoint.request(&serde_json::json!({"action":"command","operation":op}))?;
                    Ok(())
                }),
            );
        }
    }
    let (url, state) = start(
        &rt,
        dir,
        shipping,
        local,
        #[cfg(target_os = "macos")]
        control_name,
    )?;
    if browser {
        println!("{url}");
        #[cfg(target_os = "macos")]
        if shipping && !local {
            extern "C" {
                fn nearo_run_service();
            }
            unsafe {
                nearo_run_service();
            }
            return Ok(());
        }
        return rt.block_on(std::future::pending());
    }
    #[cfg(target_os = "macos")]
    let menu_state = state.clone();
    open_window(
        url,
        webview_data,
        rt,
        shipping,
        #[cfg(target_os = "macos")]
        Box::new(move || menu_state.lock().unwrap().phone_connected()),
        Box::new(move |op| state.lock().unwrap().edit_local(op)),
    )
}
fn start(
    rt: &tokio::runtime::Runtime,
    dir: std::path::PathBuf,
    shipping: bool,
    local: bool,
    #[cfg(target_os = "macos")] control_name: Option<String>,
) -> profile::Result<(String, workspace::Shared)> {
    #[cfg(not(target_os = "macos"))]
    let _ = shipping;
    #[cfg(target_os = "macos")]
    let listener = if let Some(name) = control_name.as_deref().or(shipping.then_some("desktop")) {
        Some(crate::mac_control::Listener::claim(name)?)
    } else {
        None
    };
    #[cfg(target_os = "macos")]
    let profile = if shipping {
        crate::mac_profile::open(dir.parent().unwrap())?
    } else {
        profile::Profile::open(dir.clone())?
    };
    #[cfg(not(target_os = "macos"))]
    let profile = profile::Profile::open(dir.clone())?;
    let state = Arc::new(Mutex::new(workspace::Workspace::new(profile)));
    #[cfg(target_os = "macos")]
    crate::mac_drive::register_owner(&state, rt.handle());
    #[cfg(target_os = "macos")]
    if shipping && !local {
        crate::mac_notices::register(&state);
        rt.spawn(crate::mac_system::monitor(state.clone()));
        crate::mac_call_ui::start(&state);
        rt.spawn(crate::mac_update::schedule(state.clone()));
        rt.spawn(crate::commands::monitor_shortcuts(state.clone()));
    }
    let clip_state = state.clone();
    if !local {
        std::thread::spawn(move || {
            let Ok(mut clipboard) = arboard::Clipboard::new() else {
                return;
            };
            let mut last = None;
            loop {
                let remote = {
                    let mut state = clip_state.lock().unwrap();
                    state.pending_clipboard.take().filter(|(id, g, _)| {
                        state.session_matches(id, *g) && state.profile.prefs.paired[id].clipboard
                    })
                };
                if let Some((_, _, v)) = remote {
                    if clipboard.set_text(v.clone()).is_ok() {
                        last = Some(v);
                    }
                }
                if let Ok(text) = clipboard.get_text() {
                    if last.as_ref() != Some(&text) {
                        clip_state
                            .lock()
                            .unwrap()
                            .sync_local_clipboard(&text, last.is_none());
                        last = Some(text);
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(500));
            }
        });
    }
    let url = rt.block_on(async {
        let net = network::Network::start(state.clone(), local).await?;
        let (url, _app) = web::serve(state.clone(), net.clone()).await?;
        #[cfg(target_os = "macos")]
        if shipping && !local {
            tokio::spawn(web::auto_mount(_app.clone()));
        }
        #[cfg(not(target_os = "macos"))]
        profile::save(&dir.join("workspace-url.json"), &url)?;
        #[cfg(target_os = "macos")]
        if let Some(listener) = listener {
            listener.run(state.clone(), net, _app, url.clone(), rt.handle().clone());
        }
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(url)
    })?;
    Ok((url, state))
}
type Edit = Box<dyn Fn(&serde_json::Value) -> profile::Result<()> + Send + Sync>;
fn open_window(
    url: String,
    webview_data: Option<std::path::PathBuf>,
    rt: tokio::runtime::Runtime,
    shipping: bool,
    #[cfg(target_os = "macos")] connected: Box<dyn Fn() -> bool + Send>,
    edit: Edit,
) -> profile::Result<()> {
    #[cfg(not(target_os = "macos"))]
    let _ = shipping;
    let event_loop = EventLoopBuilder::<(u64, Option<String>)>::with_user_event().build();
    #[cfg(target_os = "macos")]
    let event_loop = {
        use tao::platform::macos::{ActivationPolicy, EventLoopExtMacOS};
        let mut event_loop = event_loop;
        event_loop.set_activation_policy(ActivationPolicy::Accessory);
        event_loop
    };
    let proxy = event_loop.create_proxy();
    let icon = image::load_from_memory(include_bytes!(
        "../../../Nearo/Assets.xcassets/NearoLogo.imageset/NearoLogo.png"
    ))?
    .thumbnail(128, 128)
    .to_rgba8();
    let (width, height) = icon.dimensions();
    let icon = tao::window::Icon::from_rgba(icon.into_raw(), width, height)?;
    let window = WindowBuilder::new()
        .with_window_icon(Some(icon))
        .with_title("Nearo")
        .with_inner_size(tao::dpi::LogicalSize::new(1040., 700.));
    #[cfg(target_os = "macos")]
    let window = {
        use tao::platform::macos::WindowBuilderExtMacOS;
        window
            .with_min_inner_size(tao::dpi::LogicalSize::new(760., 520.))
            .with_transparent(true)
            .with_title_hidden(true)
            .with_titlebar_transparent(true)
            .with_fullsize_content_view(true)
            .with_traffic_light_inset(tao::dpi::LogicalPosition::new(19., 28.))
    };
    let window = window.build(&event_loop)?;
    #[cfg(target_os = "macos")]
    {
        use tao::platform::macos::WindowExtMacOS;
        extern "C" {
            fn nearo_install_status(
                window: *mut std::ffi::c_void,
                url: *const std::ffi::c_char,
                shipping: bool,
            );
            fn nearo_set_phone_connected(connected: bool);
        }
        let menu_url = std::ffi::CString::new(url.replacen("/#", "/menu#", 1))?;
        unsafe { nearo_install_status(window.ns_window(), menu_url.as_ptr(), shipping) };
        std::thread::spawn(move || {
            let mut last = false;
            loop {
                let online = connected();
                if online != last {
                    unsafe { nearo_set_phone_connected(online) };
                    last = online;
                }
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        });
    }
    let origin = url.split('#').next().unwrap().to_owned();
    let demo = webview_data.is_none();
    let mut context = WebContext::new(webview_data);
    let local_origin = origin.clone();
    let browser_url = url.clone();
    let builder = WebViewBuilder::new_with_web_context(&mut context)
        .with_incognito(demo)
        .with_initialization_script("window.nearoApp=true")
        .with_ipc_handler(move |request| {
            if request.uri().to_string().split('#').next() != Some(local_origin.as_str()) {
                return;
            }
            let Ok(action) = serde_json::from_str::<serde_json::Value>(request.body()) else {
                return;
            };
            #[cfg(target_os = "macos")]
            match action["name"].as_str() {
                Some("remoteWindow") => {
                    extern "C" {
                        fn nearo_remote_window(device: *const std::ffi::c_char);
                    }
                    if let Some(id) = action["device"].as_str().filter(|id| !id.is_empty()) {
                        if let Ok(device) = std::ffi::CString::new(id) {
                            unsafe { nearo_remote_window(device.as_ptr()) };
                        }
                    }
                    return;
                }
                Some("testPointer") => {
                    extern "C" {
                        fn nearo_test_pointer();
                    }
                    unsafe { nearo_test_pointer() };
                    return;
                }
                Some("windowDrag") => {
                    extern "C" {
                        fn nearo_drag_workspace();
                    }
                    unsafe { nearo_drag_workspace() };
                    return;
                }
                Some("windowAppearance") => {
                    extern "C" {
                        fn nearo_workspace_appearance(mode: i32);
                    }
                    let mode = match action["value"].as_str() {
                        Some("light") => 1,
                        Some("dark") => 2,
                        _ => 0,
                    };
                    unsafe { nearo_workspace_appearance(mode) };
                    return;
                }
                Some("getKdeConnect") => {
                    let url = match action["store"].as_str() {
                        Some("play") => {
                            "https://play.google.com/store/apps/details?id=org.kde.kdeconnect_tp"
                        }
                        Some("fdroid") => "https://f-droid.org/packages/org.kde.kdeconnect_tp/",
                        _ => return,
                    };
                    let _ = std::process::Command::new("/usr/bin/open").arg(url).spawn();
                    return;
                }
                _ => {}
            }
            let Some(ticket) = action["ticket"].as_u64() else {
                return;
            };
            if matches!(action["name"].as_str(), Some("openBrowser" | "openCredit")) {
                let url = if action["name"] == "openBrowser" {
                    &browser_url
                } else {
                    match action["id"].as_str() {
                        Some("author") => "https://github.com/anwarulislam",
                        Some("website") => "https://anwar.bd",
                        Some("source") => "https://github.com/anwarulislam/Nearo",
                        Some("issues") => "https://github.com/anwarulislam/Nearo/issues",
                        _ => return,
                    }
                };
                #[cfg(target_os = "macos")]
                let launched = std::process::Command::new("/usr/bin/open").arg(url).spawn();
                #[cfg(target_os = "linux")]
                let launched = std::process::Command::new("xdg-open").arg(url).spawn();
                #[cfg(windows)]
                let launched = std::process::Command::new("rundll32.exe")
                    .args(["url.dll,FileProtocolHandler", url])
                    .spawn();
                let _ = proxy.send_event((ticket, launched.err().map(|e| e.to_string())));
                return;
            }
            #[cfg(target_os = "macos")]
            let action = if action["name"] == "receiveFolder" && action["choose"] == true && !demo {
                extern "C" {
                    fn nearo_choose_folder() -> *mut libc::c_char;
                }
                let path = unsafe { nearo_choose_folder() };
                if path.is_null() {
                    let _ = proxy.send_event((ticket, None));
                    return;
                }
                let mut action = action;
                action["value"] = unsafe { std::ffi::CStr::from_ptr(path) }
                    .to_string_lossy()
                    .into_owned()
                    .into();
                unsafe { libc::free(path.cast()) };
                action
            } else {
                action
            };
            let local_setting = action["name"] == "setting"
                && matches!(
                    action["id"].as_str(),
                    Some(
                        "method"
                            | "adb"
                            | "shortcuts"
                            | "login"
                            | "awayLock"
                            | "mount"
                            | "notificationsPermission"
                            | "accessibilityPermission"
                            | "finderPermission"
                    )
                );
            if !local_setting
                && !matches!(
                    action["name"].as_str(),
                    Some("saveCommand" | "deleteCommand" | "duplicateCommand" | "receiveFolder")
                )
            {
                return;
            }
            let error = edit(&action).err().map(|e| e.to_string());
            let _ = proxy.send_event((ticket, error));
        })
        .with_url(&url)
        .with_navigation_handler(move |destination| {
            destination.split('#').next() == Some(origin.as_str())
        })
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
    #[cfg(target_os = "macos")]
    let builder = {
        use wry::WebViewBuilderExtDarwin;
        builder
            .with_transparent(true)
            .with_traffic_light_inset(tao::dpi::LogicalPosition::new(19., 28.))
            .with_initialization_script("window.nearoMac = true")
    };
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    let webview = builder.build(&window)?;
    #[cfg(target_os = "macos")]
    {
        use tao::platform::macos::WindowExtMacOS;
        extern "C" {
            fn nearo_install_backdrop(window: *mut std::ffi::c_void);
        }
        unsafe { nearo_install_backdrop(window.ns_window()) };
    }
    #[cfg(target_os = "linux")]
    let webview = {
        use tao::platform::unix::WindowExtUnix;
        use wry::WebViewBuilderExtUnix;
        builder.build_gtk(
            window
                .default_vbox()
                .ok_or("Missing GTK window container")?,
        )?
    };
    event_loop.run(move |event, _, flow| {
        let _keep_alive = (&webview, &context, &window, &rt);
        *flow = ControlFlow::Wait;
        if let Event::UserEvent((ticket, error)) = &event {
            let args = serde_json::json!([ticket, error]);
            let _ = webview.evaluate_script(&format!("window.nearoReply(...{args})"));
        }
        if let Event::WindowEvent {
            event: WindowEvent::CloseRequested,
            ..
        } = event
        {
            #[cfg(target_os = "macos")]
            window.set_visible(false);
            #[cfg(not(target_os = "macos"))]
            {
                *flow = ControlFlow::Exit;
            }
        }
    })
}
