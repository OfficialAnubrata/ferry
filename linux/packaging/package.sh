#!/usr/bin/env bash
# Packages a Linux release bundle for distribution. Writes to dist/:
#   ferry-<ver>-x86_64.AppImage        any distro, no install (chmod +x and run)
#   ferry_<ver>-<build>_amd64.deb      Debian, Ubuntu, Mint, Pop!_OS, Kali, ...
#   ferry-<ver>-<build>.x86_64.rpm     Fedora, RHEL/Alma/Rocky, openSUSE, ...
#   ferry-<ver>-linux-x86_64.tar.gz    plain bundle (Arch/AUR, manual installs)
#   SHA256SUMS
#
# Usage: linux/packaging/package.sh [BUNDLE_DIR]
#   BUNDLE_DIR  default: build/linux-compat/bundle (from build.sh), else
#               build/linux/x64/release/bundle
#   FORMATS     space-separated subset of "appimage deb rpm tar" (default: all)
#   MAINTAINER  "Name <email>" for the .deb (default: from git config)
#   LICENSE     SPDX license id for the .rpm (default: LicenseRef-Proprietary)
#   APPIMAGETOOL  path to appimagetool (default: downloaded and cached)
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PACKAGING_DIR="$APP_DIR/linux/packaging"
DIST_DIR="$APP_DIR/dist"
WORK="$APP_DIR/build/linux-packaging"

NAME="ferry"
APP_ID="app.ferry.ferry"
INSTALL_DIR="/opt/$NAME"
HOMEPAGE="https://github.com/devMonkRahul/ferry"
SUMMARY="Send files and notes between your devices over Wi-Fi or a hotspot"
DESCRIPTION="Ferry moves files and notes between any of your devices (phone and
PC, phone and phone, PC and PC) over the same Wi-Fi or a phone hotspot.
No internet, no accounts, no cloud."
# Libraries that ship inside the bundle; never declared as system dependencies.
BUNDLED_LIBS_RE='^lib(app|flutter_linux_gtk|sqlite3|desktop_drop_plugin|flutter_secure_storage_linux_plugin)[.]so'
# Supported baseline. Bundles needing a newer glibc trigger a warning.
GLIBC_BASELINE="2.35"

FORMATS="${FORMATS:-appimage deb rpm tar}"
MAINTAINER="${MAINTAINER:-$(git -C "$APP_DIR" config user.name) <$(git -C "$APP_DIR" config user.email)>}"
LICENSE="${LICENSE:-LicenseRef-Proprietary}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
want() { [[ " $FORMATS " == *" $1 "* ]]; }

# --- Inputs -----------------------------------------------------------------

BUNDLE="${1:-}"
if [[ -z "$BUNDLE" ]]; then
  if [[ -x "$APP_DIR/build/linux-compat/bundle/$NAME" ]]; then
    BUNDLE="$APP_DIR/build/linux-compat/bundle"
  else
    BUNDLE="$APP_DIR/build/linux/x64/release/bundle"
  fi
fi
BUNDLE="$(cd "$BUNDLE" 2>/dev/null && pwd)" || die "bundle directory not found: ${1:-$BUNDLE}"
[[ -x "$BUNDLE/$NAME" ]] || die "$BUNDLE/$NAME missing; run 'flutter build linux --release' or linux/packaging/build.sh"

PUBSPEC_VERSION="$(sed -n 's/^version:[[:space:]]*//p' "$APP_DIR/pubspec.yaml" | tr -d '"'"'"' \r')"
VERSION="${PUBSPEC_VERSION%%+*}"
BUILD="1"
[[ "$PUBSPEC_VERSION" == *+* ]] && BUILD="${PUBSPEC_VERSION#*+}"
RELEASE_DATE="$(date -u ${SOURCE_DATE_EPOCH:+-d @$SOURCE_DATE_EPOCH} +%F)"

log "Packaging $NAME $VERSION (build $BUILD) from $BUNDLE"
rm -rf "$WORK"
mkdir -p "$WORK" "$DIST_DIR"

# --- Stage the application ----------------------------------------------------

APP="$WORK/app"
cp -a "$BUNDLE" "$APP"
# libdartjni.so comes from the `jni` package, which only path_provider_android
# uses. It is never loaded on Linux and links against libjvm.so, which would
# break dependency resolution in every package format.
rm -f "$APP/lib/libdartjni.so"

GLIBC_MIN="$(find "$APP" -type f \( -name '*.so' -o -name "$NAME" \) -exec objdump -T {} + 2>/dev/null \
  | grep -oE 'GLIBC_[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/^GLIBC_//' | sort -Vu | tail -n1)"
log "Requires glibc >= $GLIBC_MIN"
if [[ "$(printf '%s\n%s\n' "$GLIBC_BASELINE" "$GLIBC_MIN" | sort -V | tail -n1)" != "$GLIBC_BASELINE" ]]; then
  warn "this bundle needs glibc $GLIBC_MIN, so it will not run on distros older than that"
  warn "(e.g. Ubuntu 22.04 has 2.35, Debian 12 has 2.36). Build with linux/packaging/build.sh to fix."
