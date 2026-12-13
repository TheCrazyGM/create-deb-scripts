#!/usr/bin/env bash
set -euo pipefail
umask 0022

# Simple standalone Debian package builder for Neovim (git)
# - Clones neovim, builds with CMake, stages install, and assembles a .deb
# - Uses bundled third-party deps by default to avoid system detection issues (luv, etc.)

# Utilities
die() {
  echo "[ERROR] $*" >&2
  exit 1
}
info() { echo "[INFO]  $*"; }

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

# makenvim.sh - Build Neovim Debian package from git

OUTDIR=$(pwd)
CACHE_DIR="${DEB_BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/create-deb-scripts}"
REPO_DIR="${CACHE_DIR}/neovim"

# Temp dir
BUILD_TMP=$(mktemp -d -t makenvim.XXXXXX)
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

# Check required tools
for cmd in git cmake make dpkg-deb; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required tool: $cmd"
done

# Clone or update cached repo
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
  info "Cloning Neovim into ${REPO_DIR}..."
  git clone https://github.com/neovim/neovim.git "${REPO_DIR}"
  cd "${REPO_DIR}"
fi

# Compute version (metadata-first so full-clone tags never downgrade installed .debs)
DATE=$(git log -1 --date=short --pretty=format:%cd | sed 's:-:.:g' | sed 's:_:.:g')
HASH=$(git rev-parse --short HEAD 2>/dev/null || echo "")
MAJOR=$(grep -oE 'set\(NVIM_VERSION_MAJOR [0-9]+\)' CMakeLists.txt | grep -oE '[0-9]+' || true)
MINOR=$(grep -oE 'set\(NVIM_VERSION_MINOR [0-9]+\)' CMakeLists.txt | grep -oE '[0-9]+' || true)
PATCH=$(grep -oE 'set\(NVIM_VERSION_PATCH [0-9]+\)' CMakeLists.txt | grep -oE '[0-9]+' || true)
PRERELEASE=$(grep -oE 'set\(NVIM_VERSION_PRERELEASE "[^"]*"\)' CMakeLists.txt | cut -d'"' -f2 || true)

if [[ -n "$MAJOR" && -n "$MINOR" && -n "$PATCH" ]]; then
  UPSTREAM="${MAJOR}.${MINOR}.${PATCH}${PRERELEASE}"
else
  PKGVER=$(git describe --tags --always | sed -e 's/^v//' -e 's/-/./g')
  if [[ "$PKGVER" =~ ^([0-9]+\.[0-9]+.*)\.([0-9]+)\.g([0-9a-f]+)$ ]]; then
    UPSTREAM="${BASH_REMATCH[1]}"
  elif [[ "$PKGVER" =~ ^[0-9]+\.[0-9]+ ]]; then
    UPSTREAM="$PKGVER"
  else
    UPSTREAM="0.0.0"
  fi
fi

UPSTREAM="${UPSTREAM//-/\~}"

if [[ -n "$HASH" ]]; then
  FULLVER="${UPSTREAM}+git${DATE}.${HASH}"
else
  FULLVER="${UPSTREAM}+git${DATE}"
fi
SOURCE_DATE_EPOCH=$(git log -1 --pretty=%ct)
export SOURCE_DATE_EPOCH

# Package metadata for control file
PKGNAME="neovim-git"
PKGDESC="Vim-fork focused on extensibility and usability"
MAINTAINER="Michael Garcia <thecrazygm@gmail.com>"
URL="https://neovim.io/"
ARCH="$(dpkg --print-architecture)"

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

# The default build bundles third-party libs (luajit, luv, libvterm,
# unibilium, msgpack) and links them statically, so only core runtime
# libs are declared as package dependencies.
DEPENDS="libc6"

# Neovim's bundled libghostty-vt requires Zig >= 0.17.0.
# If the active zig on PATH is older, prepend a local Zig 0.17.x installation.
REQUIRED_ZIG="0.17.0"
zig_version_ok() {
  local ver="$1"
  [[ "$ver" == 0.17.* ]] && dpkg --compare-versions "$ver" ge "$REQUIRED_ZIG"
}
if ! command -v zig >/dev/null 2>&1 || ! zig_version_ok "$(zig version 2>/dev/null || echo 0.0.0)"; then
  for path in /usr/lib/zig/0.17.*/zig; do
    if [[ -x "$path" ]] && zig_version_ok "$("$path" version 2>/dev/null || echo 0.0.0)"; then
      info "Prepending local Zig to PATH: $(dirname "$path")"
      export PATH="$(dirname "$path"):${PATH}"
      break
    fi
  done
