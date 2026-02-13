#!/bin/bash
# Gowin build wrapper for Tang Primer 20K
# Handles library compatibility on Debian trixie
# Usage: ./gowin_build.sh [demo]
#   demo: blink (default), add

set -e

DEMO=${1:-blink}
GOWIN_HOME="$HOME/gowin"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Library fixes for Debian trixie
export LD_PRELOAD=/lib/x86_64-linux-gnu/libfreetype.so.6
export QT_QPA_PLATFORM=offscreen

cd "$SCRIPT_DIR"

# Select build script based on demo
case "$DEMO" in
    blink)
        BUILD_TCL="build.tcl"
        echo "Building blink demo (toolchain validation)..."
        ;;
    add)
        BUILD_TCL="build_add.tcl"
        echo "Building FLUID add.json demo (2 + 3 = 5)..."
        ;;
    *)
        echo "Unknown demo: $DEMO"
        echo "Usage: $0 [blink|add]"
        exit 1
        ;;
esac

# Run Gowin build
"$GOWIN_HOME/IDE/bin/gw_sh" "$BUILD_TCL"

# Copy bitstream to build directory
if [ -f impl/pnr/project.fs ]; then
    mkdir -p "$PROJECT_DIR/build"
    cp impl/pnr/project.fs "$PROJECT_DIR/build/"
    echo ""
    echo "Bitstream ready: build/project.fs"
    echo "Flash with: make flash"
fi
