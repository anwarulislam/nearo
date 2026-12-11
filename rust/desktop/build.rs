fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=macos/status.m");
        println!("cargo:rerun-if-changed=macos/bluetooth.m");
        println!("cargo:rerun-if-changed=macos/photos.m");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=CoreBluetooth");
        println!("cargo:rustc-link-lib=framework=IOBluetooth");
        cc::Build::new()
            .file("macos/status.m")
            .file("macos/bluetooth.m")
            .file("macos/photos.m")
            .flag("-fobjc-arc")
            .compile("nearo_appkit");
        println!("cargo:rustc-link-lib=framework=ServiceManagement");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=FinderSync");
        println!("cargo:rustc-link-lib=framework=WebKit");
        println!("cargo:rustc-link-lib=framework=UserNotifications");
    }
}
