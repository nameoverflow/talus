#!/bin/sh
# Talus one-line installer & updater for macOS (Apple Silicon).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/nameoverflow/talus/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/nameoverflow/talus/main/install.sh | sh -s -- --force
#   TALUS_VERSION=v0.1.2 curl -fsSL https://raw.githubusercontent.com/nameoverflow/talus/main/install.sh | sh
#
# Options:
#   --version <vX.Y.Z>   Install or update to a specific release tag (or set TALUS_VERSION)
#   --force              Reinstall even if the target version is already installed (or set TALUS_FORCE=1)
#   --dry-run            Download and verify checksum + Developer ID signature without modifying /Applications
#   --no-launch          Do not launch/relaunch Talus.app after installation (or set TALUS_NO_LAUNCH=1)
#   -h, --help           Show this help message

set -eu

REPO="${TALUS_REPO:-nameoverflow/talus}"
INSTALL_DIR="${TALUS_INSTALL_DIR:-/Applications}"
TARGET_VERSION="${TALUS_VERSION:-}"
FORCE="${TALUS_FORCE:-0}"
NO_LAUNCH="${TALUS_NO_LAUNCH:-0}"
DRY_RUN=0

say() {
    printf '%s\n' "$*"
}

err() {
    printf 'Error: %s\n' "$*" >&2
}

die() {
    err "$*"
    exit 1
}

usage() {
    cat <<'EOF'
Talus installer & updater (macOS 15+, Apple Silicon)

Usage:
  curl -fsSL https://raw.githubusercontent.com/nameoverflow/talus/main/install.sh | sh
  curl -fsSL https://raw.githubusercontent.com/nameoverflow/talus/main/install.sh | sh -s -- [OPTIONS]

Options:
  --version <vX.Y.Z>   Install a specific release version (env: TALUS_VERSION)
  --force              Reinstall even if already on the target version (env: TALUS_FORCE=1)
  --dry-run            Verify release download, SHA-256, and Developer ID signature without installing
  --no-launch          Skip launching/relaunching Talus.app after install (env: TALUS_NO_LAUNCH=1)
  -h, --help           Print this help message

Environment variables:
  TALUS_VERSION        Pin release version (e.g. v0.1.2 or 0.1.2)
  TALUS_INSTALL_DIR    Installation directory (default: /Applications)
  TALUS_REPO           GitHub repository (default: nameoverflow/talus)
  TALUS_FORCE          Set to 1 to force reinstall
  TALUS_NO_LAUNCH      Set to 1 to skip launching after install
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || die "--version requires a value (e.g. --version v0.1.2)"
            TARGET_VERSION="$2"
            shift 2
            ;;
        --version=*)
            TARGET_VERSION="${1#--version=}"
            shift
            ;;
        --force|-f)
            FORCE=1
            shift
            ;;
        --dry-run|-n)
            DRY_RUN=1
            shift
            ;;
        --no-launch)
            NO_LAUNCH=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (run with --help for usage)"
            ;;
    esac
done

# 1. Verify platform (macOS 15+ on Apple Silicon arm64)
OS="$(uname -s)"
if [ "$OS" != "Darwin" ]; then
    die "Talus only supports macOS (detected: $OS)."
fi

ARCH="$(uname -m)"
if [ "$ARCH" != "arm64" ]; then
    die "Talus requires Apple Silicon (arm64); detected architecture: $ARCH."
fi

MACOS_VER="$(sw_vers -productVersion 2>/dev/null || true)"
MACOS_MAJOR="$(printf '%s' "$MACOS_VER" | awk -F. '{print $1}')"
if [ -n "$MACOS_MAJOR" ] && [ "$MACOS_MAJOR" -lt 15 ] 2>/dev/null; then
    die "Talus requires macOS 15.0 or later (detected macOS $MACOS_VER)."
fi

