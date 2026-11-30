#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
scripts/build-mac.sh Release "$(uname -m)" "$PWD/dist/Nearo.app"