fi

# Metadata with the version filled in.
META="$WORK/$APP_ID.metainfo.xml"
sed -e "s/@VERSION@/$VERSION/" -e "s/@DATE@/$RELEASE_DATE/" \
  "$PACKAGING_DIR/$APP_ID.metainfo.xml" > "$META"
DESKTOP="$PACKAGING_DIR/$APP_ID.desktop"
ICON_SRC="$APP_DIR/assets/branding/app_icon.png"

if command -v desktop-file-validate >/dev/null; then
  desktop-file-validate "$DESKTOP" || die "desktop file failed validation"
fi
if command -v appstreamcli >/dev/null; then
  appstreamcli validate --no-net --explain "$META" >/dev/null || die "metainfo failed validation (run: appstreamcli validate $META)"
fi

# --- Filesystem tree shared by .deb and .rpm -----------------------------------

ROOT="$WORK/root"
mkdir -p "$ROOT$INSTALL_DIR" "$ROOT/usr/bin" "$ROOT/usr/share/applications" "$ROOT/usr/share/metainfo"
cp -a "$APP/." "$ROOT$INSTALL_DIR/"
ln -s "../..$INSTALL_DIR/$NAME" "$ROOT/usr/bin/$NAME"
install -m644 "$DESKTOP" "$ROOT/usr/share/applications/$APP_ID.desktop"
install -m644 "$META" "$ROOT/usr/share/metainfo/$APP_ID.metainfo.xml"

ICON_SIZES="512"
if command -v convert >/dev/null; then ICON_SIZES="512 256 128 64 48 32"; fi
for size in $ICON_SIZES; do
  dir="$ROOT/usr/share/icons/hicolor/${size}x${size}/apps"
  mkdir -p "$dir"
  if [[ "$size" == 512 ]]; then
    install -m644 "$ICON_SRC" "$dir/$APP_ID.png"
  else
    convert "$ICON_SRC" -resize "${size}x${size}" "$dir/$APP_ID.png"
    chmod 644 "$dir/$APP_ID.png"
  fi
done

find "$ROOT" -type d -exec chmod 755 {} +
find "$ROOT" -type f -exec chmod 644 {} +
chmod 755 "$ROOT$INSTALL_DIR/$NAME"

ARTIFACTS=()

# --- .deb -----------------------------------------------------------------------

if want deb; then
  command -v dpkg-deb >/dev/null || die "dpkg-deb not found (needed for .deb)"
  log "Building .deb"
  DEB_ROOT="$WORK/deb"
  cp -a "$ROOT" "$DEB_ROOT"
  mkdir -p "$DEB_ROOT/DEBIAN"
  {
    echo "Package: $NAME"
    echo "Version: $VERSION-$BUILD"
    echo "Architecture: amd64"
    echo "Maintainer: $MAINTAINER"
    echo "Installed-Size: $(du -sk "$DEB_ROOT" | cut -f1)"
    # libegl1, libgles2: the Flutter engine dlopen()s libEGL.so.1 and
    # libGLESv2.so.2, so they are not in the ELF dependencies, but the app
    # aborts at startup without them.
    echo "Depends: libc6 (>= $GLIBC_MIN), libgtk-3-0t64 | libgtk-3-0, libsecret-1-0, libepoxy0, libwayland-egl1, libegl1, libgles2, libstdc++6"
    echo "Recommends: avahi-daemon"
    echo "Suggests: gnome-keyring"
    echo "Section: net"
    echo "Priority: optional"
    echo "Homepage: $HOMEPAGE"
    echo "Description: $SUMMARY"
    sed 's/^/ /' <<<"$DESCRIPTION"
  } > "$DEB_ROOT/DEBIAN/control"
  DEB="$DIST_DIR/${NAME}_${VERSION}-${BUILD}_amd64.deb"
  dpkg-deb --root-owner-group -Zxz --build "$DEB_ROOT" "$DEB" >/dev/null
  ARTIFACTS+=("$DEB")
fi

# --- .rpm -----------------------------------------------------------------------

if want rpm; then
  command -v rpmbuild >/dev/null || die "rpmbuild not found (needed for .rpm)"
  log "Building .rpm"
  RPM_TOP="$WORK/rpmbuild"
  mkdir -p "$RPM_TOP"/{SPECS,RPMS,BUILD,BUILDROOT}
  SPEC="$RPM_TOP/SPECS/$NAME.spec"
  cat > "$SPEC" <<EOF
# Prebuilt binaries: no debuginfo, no stripping, no /usr/lib/.build-id links
# (those would clash with other Flutter apps that ship the same engine).
%global debug_package %{nil}
%global __os_install_post %{nil}
%global _build_id_links none
# Requirements are generated from the ELF files; bundled libraries are
# neither provided to nor required from the system.
%global __provides_exclude_from ^$INSTALL_DIR/.*\$
%global __requires_exclude ${BUNDLED_LIBS_RE}