fi
if ! command -v zig >/dev/null 2>&1 || ! zig_version_ok "$(zig version 2>/dev/null || echo 0.0.0)"; then
  die "Neovim requires Zig >= ${REQUIRED_ZIG} (0.17.x) to build bundled libghostty-vt. Run ./zig.sh to install it."
fi

# Build using Neovim's top-level Makefile (handles third-party like luv and libghostty-vt correctly).
# Preserve build/ and .deps/ across runs for fast incremental rebuilds (use --clean for a fresh build).
# Prefer building bundled third-party libraries (luv, libghostty-vt, unibilium, etc.)
# to avoid system-detection issues. Allow override via USE_BUNDLED=0.
# Set GIT_CEILING_DIRECTORIES so bundled tarballs under .deps/ (e.g. libghostty-vt)
# do not walk up into Neovim's .git directory and fail on Neovim's `nightly` tag.
CMAKE_FLAGS=(-DCMAKE_INSTALL_PREFIX=/usr)
if [[ "$(dpkg --print-architecture)" = "arm64" ]]; then
  CMAKE_FLAGS+=(-DENABLE_JEMALLOC=FALSE)
fi
GIT_CEILING_DIRECTORIES="${REPO_DIR}/.deps" \
  CMAKE_EXTRA_FLAGS="${CMAKE_FLAGS[*]}" \
  CMAKE_BUILD_TYPE=Release \
  make -j "$(nproc)"

# Install to pkg dir
PKGDIR="$BUILD_TMP/pkg"
mkdir -p "$PKGDIR/usr"
make install DESTDIR="$PKGDIR"

# Install extras
install -Dm644 LICENSE.txt "$PKGDIR/usr/share/doc/neovim/copyright"
install -Dm644 runtime/org.neovim.nvim.desktop "$PKGDIR/usr/share/applications/nvim.desktop"
install -Dm644 runtime/nvim.png "$PKGDIR/usr/share/pixmaps/nvim.png"
mkdir -p "$PKGDIR/usr/share/vim"
mkdir -p "$PKGDIR/etc/xdg/nvim"
echo '" This commented line makes apt-installed global vim packages work.' >"$PKGDIR/etc/xdg/nvim/sysinit.vim"
echo "set runtimepath+=/usr/share/vim/vimfiles" >"$PKGDIR/usr/share/nvim/debian.vim"
echo "source /usr/share/nvim/debian.vim" >>"$PKGDIR/etc/xdg/nvim/sysinit.vim"

# Create DEBIAN dir
mkdir -p "$PKGDIR/DEBIAN"

# Generate control file
cat >"$PKGDIR/DEBIAN/control" <<EOF
Package: $PKGNAME
Version: $FULLVER
Section: editors
Priority: optional
Architecture: $ARCH
Maintainer: $MAINTAINER
Description: $PKGDESC
Homepage: $URL
Depends: $DEPENDS
Provides: neovim
Conflicts: neovim
Replaces: neovim
EOF

# Post-install to refresh icon and desktop caches
cat <<'EOF' >"$PKGDIR/DEBIAN/postinst"
#!/bin/bash
set -e
if command -v gtk-update-icon-cache &>/dev/null; then
  gtk-update-icon-cache -f /usr/share/icons/hicolor || true
fi
if command -v update-desktop-database &>/dev/null; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v xdg-desktop-menu &>/dev/null; then
  xdg-desktop-menu forceupdate || true
fi
EOF
chmod +x "$PKGDIR/DEBIAN/postinst"

# Normalize permissions for packaging
find "$PKGDIR" -exec touch -h -d @"${SOURCE_DATE_EPOCH}" {} +
chmod -R a+rX "$PKGDIR"
chmod 0755 "$PKGDIR/DEBIAN" || true
chmod 0644 "$PKGDIR/DEBIAN/control"

# Build the .deb using dpkg-deb to avoid tar/ar quirks
DEB_NAME="${PKGNAME}_${FULLVER}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$PKGDIR" "${OUTDIR}/${DEB_NAME}"

echo "Done! Output: ${OUTDIR}/${DEB_NAME}"
