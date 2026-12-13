#!/usr/bin/env bash
set -euo pipefail
umask 0022

# Simple standalone Debian package builder for Ghostty (git)
# - Clones ghostty, installs Zig 0.17.1 if needed, builds, stages, and compiles a .deb

die() {
  echo "[ERROR] $*" >&2
  exit 1
}

info() {
  echo "[INFO]  $*"
}

CLEAN=false
NO_PULL=false
usage() {
  cat <<EOF
Usage: $(basename "$0") [--clean] [--no-pull] [-h|--help]
  --clean    Remove cached git repository and build artifacts before building
  --no-pull  Skip updating the cached git repository
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --clean) CLEAN=true ;;
    --no-pull) NO_PULL=true ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
  shift
done

OUTDIR=$(pwd)
CACHE_DIR="${DEB_BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/create-deb-scripts}"
REPO_DIR="${CACHE_DIR}/ghostty"

BUILD_TMP=$(mktemp -d -t makeghostty.XXXXXX)
cleanup() {
  if [[ -n "${BUILD_TMP:-}" && -d "${BUILD_TMP}" ]]; then
    rm -rf "${BUILD_TMP}"
  fi
}
trap cleanup EXIT
# Signal traps exit so the EXIT trap (and cleanup) runs exactly once.
trap 'exit 130' INT
trap 'exit 143' TERM
info "Using temp dir: ${BUILD_TMP}"

for cmd in git dpkg-deb pkg-config wget tar; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required tool: $cmd"
done

ARCH=$(dpkg --print-architecture)

# Check build dependencies
MISSING_DEPS=()
declare -A DEPS_MAP=(
  ["gtk4"]="libgtk-4-dev"
  ["libadwaita-1"]="libadwaita-1-dev"
  ["fontconfig"]="libfontconfig-dev"
  ["libpng"]="libpng-dev"
  ["oniguruma"]="libonig-dev"
  ["gtk4-layer-shell-0"]="libgtk4-layer-shell-dev"
)

for pkg in "${!DEPS_MAP[@]}"; do
  if ! pkg-config --exists "$pkg"; then
    MISSING_DEPS+=("${DEPS_MAP[$pkg]}")
  fi
done

if ! command -v blueprint-compiler >/dev/null 2>&1; then
  MISSING_DEPS+=("blueprint-compiler")
fi

if [ ${#MISSING_DEPS[@]} -ne 0 ]; then
  echo "[ERROR] Missing build-time Debian packages: ${MISSING_DEPS[*]}" >&2
  echo "Please install them by running:" >&2
  echo "  sudo apt install ${MISSING_DEPS[*]} libbz2-dev libxml2-utils" >&2
  exit 1
fi

# Detect or download correct Zig version
REQUIRED_ZIG="0.17.1"
zig_version_ok() {
  local ver="$1"
  [[ "$ver" == 0.17.* ]] && dpkg --compare-versions "$ver" ge "$REQUIRED_ZIG"
}

ZIG_CMD=""
if command -v zig >/dev/null 2>&1; then
  ZIG_VER=$(zig version 2>/dev/null || echo "0.0.0")
  if zig_version_ok "$ZIG_VER"; then
    ZIG_CMD="zig"
  fi
fi

if [[ -z "$ZIG_CMD" ]]; then
  for path in /usr/lib/zig/0.17.*/zig /usr/local/bin/zig /usr/bin/zig; do
    if [[ -x "$path" ]]; then
      VER=$("$path" version 2>/dev/null || echo "0.0.0")
      if zig_version_ok "$VER"; then
        info "Found local Zig ${VER} at: $path"
        ZIG_CMD="$path"
        break
      fi
    fi
  done
fi

if [[ -z "$ZIG_CMD" ]]; then
  case "$ARCH" in
    amd64) ZIG_ARCH="x86_64" ;;
    arm64) ZIG_ARCH="aarch64" ;;
    *) die "No prebuilt Zig ${REQUIRED_ZIG} toolchain available for architecture: $ARCH" ;;
  esac
  info "System zig does not meet >= ${REQUIRED_ZIG} (0.17.x) and no matching local binary was found."
  info "Downloading Zig ${REQUIRED_ZIG} compiler for ${ZIG_ARCH}..."
  wget -q "https://ziglang.org/download/${REQUIRED_ZIG}/zig-${ZIG_ARCH}-linux-${REQUIRED_ZIG}.tar.xz" -O "${BUILD_TMP}/zig.tar.xz"
  tar -xf "${BUILD_TMP}/zig.tar.xz" -C "${BUILD_TMP}"
  ZIG_CMD="${BUILD_TMP}/zig-${ZIG_ARCH}-linux-${REQUIRED_ZIG}/zig"