for tool in curl shasum ditto codesign /usr/libexec/PlistBuddy; do
    command -v "$tool" >/dev/null 2>&1 || [ -x "$tool" ] || die "Required macOS tool not found: $tool"
done

# 2. Resolve release tag & version
resolve_latest_tag() {
    api_url="https://api.github.com/repos/${REPO}/releases/latest"
    token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
    tag=""
    if [ -n "$token" ]; then
        tag="$(curl -fsSL \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer ${token}" \
            -H "User-Agent: talus-installer" \
            "$api_url" 2>/dev/null \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | head -n 1 || true)"
    else
        tag="$(curl -fsSL \
            -H "Accept: application/vnd.github+json" \
            -H "User-Agent: talus-installer" \
            "$api_url" 2>/dev/null \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | head -n 1 || true)"
    fi

    # Fallback to non-rate-limited GitHub web redirect if API failed or hit rate limit
    if [ -z "$tag" ]; then
        eff_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest" 2>/dev/null || true)"
        case "$eff_url" in
            */releases/tag/*)
                tag="${eff_url##*/releases/tag/}"
                tag="${tag%%\?*}"
                ;;
        esac
    fi

    [ -n "$tag" ] || die "Unable to determine the latest Talus release from https://github.com/${REPO}/releases"
    printf '%s' "$tag"
}

if [ -n "$TARGET_VERSION" ]; then
    VERSION="${TARGET_VERSION#v}"
    TAG="v${VERSION}"
else
    TAG="$(resolve_latest_tag)"
    VERSION="${TAG#v}"
fi

if ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.-]+)?$'; then
    die "Invalid release version '${TAG}' (expected semver like v0.1.2)"
fi

APP_PATH="${INSTALL_DIR%/}/Talus.app"
INSTALLED_VERSION=""
if [ -f "${APP_PATH}/Contents/Info.plist" ]; then
    INSTALLED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || true)"
fi

ACTION="install"
if [ -n "$INSTALLED_VERSION" ]; then
    if [ "$INSTALLED_VERSION" = "$VERSION" ] && [ "$FORCE" != "1" ]; then
        if [ "$DRY_RUN" != "1" ]; then
            say "Talus v${INSTALLED_VERSION} is already installed and up to date (${APP_PATH})."
            say "Pass --force (or TALUS_FORCE=1) to reinstall."
            exit 0
        fi
        ACTION="up-to-date"
    elif [ "$INSTALLED_VERSION" = "$VERSION" ]; then
        ACTION="reinstall"
        say "Reinstalling Talus v${VERSION}..."
    else
        ACTION="update"
        say "Updating Talus v${INSTALLED_VERSION} -> v${VERSION}..."
    fi
else
    say "Installing Talus v${VERSION}..."
fi

# 3. Download release archive & SHA256SUMS.txt into temporary workspace
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/talus-install.XXXXXX")"
STAGE_TARGET=""
BACKUP_TARGET=""

