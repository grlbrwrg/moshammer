#!/usr/bin/env bash
# Fetch and build the pinned libghostty-vt release for Moshammer.
#
#   iOS arm64    official prebuilt static archive from the release XCFramework
#   Linux x86_64 static archive built from the release source tarball with Zig
#
# Outputs (see docs/ghostty-vt.md):
#   Vendor/ghostty-vt/ios-arm64/libghostty-vt.a       (not committed)
#   Vendor/ghostty-vt/linux-x86_64/libghostty-vt.a    (not committed)
#   Vendor/ghostty-vt/LICENSES/                        (committed)
#   Sources/CGhosttyVT/include/ghostty/                (committed)
#
# Every download is checked against the SHA-256 values pinned below. The
# script is idempotent: a step is skipped when its output exists and its stamp
# file matches the pinned inputs.
#
# Usage: Scripts/fetch-ghostty-vt.sh [--ios-only | --linux-only] [--force]
#
# Environment:
#   ZIG                Path to a Zig 0.17.x binary (default: `zig` on PATH,
#                      then ~/.local/zig-0.17.*/zig).
#   GHOSTTY_VT_CACHE   Download/build cache (default: Vendor/ghostty-vt/.cache).

set -euo pipefail

# ---- Pinned release ---------------------------------------------------------
# To update: change VERSION, then replace the three hashes with the values from
# https://release.files.ghostty.org/libghostty-vt/<VERSION>/SHA256SUMS
VERSION="1.0.0"
SHA256_SOURCE="4a6ef758be721923e1969e7b81b443dcc92d8dd3fb5a39600c03a8817a753676"
SHA256_DEPS="4d5ea5e448e4c7ea8fb55ccbaa8668f2a97d44f438cee831e2b7ecd162d85c29"
SHA256_XCFRAMEWORK="2c32b7409b2b6c2ef6cfd606526de357762ad458bdc27134ad074e86506a8bc2"

# Zig major.minor required by this release (build.zig.zon minimum_zig_version).
ZIG_SERIES="0.17"
# Linux build target and flags. Changing these invalidates the Linux stamp.
LINUX_TARGET="x86_64-linux-gnu.2.28"
ZIG_FLAGS=(-Doptimize=ReleaseFast -Dcpu=baseline "-Dtarget=${LINUX_TARGET}")

BASE_URL="https://release.files.ghostty.org/libghostty-vt/${VERSION}"
# The Ghostty release signing key, from PACKAGING-LIBGHOSTTY.md.
MINISIGN_PUBKEY="RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV"

SOURCE_TARBALL="libghostty-vt-${VERSION}.tar.gz"
DEPS_TARBALL="libghostty-vt-${VERSION}-deps.tar.gz"
XCFRAMEWORK_ZIP="ghostty-vt-${VERSION}.xcframework.zip"

# ---- Paths ------------------------------------------------------------------
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="${ROOT}/Vendor/ghostty-vt"
HEADERS="${ROOT}/Sources/CGhosttyVT/include/ghostty"
CACHE="${GHOSTTY_VT_CACHE:-${VENDOR}/.cache}"
DOWNLOADS="${CACHE}/downloads"
LIB_NAME="libghostty-vt.a"

# ---- Arguments --------------------------------------------------------------
do_ios=1
do_linux=1
force=0
for arg in "$@"; do
  case "${arg}" in
    --ios-only) do_linux=0 ;;
    --linux-only) do_ios=0 ;;
    --force) force=1 ;;
    -h | --help)
      sed -n '2,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument: ${arg}" >&2
      exit 2
      ;;
  esac
done
if [[ ${do_ios} -eq 0 && ${do_linux} -eq 0 ]]; then
  echo "error: --ios-only and --linux-only are mutually exclusive" >&2
  exit 2
fi

