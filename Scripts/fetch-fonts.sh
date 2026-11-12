#!/usr/bin/env bash
# Fetches the bundled terminal fonts into Support/Fonts (ADR 0013).
#
# The fonts ARE committed (they are small and every build needs them); this script documents
# where they came from and re-creates them bit for bit. It is idempotent: when every file in
# Support/Fonts/SHA256SUMS is present and matches, nothing is downloaded.
#
# All three families are SIL Open Font License 1.1, taken unmodified from the projects'
# official GitHub releases (pinned versions, archive SHA-256 checked before unpacking):
#   JetBrains Mono   2.304                https://github.com/JetBrains/JetBrainsMono
#   IBM Plex Mono    1.1.0                https://github.com/IBM/plex
#   Source Code Pro  2.042R-u/1.062R-i    https://github.com/adobe-fonts/source-code-pro
# Regular, Bold, Italic and Bold Italic only.
#
# No Nerd Font patched builds: their icon sets include CC BY 4.0 glyphs (Codicons, Font
# Awesome) and an unlicensed logo set, which CLAUDE.md's licence list does not allow.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/Support/Fonts"
sums="$dest/SHA256SUMS"

if [ -f "$sums" ] && (cd "$dest" && sha256sum --quiet -c SHA256SUMS >/dev/null 2>&1); then
    echo "Support/Fonts is up to date."
    exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$dest"

# fetch <name> <url> <sha256>
fetch() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$work/$1" "$2"
    echo "$3  $work/$1" | sha256sum --quiet -c -
}

fetch jb.zip \
    "https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip" \
    6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf
fetch plex.zip \
    "https://github.com/IBM/plex/releases/download/%40ibm%2Fplex-mono%401.1.0/ibm-plex-mono.zip" \
    4bfc936d0e1fd19db6327a3786eabdbc3dc0d464500576f6458f6706df68d26c
fetch scp.zip \
    "https://github.com/adobe-fonts/source-code-pro/releases/download/2.042R-u%2F1.062R-i%2F1.026R-vf/TTF-source-code-pro-2.042R-u_1.062R-i.zip" \
    0c85bac90d15c040b82939aa92bc8404420fccc02e37bbcb9c93a7f21abb52c6
# The Source Code Pro archive has no licence file; it is in the repository at the same tag.
fetch scp-license.md \
    "https://raw.githubusercontent.com/adobe-fonts/source-code-pro/2.042R-u/1.062R-i/1.026R-vf/LICENSE.md" \
    7c940e28a5388e9bba866cf0e408edda45fe0899ba98665b8f6ab31dc5e4b8ff

# extract <zip> <path in zip> <file name in Support/Fonts>
extract() {
    unzip -p "$work/$1" "$2" >"$dest/$3"
}

for face in Regular Bold Italic BoldItalic; do
    extract jb.zip "fonts/ttf/JetBrainsMono-$face.ttf" "JetBrainsMono-$face.ttf"
    extract plex.zip "ibm-plex-mono/fonts/complete/ttf/IBMPlexMono-$face.ttf" "IBMPlexMono-$face.ttf"
done
extract jb.zip "OFL.txt" "LICENSE-JetBrainsMono.txt"
extract plex.zip "ibm-plex-mono/LICENSE.txt" "LICENSE-IBMPlexMono.txt"
for face in Regular Bold It BoldIt; do
    extract scp.zip "TTF/SourceCodePro-$face.ttf" "SourceCodePro-$face.ttf"
done
cp "$work/scp-license.md" "$dest/LICENSE-SourceCodePro.md"

if [ -f "$sums" ]; then
    (cd "$dest" && sha256sum --quiet -c SHA256SUMS)
    echo "Support/Fonts restored and verified."
else
    (cd "$dest" && sha256sum -- *.ttf LICENSE-* >SHA256SUMS)
    echo "Support/Fonts created; SHA256SUMS written."
fi
