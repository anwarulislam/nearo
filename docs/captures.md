# Capture the current workspace

On a Mac with Screen Recording permission for the terminal, run `scripts/capture-native.sh` from the repository root. It builds the signed Debug app, opens its actual WebKit window with a temporary loopback-only profile and captures that window into `.build/captures/`. Each run has its own output directory.

The original launch gallery, including the widget and Control Center images, was produced at revision `237baae`. Its historical fixtures and capture scripts are available at that revision.