Name:      $NAME
Version:   $VERSION
Release:   $BUILD
Summary:   $SUMMARY
License:   $LICENSE
URL:       $HOMEPAGE
# dlopen()ed by the Flutter engine, so not found by the ELF scan.
Requires:  libEGL.so.1()(64bit)
Requires:  libGLESv2.so.2()(64bit)
Recommends: avahi

%description
$DESCRIPTION

%install
mkdir -p "%{buildroot}"
cp -a "$ROOT/." "%{buildroot}/"

%files
%defattr(-,root,root,-)
$INSTALL_DIR
/usr/bin/$NAME
/usr/share/applications/$APP_ID.desktop
/usr/share/metainfo/$APP_ID.metainfo.xml
/usr/share/icons/hicolor/*/apps/$APP_ID.png
EOF
  # v4 package format and xz payload: readable by every rpm in use today.
  rpmbuild -bb --quiet --target x86_64 \
    --define "_topdir $RPM_TOP" \
    --define "_rpmformat 4" \
    --define "_binary_payload w9.xzdio" \
    --define "_build_name_fmt %%{NAME}-%%{VERSION}-%%{RELEASE}.%%{ARCH}.rpm" \
    "$SPEC"
  RPM="$DIST_DIR/$NAME-$VERSION-$BUILD.x86_64.rpm"
  mv "$RPM_TOP/RPMS/$NAME-$VERSION-$BUILD.x86_64.rpm" "$RPM"
  ARTIFACTS+=("$RPM")
fi

# --- AppImage -------------------------------------------------------------------

if want appimage; then
  log "Building AppImage"
  if [[ -z "${APPIMAGETOOL:-}" ]]; then
    TOOL_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/ferry-packaging"
    APPIMAGETOOL="$TOOL_DIR/appimagetool-x86_64.AppImage"
    if [[ ! -x "$APPIMAGETOOL" ]]; then
      log "Downloading appimagetool to $TOOL_DIR"
      mkdir -p "$TOOL_DIR"
      curl -fsSL -o "$APPIMAGETOOL.part" \
        https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage
      chmod +x "$APPIMAGETOOL.part"
      mv "$APPIMAGETOOL.part" "$APPIMAGETOOL"
    fi
  fi
  APPDIR="$WORK/AppDir"
  mkdir -p "$APPDIR/usr/share/metainfo"
  cp -a "$APP/." "$APPDIR/"
  cp -a "$ROOT/usr/share/icons" "$APPDIR/usr/share/"
  install -m644 "$DESKTOP" "$APPDIR/$APP_ID.desktop"
  install -m644 "$ICON_SRC" "$APPDIR/$APP_ID.png"
  ln -s "$APP_ID.png" "$APPDIR/.DirIcon"
  install -m644 "$META" "$APPDIR/usr/share/metainfo/$APP_ID.appdata.xml"
  cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/ferry" "$@"
EOF
  chmod 755 "$APPDIR/AppRun"
  APPIMAGE="$DIST_DIR/$NAME-$VERSION-x86_64.AppImage"
  rm -f "$APPIMAGE"
  # Extract-and-run so the tool works on hosts without FUSE (containers, CI).
  APPIMAGE_EXTRACT_AND_RUN=1 ARCH=x86_64 "$APPIMAGETOOL" --no-appstream "$APPDIR" "$APPIMAGE" >"$WORK/appimagetool.log" 2>&1 \
    || { cat "$WORK/appimagetool.log" >&2; die "appimagetool failed"; }
  ARTIFACTS+=("$APPIMAGE")
fi

# --- tar.gz ---------------------------------------------------------------------

if want tar; then
  log "Building .tar.gz"
  TAR_NAME="$NAME-$VERSION-linux-x86_64"
  TAR_DIR="$WORK/$TAR_NAME"
  cp -a "$APP" "$TAR_DIR"
  install -m644 "$DESKTOP" "$TAR_DIR/$APP_ID.desktop"
  install -m644 "$ICON_SRC" "$TAR_DIR/$APP_ID.png"
  install -m644 "$META" "$TAR_DIR/$APP_ID.metainfo.xml"
  TARBALL="$DIST_DIR/$TAR_NAME.tar.gz"
  tar -C "$WORK" --owner=0 --group=0 --numeric-owner -czf "$TARBALL" "$TAR_NAME"
  ARTIFACTS+=("$TARBALL")
fi

# --- Checksums --------------------------------------------------------------------

(cd "$DIST_DIR" && sha256sum "${ARTIFACTS[@]##*/}" > SHA256SUMS)

log "Done (glibc >= $GLIBC_MIN):"
(cd "$DIST_DIR" && ls -lh "${ARTIFACTS[@]##*/}" SHA256SUMS | awk '{print "    " $5 "\t" $9}')