log() { echo "fetch-ghostty-vt: $*"; }
die() {
  echo "fetch-ghostty-vt: error: $*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# stamp_ok <stamp file> <expected content> <output file>...
stamp_ok() {
  local stamp="$1" expected="$2"
  shift 2
  [[ ${force} -eq 0 ]] || return 1
  [[ -f "${stamp}" && "$(cat "${stamp}")" == "${expected}" ]] || return 1
  local f
  for f in "$@"; do
    [[ -e "${f}" ]] || return 1
  done
}

# Verify the minisign signature when minisign is installed. The pinned SHA-256
# is always checked, so this is an extra check, not the only one.
minisign_verify() {
  local file="$1"
  if ! command -v minisign >/dev/null 2>&1; then
    log "minisign not installed; skipping signature check of $(basename "${file}") (SHA-256 verified)"
    return 0
  fi
  if [[ ! -f "${file}.minisig" ]]; then
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
      --output "${file}.minisig" "${BASE_URL}/$(basename "${file}").minisig"
  fi
  minisign -Vq -P "${MINISIGN_PUBKEY}" -m "${file}" ||
    die "minisign signature check failed for $(basename "${file}")"
  log "minisign signature OK: $(basename "${file}")"
}

# download <file name> <expected sha256>; leaves a verified file in DOWNLOADS.
download() {
  local name="$1" expected="$2" dest="${DOWNLOADS}/$1" actual
  mkdir -p "${DOWNLOADS}"
  if [[ -f "${dest}" ]]; then
    actual="$(sha256_of "${dest}")"
    if [[ "${actual}" == "${expected}" ]]; then
      return 0
    fi
    log "cached ${name} has the wrong checksum; downloading again"
    rm -f "${dest}" "${dest}.minisig"
  fi
  log "downloading ${name}"
  curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
    --output "${dest}.part" "${BASE_URL}/${name}"
  actual="$(sha256_of "${dest}.part")"
  if [[ "${actual}" != "${expected}" ]]; then
    rm -f "${dest}.part"
    die "SHA-256 mismatch for ${name}: expected ${expected}, got ${actual}"
  fi
  mv "${dest}.part" "${dest}"
  minisign_verify "${dest}"
}

# Replace Sources/CGhosttyVT/include/ghostty with the given header directory,
# or check that it is identical when headers were already installed by the
# other platform's step in this run.
headers_installed=0
install_headers() {
  local src="$1"
  [[ -f "${src}/vt.h" ]] || die "headers not found in ${src}"
  if [[ ${headers_installed} -eq 1 ]]; then
    diff -r "${src}" "${HEADERS}" >/dev/null ||
      die "iOS and Linux headers differ; the artifacts are not the same version"
    return 0
  fi
  if [[ -d "${HEADERS}" ]] && diff -r "${src}" "${HEADERS}" >/dev/null; then
    headers_installed=1
    return 0
  fi
  log "installing headers to ${HEADERS#"${ROOT}"/}"
  rm -rf "${HEADERS}"
  mkdir -p "$(dirname "${HEADERS}")"
  cp -R "${src}" "${HEADERS}"
  headers_installed=1
}

# ---- iOS --------------------------------------------------------------------
fetch_ios() {
  local out="${VENDOR}/ios-arm64" stamp="${VENDOR}/ios-arm64/.stamp"
  local expected="version=${VERSION} xcframework=${SHA256_XCFRAMEWORK}"
  if stamp_ok "${stamp}" "${expected}" "${out}/${LIB_NAME}" "${HEADERS}/vt.h"; then
    log "iOS arm64 archive is up to date"
    return 0
  fi
  need curl
  need unzip
  download "${XCFRAMEWORK_ZIP}" "${SHA256_XCFRAMEWORK}"

  local work="${CACHE}/xcframework"
  rm -rf "${work}"
  mkdir -p "${work}"
  unzip -q "${DOWNLOADS}/${XCFRAMEWORK_ZIP}" -d "${work}"
  local slice="${work}/ghostty-vt.xcframework/ios-arm64"
  local archive="${slice}/libghostty-vt-fat.a"
  [[ -f "${archive}" ]] || die "ios-arm64 archive not found in ${XCFRAMEWORK_ZIP}"

  install_headers "${slice}/Headers/ghostty"
  mkdir -p "${out}"
  rm -f "${stamp}"
  cp "${archive}" "${out}/${LIB_NAME}"
  echo "${expected}" >"${stamp}"
  rm -rf "${work}"
  log "installed ${out#"${ROOT}"/}/${LIB_NAME}"
}

# ---- Linux ------------------------------------------------------------------
find_zig() {
  local zig="${ZIG:-}"
  if [[ -z "${zig}" ]]; then
    if command -v zig >/dev/null 2>&1; then
      zig="$(command -v zig)"
    else
      local candidate
      for candidate in "${HOME}"/.local/zig-"${ZIG_SERIES}".*/zig; do
        [[ -x "${candidate}" ]] && zig="${candidate}"
      done
    fi
  fi
  if [[ -z "${zig}" ]] || ! command -v "${zig}" >/dev/null 2>&1; then
    cat >&2 <<EOF
fetch-ghostty-vt: error: Zig ${ZIG_SERIES}.x is required to build the Linux archive, and was not found.
  Install it without root from https://ziglang.org/download/ , for example:
    curl -fLO https://ziglang.org/download/${ZIG_SERIES}.1/zig-x86_64-linux-${ZIG_SERIES}.1.tar.xz
    mkdir -p ~/.local/zig-${ZIG_SERIES}.1
    tar -xJf zig-x86_64-linux-${ZIG_SERIES}.1.tar.xz -C ~/.local/zig-${ZIG_SERIES}.1 --strip-components=1
  Then run this script again, or point ZIG at the binary: ZIG=/path/to/zig $0
  To fetch only the iOS archive, pass --ios-only.
EOF
    exit 1
  fi
  local version
  version="$("${zig}" version 2>/dev/null || true)"
  if [[ "${version}" != "${ZIG_SERIES}."* || "${version}" == *-dev* ]]; then
    die "libghostty-vt ${VERSION} needs a released Zig ${ZIG_SERIES}.x, but ${zig} reports '${version}'. Set ZIG to a ${ZIG_SERIES}.x binary."
  fi
  ZIG_BIN="${zig}"
}

# Unpack the source and dependency tarballs side by side into CACHE/src.
unpack_sources() {
  need curl
  need tar
  download "${SOURCE_TARBALL}" "${SHA256_SOURCE}"
  download "${DEPS_TARBALL}" "${SHA256_DEPS}"
  SRC_ROOT="${CACHE}/src"
  local marker="${SRC_ROOT}/.unpacked" expected="${SHA256_SOURCE} ${SHA256_DEPS}"
  if [[ -f "${marker}" && "$(cat "${marker}")" == "${expected}" ]]; then
    return 0
  fi
  rm -rf "${SRC_ROOT}"
  mkdir -p "${SRC_ROOT}"
  tar -xzf "${DOWNLOADS}/${SOURCE_TARBALL}" -C "${SRC_ROOT}"
  tar -xzf "${DOWNLOADS}/${DEPS_TARBALL}" -C "${SRC_ROOT}"
  [[ -f "${SRC_ROOT}/libghostty-vt-${VERSION}/LIB_VERSION" ]] ||
    die "unexpected source tarball layout"
  echo "${expected}" >"${marker}"
}

build_linux() {
  local out="${VENDOR}/linux-x86_64" stamp="${VENDOR}/linux-x86_64/.stamp"
  local expected="version=${VERSION} source=${SHA256_SOURCE} deps=${SHA256_DEPS} flags=${ZIG_FLAGS[*]}"
  if stamp_ok "${stamp}" "${expected}" "${out}/${LIB_NAME}" "${HEADERS}/vt.h"; then
    log "Linux x86_64 archive is up to date"
    return 0
  fi
  find_zig
  unpack_sources

  # Zig 0.17 can crash unless the global cache starts empty, and an empty
  # cache proves the build only used the packages in the deps tarball.
  local build="${CACHE}/build"
  rm -rf "${build}"
  mkdir -p "${build}/global-cache" "${build}/local-cache"
  log "building Linux archive with $("${ZIG_BIN}" version) (${ZIG_FLAGS[*]}); this takes a few minutes"
  (
    cd "${SRC_ROOT}/libghostty-vt-${VERSION}"
    ZIG_GLOBAL_CACHE_DIR="${build}/global-cache" \
      ZIG_LOCAL_CACHE_DIR="${build}/local-cache" \
      "${ZIG_BIN}" build \
      --prefix "${build}/out" \
      --system "../libghostty-vt-${VERSION}-deps" \
      "${ZIG_FLAGS[@]}"
  )
  [[ -f "${build}/out/lib/${LIB_NAME}" ]] || die "build did not produce lib/${LIB_NAME}"

  install_headers "${build}/out/include/ghostty"
  mkdir -p "${out}"
  rm -f "${stamp}"
  cp "${build}/out/lib/${LIB_NAME}" "${out}/${LIB_NAME}"
  echo "${expected}" >"${stamp}"
  rm -rf "${build}"
  log "installed ${out#"${ROOT}"/}/${LIB_NAME}"
}

# ---- Licenses ---------------------------------------------------------------
# Copies the license of libghostty-vt and of every third-party project that is
# compiled into it ("use": "linked" in deps/libghostty-vt-third-party.json).
install_licenses() {
  local out="${VENDOR}/LICENSES" stamp="${VENDOR}/LICENSES/.stamp"
  local expected="version=${VERSION} source=${SHA256_SOURCE} deps=${SHA256_DEPS}"
  if stamp_ok "${stamp}" "${expected}" "${out}/libghostty-vt-LICENSE"; then
    return 0
  fi
  unpack_sources
  local src="${SRC_ROOT}/libghostty-vt-${VERSION}" deps="${SRC_ROOT}/libghostty-vt-${VERSION}-deps"
  local manifest="${src}/deps/libghostty-vt-third-party.json"
  [[ -f "${manifest}" ]] || die "third-party manifest not found in the source tarball"

  rm -rf "${out}"
  mkdir -p "${out}"
  cp "${src}/LICENSE" "${out}/libghostty-vt-LICENSE"
  cp "${manifest}" "${out}/third-party.json"

  # The manifest is generated JSON with one field per line, so it can be read
  # without a JSON parser: remember name/hash/path, act on each "use" line.
  local line name="" hash="" path="" dir f copied
  while IFS= read -r line; do
    case "${line}" in
      *'"name":'*)
        name="$(sed -E 's/.*"name": *"([^"]*)".*/\1/' <<<"${line}")"
        hash=""
        path=""
        ;;
      *'"hash":'*) hash="$(sed -E 's/.*"hash": *"([^"]*)".*/\1/' <<<"${line}")" ;;
      *'"path":'*) path="$(sed -E 's/.*"path": *"([^"]*)".*/\1/' <<<"${line}")" ;;
      *'"use": "linked"'*)
        [[ "${name}" =~ ^[A-Za-z0-9_.+-]+$ ]] || die "unexpected third-party name: ${name}"
        if [[ -n "${path}" ]]; then
          dir="${src}/${path}"
        elif [[ -n "${hash}" ]]; then
          dir="${deps}/${hash}"
        else
          die "third-party entry ${name} has neither hash nor path"
        fi
        [[ -d "${dir}" ]] || die "license directory for ${name} not found: ${dir}"
        copied=0
        for f in "${dir}"/LICENSE* "${dir}"/COPYING* "${dir}"/NOTICE* "${dir}"/PATENTS*; do
          [[ -f "${f}" ]] || continue
          cp "${f}" "${out}/${name}-$(basename "${f}")"
          copied=1
        done
        [[ ${copied} -eq 1 ]] || die "no license file found for ${name} in ${dir}"
        ;;
    esac
  done <"${manifest}"

  echo "${expected}" >"${stamp}"
  log "installed licenses to ${out#"${ROOT}"/}"
}

# uucode's LICENSE.md refers to two more licence files (`licenses/LICENSE_unicode`: the
# Unicode License V3 of its data tables; `licenses/LICENSE_Bjoern_Hoehrmann`: MIT, the
# UTF-8 decoder). The release tarball of the dependency leaves that directory out, so the
# two files come from the uucode repository at the commit third-party.json pins, checked
# against the SHA-256 values below. Support/ThirdPartyNotices.txt needs them
# (Scripts/make-notices.sh). Update commit and hashes together with VERSION.
UUCODE_COMMIT="1fb73433bba5d93366c57f23ff2e9d7939746500"
UUCODE_SUBLICENSES=(
  "LICENSE_unicode 1eda5a3b026870c737b22e8bcd4954338612c790db688242e003f41a4fa95175"
  "LICENSE_Bjoern_Hoehrmann de219cece932aad5a817bf763393d8d149d378a15d2ad5320e3331eac07626dd"
)
install_uucode_sublicenses() {
  local out="${VENDOR}/LICENSES" entry name sum dest
  grep -q "\"commit\": \"${UUCODE_COMMIT}\"" "${out}/third-party.json" \
    || die "third-party.json pins another uucode commit: update UUCODE_COMMIT and the hashes"
  for entry in "${UUCODE_SUBLICENSES[@]}"; do
    name="${entry%% *}"
    sum="${entry##* }"
    dest="${out}/uucode-licenses-${name}"
    if [[ -f "${dest}" && "$(sha256_of "${dest}")" == "${sum}" ]]; then continue; fi
    need curl
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --output "${dest}.tmp" \
      "https://raw.githubusercontent.com/jacobsandlund/uucode/${UUCODE_COMMIT}/licenses/${name}"
    [[ "$(sha256_of "${dest}.tmp")" == "${sum}" ]] || die "SHA-256 mismatch for uucode ${name}"
    mv "${dest}.tmp" "${dest}"
    log "installed ${dest#"${ROOT}"/}"
  done
}

# ---- Main -------------------------------------------------------------------
mkdir -p "${VENDOR}"
if [[ ${do_ios} -eq 1 ]]; then fetch_ios; fi
if [[ ${do_linux} -eq 1 ]]; then build_linux; fi
install_licenses
install_uucode_sublicenses
log "done (libghostty-vt ${VERSION})"
