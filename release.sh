#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$SCRIPT_DIR"
BUILD_SCRIPT="$REPO_DIR/install.sh"
BUILD_DIR="$REPO_DIR/build"

BIN_NAME="fancontrol"
OUTPUT_DIR="$REPO_DIR/dist"
FORMAT="tar.gz"
VERSION=""
ARCH="$(uname -m)"

SKIP_BUILD=0
DO_CLEAN=0
DO_STRIP=1
BUILD_SYSTEM=""
QBS_PROFILE=""
JOBS="$(nproc 2>/dev/null || echo 1)"

STAGING_DIR=""
cleanup() {
    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT

log() {
    printf '[release] %s\n' "$*"
}

warn() {
    printf '[release] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[release] ERROR: %s\n' "$*" >&2
    exit 1
}

detect_version() {
    local ver=""
    if [[ -f "$REPO_DIR/src/main.cpp" ]]; then
        ver="$(sed -nE 's/.*VERSION\s*=\s*"([^"]+)".*/\1/p' "$REPO_DIR/src/main.cpp" | head -n 1)"
    fi
    if [[ -z "$ver" && -f "$REPO_DIR/CMakeLists.txt" ]]; then
        ver="$(sed -nE 's/^project\([^)]*VERSION[[:space:]]+([^)[:space:]]+).*/\1/p' "$REPO_DIR/CMakeLists.txt" | head -n 1)"
    fi
    if [[ -z "$ver" ]] && command -v git >/dev/null 2>&1; then
        ver="$(git -C "$REPO_DIR" describe --tags --always 2>/dev/null || true)"
    fi
    printf '%s\n' "${ver:-0.0.0}"
}

usage() {
    cat <<EOF
Build and package a binary release archive for pc_fancontrol.

Usage:
  $(basename "$0") [OPTIONS]

Options:
  --version VER         Release version string (default: auto-detected from src/main.cpp)
  --arch ARCH           Target architecture label (default: ${ARCH})
  --output-dir DIR      Output directory for release artifacts (default: dist/)
  --format FMT          Archive format: tar.gz, tar.xz (default: ${FORMAT})
  --skip-build          Package existing build/fancontrol without rebuilding
  --no-strip            Do not strip symbols from the release binary
  --build-system MODE   Pass build backend to install.sh: auto, cmake, qbs, g++
  --cmake               Build using CMake
  --qbs                 Build using Qbs
  --qbs-profile NAME    Qbs profile to use (implies --qbs)
  --gxx                 Build directly with g++
  --clean               Clean build/ before building
  -j, --jobs N          Parallel build jobs (default: ${JOBS})
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || die "--version requires an argument"
            VERSION="$2"
            shift 2
            ;;
        --arch)
            [[ $# -ge 2 ]] || die "--arch requires an argument"
            ARCH="$2"
            shift 2
            ;;
        --output-dir)
            [[ $# -ge 2 ]] || die "--output-dir requires an argument"
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --format)
            [[ $# -ge 2 ]] || die "--format requires an argument (tar.gz, tar.xz)"
            FORMAT="$2"
            shift 2
            ;;
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        --no-strip)
            DO_STRIP=0
            shift
            ;;
        --build-system)
            [[ $# -ge 2 ]] || die "--build-system requires an argument"
            BUILD_SYSTEM="$2"
            shift 2
            ;;
        --cmake)
            BUILD_SYSTEM="cmake"
            shift
            ;;
        --qbs)
            BUILD_SYSTEM="qbs"
            shift
            ;;
        --qbs-profile)
            [[ $# -ge 2 ]] || die "--qbs-profile requires an argument"
            QBS_PROFILE="$2"
            [[ -n "$BUILD_SYSTEM" ]] || BUILD_SYSTEM="qbs"
            shift 2
            ;;
        --gxx)
            BUILD_SYSTEM="g++"
            shift
            ;;
        --clean)
            DO_CLEAN=1
            shift
            ;;
        -j|--jobs)
            [[ $# -ge 2 ]] || die "$1 requires an argument"
            JOBS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (use --help for usage)"
            ;;
    esac
done

case "$FORMAT" in
    tar.gz|tar.xz) ;;
    *) die "Unsupported --format '$FORMAT' (expected: tar.gz, tar.xz)" ;;
esac

[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "Invalid job count: $JOBS"

if [[ -z "$VERSION" ]]; then
    VERSION="$(detect_version)"
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    [[ -f "$BUILD_SCRIPT" ]] || die "Build script not found at $BUILD_SCRIPT"
    build_args=(--build-only -j "$JOBS")
    [[ "$DO_CLEAN" -eq 1 ]] && build_args+=(--clean)
    [[ -n "$BUILD_SYSTEM" ]] && build_args+=(--build-system "$BUILD_SYSTEM")
    [[ -n "$QBS_PROFILE" ]] && build_args+=(--qbs-profile "$QBS_PROFILE")

    log "Building release binary (version: $VERSION, arch: $ARCH)..."
    bash "$BUILD_SCRIPT" "${build_args[@]}"
fi

BUILT_BIN="$BUILD_DIR/$BIN_NAME"
[[ -x "$BUILT_BIN" ]] || die "Built binary not found at $BUILT_BIN"

PACKAGE_NAME="pc_fancontrol-${VERSION}-linux-${ARCH}"
STAGING_DIR="$(mktemp -d)"
PKG_DIR="$STAGING_DIR/$PACKAGE_NAME"

mkdir -p "$PKG_DIR/bin" "$PKG_DIR/config" "$OUTPUT_DIR"

install -Dm755 "$BUILT_BIN" "$PKG_DIR/bin/$BIN_NAME"
if [[ "$DO_STRIP" -eq 1 ]]; then
    if command -v strip >/dev/null 2>&1; then
        log "Stripping debug symbols from release binary..."
        strip --strip-unneeded "$PKG_DIR/bin/$BIN_NAME"
    else
        warn "'strip' not found; packaging unstripped binary"
    fi
fi

install -Dm644 "$REPO_DIR/config/fancontrol.yaml" "$PKG_DIR/config/fancontrol.yaml"
install -Dm644 "$REPO_DIR/config/fancontrol.service" "$PKG_DIR/config/fancontrol.service"
[[ -f "$REPO_DIR/LICENSE" ]] && install -Dm644 "$REPO_DIR/LICENSE" "$PKG_DIR/LICENSE"
[[ -f "$REPO_DIR/README.md" ]] && install -Dm644 "$REPO_DIR/README.md" "$PKG_DIR/README.md"

cat > "$PKG_DIR/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_SRC="$SCRIPT_DIR/bin/fancontrol"
SAMPLE_CONFIG="$SCRIPT_DIR/config/fancontrol.yaml"
SERVICE_TEMPLATE="$SCRIPT_DIR/config/fancontrol.service"

PREFIX="/usr"
BINDIR=""
SERVICE_DIR="/etc/systemd/system"
CONFIG_PATH="/etc/fancontrol.yaml"
SERVICE_NAME="fancontrol.service"

ACTION="install"
DO_ENABLE=1
DO_START=0
FORCE_CONFIG=0
PURGE_CONFIG=0

TMP_FILE=""
cleanup() { [[ -n "$TMP_FILE" ]] && rm -f "$TMP_FILE"; }
trap cleanup EXIT

log() { printf '[fancontrol] %s\n' "$*"; }
warn() { printf '[fancontrol] WARNING: %s\n' "$*" >&2; }
die() { printf '[fancontrol] ERROR: %s\n' "$*" >&2; exit 1; }

run_priv() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        die "Root privileges required for '$*'; run as root or install sudo"
    fi
}

usage() {
    cat <<USAGE
Install prebuilt pc_fancontrol binary and systemd service.

Usage:
  $(basename "$0") [OPTIONS]

Options:
  --uninstall           Stop/disable service and remove binary and unit file
  --purge               With --uninstall, also remove ${CONFIG_PATH}
  --start               Start/restart ${SERVICE_NAME} after installation
  --no-enable           Do not enable ${SERVICE_NAME} on boot
  --force-config        Overwrite existing config (saves backup as <config>.bak)
  --prefix DIR          Install prefix (default: /usr -> /usr/sbin/fancontrol)
  --bindir DIR          Binary directory (default: <prefix>/sbin)
  --service-dir DIR     Systemd unit directory (default: /etc/systemd/system)
  --config-path PATH    Config file path (default: /etc/fancontrol.yaml)
  -h, --help            Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --uninstall) ACTION="uninstall"; shift ;;
        --purge) PURGE_CONFIG=1; shift ;;
        --start) DO_START=1; shift ;;
        --no-enable) DO_ENABLE=0; shift ;;
        --force-config) FORCE_CONFIG=1; shift ;;
        --prefix) [[ $# -ge 2 ]] || die "--prefix requires an argument"; PREFIX="$2"; shift 2 ;;
        --bindir) [[ $# -ge 2 ]] || die "--bindir requires an argument"; BINDIR="$2"; shift 2 ;;
        --service-dir) [[ $# -ge 2 ]] || die "--service-dir requires an argument"; SERVICE_DIR="$2"; shift 2 ;;
        --config-path) [[ $# -ge 2 ]] || die "--config-path requires an argument"; CONFIG_PATH="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help for usage)" ;;
    esac
done

[[ -n "$BINDIR" ]] || BINDIR="${PREFIX%/}/sbin"
TARGET_BIN="${BINDIR%/}/fancontrol"
TARGET_SERVICE="${SERVICE_DIR%/}/${SERVICE_NAME}"

if [[ "$ACTION" == "uninstall" ]]; then
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && run_priv systemctl stop "$SERVICE_NAME"
        systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && run_priv systemctl disable "$SERVICE_NAME"
    fi
    if [[ -f "$TARGET_SERVICE" ]]; then
        run_priv rm -f "$TARGET_SERVICE"
        command -v systemctl >/dev/null 2>&1 && run_priv systemctl daemon-reload
    fi
    [[ -f "$TARGET_BIN" ]] && run_priv rm -f "$TARGET_BIN"
    if [[ "$PURGE_CONFIG" -eq 1 && -e "$CONFIG_PATH" ]]; then
        run_priv rm -f "$CONFIG_PATH"
    fi
    log "Uninstall complete."
    exit 0
fi

[[ -x "$BIN_SRC" ]] || die "Binary not found at $BIN_SRC"
log "Installing binary to $TARGET_BIN..."
run_priv install -Dm755 "$BIN_SRC" "$TARGET_BIN"

if [[ -e "$CONFIG_PATH" ]]; then
    if [[ "$FORCE_CONFIG" -eq 1 ]]; then
        run_priv cp -a "$CONFIG_PATH" "${CONFIG_PATH}.bak"
        run_priv install -Dm644 "$SAMPLE_CONFIG" "$CONFIG_PATH"
    else
        log "Preserving existing configuration at $CONFIG_PATH"
    fi
else
    log "Installing sample configuration to $CONFIG_PATH..."
    run_priv install -Dm644 "$SAMPLE_CONFIG" "$CONFIG_PATH"
    warn "Edit $CONFIG_PATH for your sensors and PWM channels before starting the service."
fi

TMP_FILE="$(mktemp)"
sed \
    -e "s|^ExecStart=.*|ExecStart=${TARGET_BIN}|" \
    -e "s|^ConditionPathExists=.*|ConditionPathExists=${CONFIG_PATH}|" \
    "$SERVICE_TEMPLATE" > "$TMP_FILE"

log "Installing systemd service to $TARGET_SERVICE..."
run_priv install -Dm644 "$TMP_FILE" "$TARGET_SERVICE"

if command -v systemctl >/dev/null 2>&1; then
    run_priv systemctl daemon-reload
    [[ "$DO_ENABLE" -eq 1 ]] && run_priv systemctl enable "$SERVICE_NAME"
    [[ "$DO_START" -eq 1 ]] && run_priv systemctl restart "$SERVICE_NAME"
fi

log "Installation complete."
[[ "$DO_START" -eq 0 ]] && log "Next steps: configure $CONFIG_PATH, then run: sudo systemctl start $SERVICE_NAME"
EOF
chmod 0755 "$PKG_DIR/install.sh"

ARCHIVE_FILE="${PACKAGE_NAME}.${FORMAT}"
ARCHIVE_PATH="$OUTPUT_DIR/$ARCHIVE_FILE"

log "Creating archive $ARCHIVE_PATH..."
case "$FORMAT" in
    tar.gz)
        tar --owner=0 --group=0 --numeric-owner -czf "$ARCHIVE_PATH" -C "$STAGING_DIR" "$PACKAGE_NAME"
        ;;
    tar.xz)
        tar --owner=0 --group=0 --numeric-owner -cJf "$ARCHIVE_PATH" -C "$STAGING_DIR" "$PACKAGE_NAME"
        ;;
esac

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$OUTPUT_DIR" && sha256sum "$ARCHIVE_FILE" > "${ARCHIVE_FILE}.sha256")
    log "Checksum: $(cat "${ARCHIVE_PATH}.sha256")"
fi

log "Release created: $ARCHIVE_PATH ($(du -h "$ARCHIVE_PATH" | cut -f1))"
