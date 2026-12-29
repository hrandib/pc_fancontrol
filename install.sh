#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$SCRIPT_DIR"
BUILD_DIR="$REPO_DIR/build"

BIN_NAME="fancontrol"
SERVICE_NAME="fancontrol.service"
SAMPLE_CONFIG="$REPO_DIR/config/fancontrol.yaml"
SERVICE_TEMPLATE="$REPO_DIR/config/fancontrol.service"

PREFIX="/usr"
BINDIR=""
SERVICE_DIR="/etc/systemd/system"
CONFIG_PATH="/etc/fancontrol.yaml"

ACTION="install"
DO_BUILD=1
DO_ENABLE=1
DO_START=0
DO_CLEAN=0
FORCE_CONFIG=0
PURGE_CONFIG=0
BUILD_SYSTEM="auto"
QBS_PROFILE=""
JOBS="$(nproc 2>/dev/null || echo 1)"

TMP_FILES=()
cleanup() {
    if [[ ${#TMP_FILES[@]} -gt 0 ]]; then
        rm -f "${TMP_FILES[@]}"
    fi
}
trap cleanup EXIT

log() {
    printf '[fancontrol] %s\n' "$*"
}

warn() {
    printf '[fancontrol] WARNING: %s\n' "$*" >&2
}

die() {
    printf '[fancontrol] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Build and install pc_fancontrol with its systemd service.

Usage:
  $(basename "$0") [OPTIONS]

Actions:
  (default)             Build and install binary, sample config (if absent), and systemd service
  --build-only          Initialize submodules and build without installing
  --install-only        Install using an existing build in build/ (skip build)
  --uninstall           Stop/disable service and remove installed binary and unit file

Build Options:
  --build-system MODE   Build backend: auto, cmake, qbs, g++ (default: auto)
  --cmake               Build using CMake (same as --build-system cmake)
  --qbs                 Build using Qbs (same as --build-system qbs)
  --qbs-profile NAME    Qbs profile to use (implies --qbs)
  --gxx, --no-cmake     Build directly with g++ (same as --build-system g++)
  --clean               Remove build/ directory before building
  -j, --jobs N          Parallel build jobs (default: ${JOBS})

Install Options:
  --start               Start (or restart) ${SERVICE_NAME} after installation
  --no-enable           Do not enable ${SERVICE_NAME} on boot
  --force-config        Overwrite existing config (saves backup as <config>.bak)
  --purge               With --uninstall, also remove ${CONFIG_PATH}
  --prefix DIR          Install prefix (default: /usr -> binary in /usr/sbin)
  --bindir DIR          Binary install directory (default: <prefix>/sbin)
  --service-dir DIR     Systemd unit directory (default: /etc/systemd/system)
  --config-path PATH    Config file path (default: /etc/fancontrol.yaml)
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only)
            ACTION="build"
            shift
            ;;
        --install-only)
            DO_BUILD=0
            shift
            ;;
        --uninstall)
            ACTION="uninstall"
            shift
            ;;
        --clean)
            DO_CLEAN=1
            shift
            ;;
        --build-system)
            [[ $# -ge 2 ]] || die "--build-system requires an argument (auto, cmake, qbs, g++)"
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
            if [[ "$BUILD_SYSTEM" == "auto" ]]; then
                BUILD_SYSTEM="qbs"
            fi
            shift 2
            ;;
        --gxx|--no-cmake)
            BUILD_SYSTEM="g++"
            shift
            ;;
        --start)
            DO_START=1
            shift
            ;;
        --no-enable)
            DO_ENABLE=0
            shift
            ;;
        --force-config)
            FORCE_CONFIG=1
            shift
            ;;
        --purge)
            PURGE_CONFIG=1
            shift
            ;;
        --prefix)
            [[ $# -ge 2 ]] || die "--prefix requires an argument"
            PREFIX="$2"
            shift 2
            ;;
        --bindir)
            [[ $# -ge 2 ]] || die "--bindir requires an argument"
            BINDIR="$2"
            shift 2
            ;;
        --service-dir)
            [[ $# -ge 2 ]] || die "--service-dir requires an argument"
            SERVICE_DIR="$2"
            shift 2
            ;;
        --config-path)
            [[ $# -ge 2 ]] || die "--config-path requires an argument"
            CONFIG_PATH="$2"
            shift 2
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

case "$BUILD_SYSTEM" in
    auto|cmake|qbs|g++) ;;
    *) die "Invalid --build-system '$BUILD_SYSTEM' (expected: auto, cmake, qbs, g++)" ;;
esac

[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "Invalid job count: $JOBS"

if [[ -z "$BINDIR" ]]; then
    BINDIR="${PREFIX%/}/sbin"
fi

TARGET_BIN="${BINDIR%/}/${BIN_NAME}"
TARGET_SERVICE="${SERVICE_DIR%/}/${SERVICE_NAME}"

run_priv() {
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        die "Root privileges required for '$*'; please run as root or install sudo"
    fi
}

git_cmd() {
    git -C "$REPO_DIR" -c safe.directory="$REPO_DIR" "$@"
}

ensure_submodules() {
    if [[ -f "$REPO_DIR/src/yaml-cpp/CMakeLists.txt" ]]; then
        return 0
    fi
    command -v git >/dev/null 2>&1 || die "git is required to initialize src/yaml-cpp submodule"
    log "Initializing src/yaml-cpp submodule..."
    if ! git_cmd submodule update --init --recursive; then
        warn "Default submodule URL failed; retrying with HTTPS..."
        git_cmd -c submodule.src/yaml-cpp.url="https://github.com/jbeder/yaml-cpp.git" \
            submodule update --init --recursive \
            || die "Failed to initialize src/yaml-cpp submodule"
    fi
}

build_with_cmake() {
    command -v cmake >/dev/null 2>&1 || die "CMake build requested, but 'cmake' was not found in PATH"
    local cmake_dir="$BUILD_DIR/cmake"
    log "Building with CMake (jobs: $JOBS)..."
    cmake -S "$REPO_DIR" -B "$cmake_dir" -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS="-include cstdint"
    cmake --build "$cmake_dir" --parallel "$JOBS"
    install -Dm755 "$cmake_dir/src/pc_fancontrol" "$BUILD_DIR/$BIN_NAME"
}

build_with_qbs() {
    command -v qbs >/dev/null 2>&1 || die "Qbs build requested, but 'qbs' was not found in PATH"
    local qbs_dir="$BUILD_DIR/qbs"
    local -a qbs_args=(
        build
        -f "$REPO_DIR/pc_fancontrol.qbs"
        -d "$qbs_dir"
        -p "$BIN_NAME"
        -j "$JOBS"
        config:release
        'products.fancontrol.cpp.cxxFlags:["-std=c++20","-include","cstdint"]'
    )
    if [[ -n "$QBS_PROFILE" ]]; then
        qbs_args+=("profile:${QBS_PROFILE}")
        log "Building with Qbs (profile: $QBS_PROFILE, jobs: $JOBS)..."
    else
        log "Building with Qbs (jobs: $JOBS)..."
    fi

    if ! qbs "${qbs_args[@]}"; then
        die "Qbs build failed. Ensure a Qbs profile is configured (e.g. 'qbs setup-toolchains --detect' or pass '--qbs-profile NAME')."
    fi

    local qbs_bin
    qbs_bin="$(find "$qbs_dir" -type f -name "$BIN_NAME" -executable -printf '%T@ %p\n' | sort -nr | head -n 1 | cut -d' ' -f2-)"
    [[ -n "$qbs_bin" && -x "$qbs_bin" ]] || die "Qbs build succeeded, but '$BIN_NAME' binary was not found under $qbs_dir"
    install -Dm755 "$qbs_bin" "$BUILD_DIR/$BIN_NAME"
}

compile_objects() {
    local compiler="$1"
    local std_flag="$2"
    local -n extra_flags_ref="$3"
    local src_root="$4"
    local obj_root="$5"
    shift 5
    local sources=("$@")

    local -a pids=()
    local active=0

    for src in "${sources[@]}"; do
        local rel="${src#"$src_root"/}"
        local obj="$obj_root/${rel%.cpp}.o"
        if [[ -f "$obj" && "$obj" -nt "$src" ]]; then
            continue
        fi
        mkdir -p "$(dirname "$obj")"
        "$compiler" "$std_flag" "${extra_flags_ref[@]}" -c "$src" -o "$obj" &
        pids+=($!)
        active=$((active + 1))
        if [[ "$active" -ge "$JOBS" ]]; then
            wait "${pids[0]}" || return 1
            pids=("${pids[@]:1}")
            active=$((active - 1))
        fi
    done

    for pid in "${pids[@]}"; do
        wait "$pid" || return 1
    done
}

build_with_gxx() {
    local cxx="${CXX:-g++}"
    command -v "$cxx" >/dev/null 2>&1 || die "Compiler '$cxx' was not found in PATH"
    command -v ar >/dev/null 2>&1 || die "'ar' (binutils) is required to build static yaml-cpp"

    if [[ "$BUILD_SYSTEM" == "auto" ]]; then
        log "CMake not found; building directly with $cxx (jobs: $JOBS)..."
    else
        log "Building directly with $cxx (jobs: $JOBS)..."
    fi

    local yaml_src_dir="$REPO_DIR/src/yaml-cpp/src"
    local yaml_inc_dir="$REPO_DIR/src/yaml-cpp/include"
    local yaml_obj_dir="$BUILD_DIR/obj/yaml-cpp"
    local yaml_lib="$BUILD_DIR/libyaml-cpp.a"

    local -a yaml_sources
    mapfile -t yaml_sources < <(find "$yaml_src_dir" -type f -name '*.cpp' | sort)
    [[ ${#yaml_sources[@]} -gt 0 ]] || die "No yaml-cpp sources found in $yaml_src_dir"

    # shellcheck disable=SC2034 # referenced via nameref in compile_objects
    local -a yaml_flags=(
        -O3 -DNDEBUG -DYAML_CPP_STATIC_DEFINE -include cstdint
        -Wno-unused-parameter -Wno-shadow
        "-I$yaml_inc_dir" "-I$yaml_src_dir"
    )
    compile_objects "$cxx" "-std=c++17" yaml_flags "$yaml_src_dir" "$yaml_obj_dir" "${yaml_sources[@]}"

    local -a yaml_objs
    mapfile -t yaml_objs < <(find "$yaml_obj_dir" -type f -name '*.o' | sort)
    ar rcs "$yaml_lib" "${yaml_objs[@]}"

    local app_src_dir="$REPO_DIR/src"
    local app_obj_dir="$BUILD_DIR/obj/src"
    local -a app_sources
    mapfile -t app_sources < <(find "$app_src_dir" -path "$app_src_dir/yaml-cpp" -prune -o -type f -name '*.cpp' -print | sort)
    [[ ${#app_sources[@]} -gt 0 ]] || die "No application sources found in $app_src_dir"

    # shellcheck disable=SC2034 # referenced via nameref in compile_objects
    local -a app_flags=(
        -O3 -flto=auto -Wall -Wextra -DNDEBUG -DYAML_CPP_STATIC_DEFINE -include cstdint
        "-I$app_src_dir" "-I$app_src_dir/common" "-I$yaml_inc_dir"
    )
    compile_objects "$cxx" "-std=c++20" app_flags "$app_src_dir" "$app_obj_dir" "${app_sources[@]}"

    local -a app_objs
    mapfile -t app_objs < <(find "$app_obj_dir" -type f -name '*.o' | sort)
    "$cxx" -O3 -flto=auto "${app_objs[@]}" "$yaml_lib" -pthread -o "$BUILD_DIR/$BIN_NAME"
}

do_build() {
    if [[ "$DO_CLEAN" -eq 1 && -d "$BUILD_DIR" ]]; then
        log "Cleaning $BUILD_DIR..."
        rm -rf "$BUILD_DIR"
    fi

    mkdir -p "$BUILD_DIR"
    ensure_submodules

    case "$BUILD_SYSTEM" in
        cmake)
            build_with_cmake
            ;;
        qbs)
            build_with_qbs
            ;;
        g++)
            build_with_gxx
            ;;
        auto)
            if command -v cmake >/dev/null 2>&1; then
                build_with_cmake
            else
                build_with_gxx
            fi
            ;;
    esac

    log "Build complete: $BUILD_DIR/$BIN_NAME"
}

do_install() {
    local built_bin="$BUILD_DIR/$BIN_NAME"
    [[ -x "$built_bin" ]] || die "Built binary not found at $built_bin (run without --install-only first)"
    [[ -f "$SERVICE_TEMPLATE" ]] || die "Service template not found at $SERVICE_TEMPLATE"
    [[ -f "$SAMPLE_CONFIG" ]] || die "Sample config not found at $SAMPLE_CONFIG"

    log "Installing binary to $TARGET_BIN..."
    run_priv install -Dm755 "$built_bin" "$TARGET_BIN"

    if [[ -e "$CONFIG_PATH" ]]; then
        if [[ "$FORCE_CONFIG" -eq 1 ]]; then
            log "Backing up existing $CONFIG_PATH to ${CONFIG_PATH}.bak and installing sample config..."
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

    local tmp_service
    tmp_service="$(mktemp)"
    TMP_FILES+=("$tmp_service")
    sed \
        -e "s|^ExecStart=.*|ExecStart=${TARGET_BIN}|" \
        -e "s|^ConditionPathExists=.*|ConditionPathExists=${CONFIG_PATH}|" \
        "$SERVICE_TEMPLATE" > "$tmp_service"

    log "Installing systemd service to $TARGET_SERVICE..."
    run_priv install -Dm644 "$tmp_service" "$TARGET_SERVICE"

    if command -v systemctl >/dev/null 2>&1; then
        log "Reloading systemd daemon..."
        run_priv systemctl daemon-reload

        if [[ "$DO_ENABLE" -eq 1 ]]; then
            log "Enabling $SERVICE_NAME..."
            run_priv systemctl enable "$SERVICE_NAME"
        fi

        if [[ "$DO_START" -eq 1 ]]; then
            log "Starting/restarting $SERVICE_NAME..."
            run_priv systemctl restart "$SERVICE_NAME"
        fi
    else
        warn "systemctl not found; skipped systemd daemon-reload/enable"
    fi

    log "Installation complete."
    if [[ "$DO_START" -eq 0 ]]; then
        log "Next steps: configure $CONFIG_PATH, then run: sudo systemctl start $SERVICE_NAME"
    fi
}

do_uninstall() {
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            log "Stopping $SERVICE_NAME..."
            run_priv systemctl stop "$SERVICE_NAME"
        fi
        if systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then
            log "Disabling $SERVICE_NAME..."
            run_priv systemctl disable "$SERVICE_NAME"
        fi
    fi

    if [[ -f "$TARGET_SERVICE" ]]; then
        log "Removing $TARGET_SERVICE..."
        run_priv rm -f "$TARGET_SERVICE"
        if command -v systemctl >/dev/null 2>&1; then
            run_priv systemctl daemon-reload
        fi
    fi

    if [[ -f "$TARGET_BIN" ]]; then
        log "Removing $TARGET_BIN..."
        run_priv rm -f "$TARGET_BIN"
    fi

    if [[ "$PURGE_CONFIG" -eq 1 && -e "$CONFIG_PATH" ]]; then
        log "Removing $CONFIG_PATH..."
        run_priv rm -f "$CONFIG_PATH"
    elif [[ -e "$CONFIG_PATH" ]]; then
        log "Kept configuration at $CONFIG_PATH (pass --purge to remove)"
    fi

    log "Uninstall complete."
}

case "$ACTION" in
    build)
        do_build
        ;;
    install)
        if [[ "$DO_BUILD" -eq 1 ]]; then
            do_build
        fi
        do_install
        ;;
    uninstall)
        do_uninstall
        ;;
esac
