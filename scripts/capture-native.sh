#!/bin/zsh
# Capture only the window owned by this isolated app process.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/dev.sh --build-only
mkdir -p .build/captures
run=$(mktemp -d "$PWD/.build/captures/run-XXXXXXXX")
profile=$(mktemp -d)
.build/Build/Products/Debug/Nearo.app/Contents/MacOS/Nearo --local-only --profile-dir "$profile" >"$run/host.log" 2>&1 &
host_pid=$!
trap 'kill "$host_pid" 2>/dev/null || true; wait "$host_pid" 2>/dev/null || true; rm -rf "$profile"' EXIT
xcrun clang -x objective-c -fobjc-arc -framework Foundation -framework CoreGraphics -o "$profile/find-window" - <<'OBJC'
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly,kCGNullWindowID));
        for (NSDictionary *w in list) {
            if ([w[(id)kCGWindowOwnerPID] intValue] == atoi(argv[1]) && [w[(id)kCGWindowLayer] intValue] == 0 &&
                [w[(id)kCGWindowBounds][@"Width"] intValue] >= 800) {
                printf("%u", [w[(id)kCGWindowNumber] unsignedIntValue]); break;
            }
        }
    }
}
OBJC
window_id=''
for attempt in {1..40}; do
  kill -0 "$host_pid"
  window_id=$("$profile/find-window" "$host_pid")
  [[ -z "$window_id" ]] || break
  sleep 0.25
done
[[ -n "$window_id" ]] || { echo 'Cannot find the isolated Nearo window.' >&2; exit 1; }
sleep 1
screencapture -x -o -l "$window_id" "$run/workspace.png"
sips -g pixelWidth -g pixelHeight "$run/workspace.png"
