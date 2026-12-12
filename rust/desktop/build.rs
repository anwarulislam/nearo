fn main() {
    println!("cargo:rerun-if-env-changed=NEARO_BETA_NUMBER");
    println!("cargo:rerun-if-env-changed=NEARO_BUILD_NUMBER");
    let build = std::env::var("NEARO_BUILD_NUMBER").unwrap_or_else(|_| "3".into());
    println!("cargo:rustc-env=NEARO_BUILD_NUMBER={build}");
    let mut version = std::env::var("CARGO_PKG_VERSION").unwrap();
    if let Ok(number) = std::env::var("NEARO_BETA_NUMBER") {
        if !number.is_empty() {
            let beta = number.parse::<u32>().expect("invalid beta number");
            assert!(beta > 0, "expected a positive beta number");
            version.push_str(&format!("-beta.{beta}"));
        }
    }
    println!("cargo:rustc-env=NEARO_DISPLAY_VERSION={version}");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=macos/status.m");
        println!("cargo:rerun-if-changed=macos/remote.m");
        println!("cargo:rerun-if-changed=macos/bluetooth.m");
        println!("cargo:rerun-if-changed=macos/photos.m");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=CoreBluetooth");
        println!("cargo:rustc-link-lib=framework=IOBluetooth");
        cc::Build::new()
            .file("macos/status.m")
            .file("macos/remote.m")
            .file("macos/bluetooth.m")
            .file("macos/photos.m")
            .flag("-fobjc-arc")
            .compile("nearo_appkit");
        println!("cargo:rustc-link-lib=framework=ServiceManagement");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=QuartzCore");
        println!("cargo:rustc-link-lib=framework=FinderSync");
        println!("cargo:rustc-link-lib=framework=WebKit");
        println!("cargo:rustc-link-lib=framework=UserNotifications");
    }
}