cleanup() {
    rm -rf "$TMP_DIR"
    if [ -n "$STAGE_TARGET" ] && [ -e "$STAGE_TARGET" ]; then
        rm -rf "$STAGE_TARGET" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

ZIP_NAME="Talus-${VERSION}-macOS-arm64.zip"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
ZIP_PATH="${TMP_DIR}/${ZIP_NAME}"
SUMS_PATH="${TMP_DIR}/SHA256SUMS.txt"

say "Downloading ${ZIP_NAME} (${TAG})..."
curl -fsSL --retry 3 --retry-delay 1 -o "$ZIP_PATH" "${BASE_URL}/${ZIP_NAME}" \
    || die "Failed to download ${BASE_URL}/${ZIP_NAME}"

curl -fsSL --retry 3 --retry-delay 1 -o "$SUMS_PATH" "${BASE_URL}/SHA256SUMS.txt" \
    || die "Failed to download ${BASE_URL}/SHA256SUMS.txt"

# 4. Verify SHA-256 checksum
EXPECTED_SHA="$(awk -v file="$ZIP_NAME" '$2 == file || $2 == ("*" file) { print $1; exit }' "$SUMS_PATH")"
[ -n "$EXPECTED_SHA" ] || die "Checksum for ${ZIP_NAME} not found in SHA256SUMS.txt"

(cd "$TMP_DIR" && printf '%s  %s\n' "$EXPECTED_SHA" "$ZIP_NAME" | shasum -a 256 -c - >/dev/null) \
    || die "SHA-256 checksum verification failed for ${ZIP_NAME}"
say "Verified SHA-256 checksum (${EXPECTED_SHA})."

# 5. Extract with ditto & verify official Developer ID code signature
EXTRACT_DIR="${TMP_DIR}/extract"
mkdir -p "$EXTRACT_DIR"
ditto -x -k "$ZIP_PATH" "$EXTRACT_DIR" || die "Failed to extract ${ZIP_NAME}"

STAGED_APP="${EXTRACT_DIR}/Talus.app"
[ -d "$STAGED_APP" ] || die "Archive ${ZIP_NAME} did not contain Talus.app"

BUNDLE_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${STAGED_APP}/Contents/Info.plist" 2>/dev/null || true)"
if [ -n "$BUNDLE_VER" ] && [ "$BUNDLE_VER" != "$VERSION" ]; then
    die "Bundle version mismatch: archive has v${BUNDLE_VER}, expected v${VERSION}"
fi

codesign --verify --deep --strict "$STAGED_APP" >/dev/null 2>&1 \
    || die "Code signature verification failed (codesign --verify --deep --strict)."

SIGN_INFO="$(codesign -dvv "$STAGED_APP" 2>&1 || true)"
if ! printf '%s\n' "$SIGN_INFO" | grep -q '^Authority=Developer ID Application:'; then
    die "Release bundle is not signed with an official Apple Developer ID Application certificate."
fi
SIGN_AUTHORITY="$(printf '%s\n' "$SIGN_INFO" | sed -n 's/^Authority=\(Developer ID Application:.*\)$/\1/p' | head -n 1)"
say "Verified code signature (${SIGN_AUTHORITY})."

if command -v spctl >/dev/null 2>&1; then
    if spctl --assess --type execute "$STAGED_APP" >/dev/null 2>&1; then
        say "Verified Gatekeeper / Apple notarization assessment."
    else
        say "Warning: spctl assessment did not pass offline; codesign Developer ID verification succeeded."
    fi
fi

# 6. Dry-run exit before touching installed application
if [ "$DRY_RUN" = "1" ]; then
    case "$ACTION" in
        up-to-date)
            say "[dry-run] Talus v${INSTALLED_VERSION} is already up to date at ${APP_PATH}; no changes would be made."
            ;;
        update)
            say "[dry-run] Verified v${VERSION}; would update ${APP_PATH} (v${INSTALLED_VERSION} -> v${VERSION})."
            ;;
        reinstall)
            say "[dry-run] Verified v${VERSION}; would reinstall ${APP_PATH} (v${VERSION})."
            ;;
        *)
            say "[dry-run] Verified v${VERSION}; would install to ${APP_PATH}."
            ;;
    esac
    exit 0
fi

# 7. Check install directory permissions
if [ ! -d "$INSTALL_DIR" ]; then
    mkdir -p "$INSTALL_DIR" 2>/dev/null || die "Cannot create install directory: ${INSTALL_DIR}"
fi
if [ ! -w "$INSTALL_DIR" ]; then
    die "No write permission for ${INSTALL_DIR}. Re-run with elevated privileges or set TALUS_INSTALL_DIR."
fi
if [ -e "$APP_PATH" ] && [ ! -w "$APP_PATH" ]; then
    die "No write permission to replace ${APP_PATH}. Check ownership/permissions or re-run with sudo."
fi

