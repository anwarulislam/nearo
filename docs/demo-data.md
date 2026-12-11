# Open the demo workspace

On macOS, run `scripts/dev.sh --demo` from the Rust checkout. You can also double-click `Nearo Demo.app` beside `Nearo.app` in `.build/Build/Products/Debug` after running `scripts/dev.sh --build-only`.

On any desktop platform, launch `nearo-desktop --demo`. To start on a particular page, use a command such as `nearo-desktop --demo-section Photos`. The native Mac launch arguments `-NearoDemoData -NearoDemoSection photos` work too.

The demo opens with a Pixel 10, a Galaxy tablet, sample conversations, calls, contacts, notifications, transfers, and nine preview photos. It keeps sample changes in memory until you quit. Open the regular Nearo app to send files, run commands, or control a real phone.
