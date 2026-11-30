#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
mod network;
mod photos;
mod profile;
mod tls;
mod transfer;
mod web;
mod workspace;
use std::sync::{Arc, Mutex};
use tao::{
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoop},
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

fn main() -> profile::Result<()> {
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
    let mut browser = false;
    let mut local = false;
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--browser") => browser = true,
            Some("--local-only") => local = true,
            Some("--profile-dir") => dir = args.next().ok_or("Missing profile directory")?.into(),
            Some("--help" | "-h") => {
                println!(
                    "Usage: nearo-desktop [--browser] [--local-only] [--profile-dir DIRECTORY]"
                );
                return Ok(());
            }
            _ => return Err("Unknown option. Use --help.".into()),
        }
    }
    let webview_data = dir.join("webview");
    let rt = tokio::runtime::Runtime::new()?;
    let state = Arc::new(Mutex::new(workspace::Workspace::new(
        profile::Profile::open(dir)?,
    )));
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
        web::serve(state, net).await
    })?;
    if browser {
        println!("{url}");
        return rt.block_on(std::future::pending());
    }
    let event_loop = EventLoop::new();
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
        .with_inner_size(tao::dpi::LogicalSize::new(1040., 700.))
        .build(&event_loop)?;
    let origin = url.split('#').next().unwrap().to_owned();
    let mut context = WebContext::new(Some(webview_data));
    let builder = WebViewBuilder::new_with_web_context(&mut context)
        .with_url(&url)
        .with_navigation_handler(move |destination| {
            destination.split('#').next() == Some(origin.as_str())
        })
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    let webview = builder.build(&window)?;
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
        if let Event::WindowEvent {
            event: WindowEvent::CloseRequested,
            ..
        } = event
        {
            *flow = ControlFlow::Exit;
        }
    })
}