fi

if [[ "$CLEAN" == true && -d "${REPO_DIR}" ]]; then
  info "Cleaning cached repo: ${REPO_DIR}"
  rm -rf "${REPO_DIR}"
fi

if [[ -d "${REPO_DIR}/.git" ]]; then
  cd "${REPO_DIR}"
  if [[ "$NO_PULL" == false ]]; then
    info "Updating cached repo: ${REPO_DIR}"
    git checkout -- .
    git fetch --tags --force origin
    if ! git merge --ff-only '@{u}'; then
      die "Fast-forward update failed in ${REPO_DIR}. Re-run with --clean for a fresh clone."
    fi
  else
    info "Reusing cached repo without pulling: ${REPO_DIR}"
  fi
else
  mkdir -p "${CACHE_DIR}"
  info "Cloning Ghostty into ${REPO_DIR}..."
  git clone https://github.com/ghostty-org/ghostty.git "${REPO_DIR}"
  cd "${REPO_DIR}"
fi

DATE=$(git log -1 --date=short --pretty=format:%cd | sed 's/-/./g' | sed 's/_/./g')
HASH=$(git rev-parse --short HEAD 2>/dev/null || echo "")
ZON_VER=$(grep -m 1 -oP '\.version\s*=\s*"\K[^"]+' build.zig.zon || true)

if [[ -n "$ZON_VER" ]]; then
  UPSTREAM="$ZON_VER"
else
  PKGVER=$(git describe --tags --always | sed -e 's/^v//' -e 's/-/./g')
  if [[ "$PKGVER" =~ ^([0-9]+\.[0-9]+.*)\.([0-9]+)\.g([0-9a-f]+)$ ]]; then
    UPSTREAM="${BASH_REMATCH[1]}"
  elif [[ "$PKGVER" =~ ^[0-9]+\.[0-9]+ ]]; then
    UPSTREAM="$PKGVER"
  else
    UPSTREAM="1.0.0"
  fi
fi

ZIG_VERSION="${UPSTREAM}"
if [[ -n "$HASH" ]]; then
  ZIG_VERSION="${ZIG_VERSION}+git.${DATE}.${HASH}"
fi

UPSTREAM_DEB="${UPSTREAM//-/\~}"

if [[ -n "$HASH" ]]; then
  FULLVER="${UPSTREAM_DEB}+git${DATE}.${HASH}"
else
  FULLVER="${UPSTREAM_DEB}+git${DATE}"
fi
SOURCE_DATE_EPOCH=$(git log -1 --pretty=%ct)
export SOURCE_DATE_EPOCH

PKGNAME="ghostty-git"
PKGDESC="Fast, feature-rich, and native terminal emulator"
MAINTAINER="Michael Garcia <thecrazygm@gmail.com>"
URL="https://ghostty.org/"

DEB_FILE="${OUTDIR}/${PKGNAME}_${FULLVER}_${ARCH}.deb"
if [[ -f "$DEB_FILE" ]]; then
  info "Package $(basename "$DEB_FILE") already exists."
  if [[ -t 0 ]]; then
    python3 -c 'import fcntl, os; fcntl.fcntl(0, fcntl.F_SETFL, fcntl.fcntl(0, fcntl.F_GETFL) & ~os.O_NONBLOCK)' 2>/dev/null || true
    read -p "Do you want to rebuild it? [y/N] " -r response
    if [[ ! "$response" =~ ^[Yy]$ ]]; then
      info "Skipping build."
      exit 0
    fi
  else
    info "Non-interactive shell, skipping rebuild."
    exit 0
  fi