# 8. Gracefully stop running Talus from APP_PATH before replacing the bundle
running_app_pids() {
    ps -ax -o pid=,comm= 2>/dev/null | awk -v bin="${APP_PATH}/Contents/MacOS/Talus" '
        {
            pid = $1
            $1 = ""
            sub(/^[[:space:]]+/, "")
            if ($0 == bin) print pid
        }
    '
}

WAS_RUNNING=0
PIDS="$(running_app_pids || true)"
if [ -n "$PIDS" ]; then
    WAS_RUNNING=1
    say "Stopping running Talus instance..."
    # shellcheck disable=SC2086
    kill -TERM $PIDS 2>/dev/null || true
    waited=0
    while [ -n "$(running_app_pids || true)" ] && [ "$waited" -lt 25 ]; do
        sleep 0.2
        waited=$((waited + 1))
    done
    REMAINING="$(running_app_pids || true)"
    if [ -n "$REMAINING" ]; then
        # shellcheck disable=SC2086
        kill -KILL $REMAINING 2>/dev/null || true
        sleep 0.2
    fi
fi

# 9. Atomic replacement in INSTALL_DIR with rollback on failure
STAGE_TARGET="${INSTALL_DIR%/}/.Talus.app.new.$$"
BACKUP_TARGET="${INSTALL_DIR%/}/.Talus.app.old.$$"
rm -rf "$STAGE_TARGET" "$BACKUP_TARGET"

ditto "$STAGED_APP" "$STAGE_TARGET" || die "Failed to stage Talus.app into ${INSTALL_DIR}"
if command -v xattr >/dev/null 2>&1; then
    xattr -dr com.apple.quarantine "$STAGE_TARGET" 2>/dev/null || true
fi

if [ -e "$APP_PATH" ]; then
    mv "$APP_PATH" "$BACKUP_TARGET" || die "Failed to back up existing ${APP_PATH}"
fi

if ! mv "$STAGE_TARGET" "$APP_PATH"; then
    if [ -e "$BACKUP_TARGET" ]; then
        mv "$BACKUP_TARGET" "$APP_PATH" 2>/dev/null || true
    fi
    die "Failed to move new Talus.app into ${APP_PATH}"
fi
STAGE_TARGET=""

if [ -e "$BACKUP_TARGET" ]; then
    rm -rf "$BACKUP_TARGET" 2>/dev/null || true
fi

case "$ACTION" in
    update)
        say "Updated Talus to v${VERSION} at ${APP_PATH}."
        ;;
    reinstall)
        say "Reinstalled Talus v${VERSION} at ${APP_PATH}."
        ;;
    *)
        say "Installed Talus v${VERSION} to ${APP_PATH}."
        ;;
esac

# 10. Launch or relaunch Talus.app with the real macOS login user's HOME
# (prevents sudo or isolated subshell HOME overrides from hijacking ~/.talus.toml)
launch_talus() {
    launch_user="${SUDO_USER:-$(id -un)}"
    real_home="$(dscl . -read "/Users/${launch_user}" NFSHomeDirectory 2>/dev/null | awk '/^NFSHomeDirectory:/ { print $2 }')"
    [ -n "$real_home" ] && [ -d "$real_home" ] || real_home="$HOME"
    if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        sudo -u "$SUDO_USER" env HOME="$real_home" open -g "$APP_PATH" </dev/null >/dev/null 2>&1 || true
    else
        env HOME="$real_home" open -g "$APP_PATH" </dev/null >/dev/null 2>&1 || true
    fi
}

if [ "$NO_LAUNCH" != "1" ]; then
    launch_talus
    if [ "$WAS_RUNNING" = "1" ]; then
        say "Relaunched Talus.app."
    else
        say "Launched Talus.app."
        if [ "$ACTION" = "install" ]; then
            say "On first launch, grant Accessibility access in System Settings -> Privacy & Security -> Accessibility."
        fi
    fi
else
    say "Skipped launching Talus.app (--no-launch). Open ${APP_PATH} when ready."
fi
