#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=13.0
python3 scripts/check_locales.py --self-test
# Rust embeds source file names in diagnostics, including paths to dependencies.
# Keep the toolchain and registry locations out of distributed executables.
flags=()
if [[ -n ${CARGO_ENCODED_RUSTFLAGS:-} ]]; then
    IFS=$'\x1f' read -r -a flags <<< "$CARGO_ENCODED_RUSTFLAGS"
elif [[ -n ${RUSTFLAGS:-} ]]; then
    read -r -a flags <<< "$RUSTFLAGS"
fi
flags+=("--remap-path-prefix=$HOME=/build" "--remap-path-prefix=$PWD=/src/sqlpier")
encoded=$(printf '%s\x1f' "${flags[@]}")
# Only remap target artifacts. Host proc macros need their real build paths.
host=$(rustc -vV | awk '/^host: / {print $2}')
test -n "$host"
CARGO_ENCODED_RUSTFLAGS="${encoded%$'\x1f'}" cargo build --release --locked --target "$host"
app=${1:-dist/SQLPier.app}
if [[ $# -gt 1 && ( $2 != --ui-tests || ! $app =~ ^target/[A-Za-z0-9_-]+\.app$ || $# -gt 2 ) ]]; then
    echo "UI test bundles must use target/<name>.app --ui-tests" >&2
    exit 2
fi
# Swift Build may stamp the deployment target as the SDK. AppKit uses the
# linked SDK to decide how to position title bar accessories on macOS 27.
sdk=$(xcrun --sdk macosx --show-sdk-version)
build=(swift build -c release)
if [[ $# -eq 2 ]]; then
    build+=(-Xswiftc -DSQLPIER_UI_TESTS --scratch-path target/ui-build)
fi
"${build[@]}" -Xlinker -platform_version -Xlinker macos \
    -Xlinker "$MACOSX_DEPLOYMENT_TARGET" -Xlinker "$sdk"
bin=$("${build[@]}" --show-bin-path)
if [[ -e "$app" || -L "$app" ]]; then
    echo "Choose a new output path instead of replacing $app." >&2
    exit 1
fi
test -x "$bin/SQLPier"
linked=$(xcrun vtool -show-build "$bin/SQLPier")
printf '%s\n' "$linked" | awk -v target="$MACOSX_DEPLOYMENT_TARGET" -v sdk="$sdk" '
    $1=="minos" && $2 == target { minimum=1 }
    $1=="sdk" && $2 == sdk { current=1 }
    END { if (!minimum || !current) exit 1 }'
echo "AppKit minimum $MACOSX_DEPLOYMENT_TARGET, SDK $sdk"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
# Swift's debug map contains absolute paths. Remove it before signing the bundle.
xcrun strip -S -o "$app/Contents/MacOS/SQLPier" "$bin/SQLPier"
cp "target/$host/release/sqlpier" "$app/Contents/Helpers/sqlpier"
python3 scripts/resources.py "$app" "${2:-}"
work=$(mktemp -d "${TMPDIR:-/tmp}/sqlpier-icons.XXXXXXXX")
trap 'rm -f "$work"/AppIcon.iconset/icon_*.png; rmdir "$work/AppIcon.iconset" "$work"' EXIT
mkdir "$work/AppIcon.iconset"
for size in 16 32 128 256 512; do
    for ratio in 1 2; do
        px=$((size * ratio))
        suffix=
        if [[ $ratio -eq 2 ]]; then suffix=@2x; fi
        sips -z "$px" "$px" design-system/art/SQLPier.png --out "$work/AppIcon.iconset/icon_${size}x${size}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app/Contents/Helpers/sqlpier"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"
python3 scripts/check_package.py "$app" "${2:-}"
echo "Built $app"