fi

# Apply the bzip2 to bz2 fix for Debian packaging
if [[ -f src/build/SharedDeps.zig ]]; then
  sed -i 's/"bzip2", dynamic_link_opts/"bz2", dynamic_link_opts/' src/build/SharedDeps.zig
fi

PKGDIR="${BUILD_TMP}/pkg"
mkdir -p "${PKGDIR}"

info "Building Ghostty with Zig"
DESTDIR="${PKGDIR}" "$ZIG_CMD" build \
  --summary all \
  --prefix /usr \
  --build-id \
  -Doptimize=ReleaseFast \
  -Dcpu=baseline \
  -Dpie=true \
  -Demit-docs \
  -Dstrip=false \
  -fsys=fontconfig \
  -Dversion-string="${ZIG_VERSION}"

info "Cleaning up static libraries and files"
find "${PKGDIR}" -name '*.a' -delete || true

# Remove conflicting standard terminfo entries (already in ncurses-term)
if [[ -d "${PKGDIR}/usr/share/terminfo/g" ]]; then
  rm -rf "${PKGDIR}/usr/share/terminfo/g"
fi

# Fix prefix path references in systemd/desktop launcher/dbus services
for file in "${PKGDIR}/usr/share/systemd/user/app-com.mitchellh.ghostty.service" \
  "${PKGDIR}/usr/share/applications/com.mitchellh.ghostty.desktop" \
  "${PKGDIR}/usr/share/dbus-1/services/com.mitchellh.ghostty.service"; do
  if [[ -f "$file" ]]; then
    sed -i 's|\./zig-out||g' "$file"
  fi
done

# Standardize zsh completions path for Debian
if [[ -d "${PKGDIR}/usr/share/zsh/site-functions" ]]; then
  mkdir -p "${PKGDIR}/usr/share/zsh/vendor-completions"
  mv "${PKGDIR}/usr/share/zsh/site-functions/"* "${PKGDIR}/usr/share/zsh/vendor-completions/"
  rm -rf "${PKGDIR}/usr/share/zsh/site-functions"
fi

# Create document directory
DOC_DIR="${PKGDIR}/usr/share/doc/${PKGNAME}"
mkdir -p "${DOC_DIR}"
if [[ -f LICENSE ]]; then
  install -Dm644 LICENSE "${DOC_DIR}/copyright"
fi
if [[ -f README.md ]]; then
  install -Dm644 README.md "${DOC_DIR}/README.md"
fi

# Generate Debian metadata control
mkdir -p "${PKGDIR}/DEBIAN"
cat >"${PKGDIR}/DEBIAN/control" <<EOF
Package: ${PKGNAME}
Version: ${FULLVER}
Section: utils
Priority: optional
Architecture: ${ARCH}
Maintainer: ${MAINTAINER}
Description: ${PKGDESC}
Homepage: ${URL}
Depends: libadwaita-1-0, libc6, libfontconfig1, libfreetype6, libglib2.0-0t64 | libglib2.0-0, libgtk-4-1, libgtk4-layer-shell0, libharfbuzz0b, libonig5, libx11-6
Provides: ghostty, x-terminal-emulator
Conflicts: ghostty
Replaces: ghostty
EOF

# Install caches postinst script
cat <<'EOF' >"${PKGDIR}/DEBIAN/postinst"
#!/bin/bash
set -e
if command -v gtk-update-icon-cache &>/dev/null; then
  gtk-update-icon-cache -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database &>/dev/null; then
  update-desktop-database -q /usr/share/applications || true
fi
EOF
chmod +x "${PKGDIR}/DEBIAN/postinst"

find "${PKGDIR}" -exec touch -h -d @"${SOURCE_DATE_EPOCH}" {} +
chmod -R a+rX "${PKGDIR}"
chmod 0755 "${PKGDIR}/DEBIAN" || true
chmod 0644 "${PKGDIR}/DEBIAN/control"

DEB_NAME="${PKGNAME}_${FULLVER}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "${PKGDIR}" "${OUTDIR}/${DEB_NAME}"

info "Done! Output: ${OUTDIR}/${DEB_NAME}"
