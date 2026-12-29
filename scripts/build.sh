#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
app=${1-dist/SQLPier.app}
usage() {
    printf '%s\n' 'Usage: bash scripts/build.sh [path.app [--local] [--updates] | target/name.app --ui-tests]' >&2
    exit 2
}
[[ $app != -* && $app == *.app ]] || usage
if (( $# )); then shift; fi
local_build=0
updates=0
testing=0
for flag in "$@"; do
    case "$flag" in
        --local) local_build=1 ;;
        --updates) updates=1 ;;
        --ui-tests) testing=1 ;;
        *) usage ;;
    esac
done
(( $# == local_build + updates + testing && (!testing || $# == 1) )) || usage
if (( testing )); then
    [[ $app =~ ^target/[A-Za-z0-9_-]+\.app$ ]] || usage
fi

# 只有显式的本机构建才读取证书指纹。配置是数据，不能作为 Shell 脚本加载。
local_identity() {
    /usr/bin/python3 -IB - <<'PY'
import os, re, stat, subprocess
from pathlib import Path

folder = Path.home() / '.config/sqlpier'
path = folder / 'signing-identity'
if folder.resolve() != folder or not folder.is_dir() or folder.stat().st_uid != os.getuid() or folder.stat().st_mode & 0o022:
    raise SystemExit('Use a private ~/.config/sqlpier directory owned by your account.')
try:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
            raise SystemExit('Use a regular signing-identity file owned by your account with mode 0600.')
        raw = os.read(fd, 42)
    finally:
        os.close(fd)
except OSError:
    raise SystemExit('Cannot read ~/.config/sqlpier/signing-identity. See docs/PACKAGING.md.')
if not re.fullmatch(rb'[0-9a-fA-F]{40}\n?', raw):
    raise SystemExit('Expected exactly one 40-digit certificate fingerprint.')
identity = raw.strip().upper()
result = subprocess.run(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'], capture_output=True)
if result.returncode or not re.search(rb'^\s*\d+\)\s+' + identity + rb'\s+"Apple Development: ', result.stdout, re.M):
    raise SystemExit('The configured Apple Development signing identity is unavailable or invalid.')
print(identity.decode('ascii'))
PY
}

identity=-
unset SQLPIER_UPDATES
if (( local_build )); then
    if [[ -n ${CI:-} || -n ${GITHUB_ACTIONS:-} ]]; then
        printf '%s\n' 'Personal signing is disabled in CI.' >&2
        exit 2
    fi
    identity=$(local_identity)
    if (( updates )) && [[ -z ${SQLPIER_SPARKLE_PUBLIC_KEY:-} ]]; then
        printf '%s\n' 'No update public key. Building a local app with setup instructions only.' >&2
        updates=0
        set -- --local
    fi
fi
if (( updates )); then
    : "${SQLPIER_SPARKLE_PUBLIC_KEY:?Set the Sparkle public key for distribution builds}"
    export SQLPIER_UPDATES=1
fi
if [[ -e "$app" || -L "$app" ]]; then
    printf 'Choose a new output path instead of replacing %s.\n' "$app" >&2
    exit 1
fi
source scripts/sdk.sh
select_macos_sdk "$local_build"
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
build=(swift build -c release "${swift_sdk[@]}")
variant=app
if (( local_build )); then
    build+=(-Xswiftc -DSQLPIER_LOCAL)
    variant=local
elif (( testing )); then
    build+=(-Xswiftc -DSQLPIER_UI_TESTS)
    variant=ui
fi
if (( updates )); then
    # The feed signer and update probes use the same pinned tools across SDKs.
    swift package --scratch-path target/update-build resolve
    variant+=-updates
fi
build+=(--scratch-path "target/sdk-$sdk/$variant")
# Swift Build can stamp the deployment target as the SDK, changing AppKit layout.
# With an alternate SDK, keep the native linker's version and verify it below.
if [[ $SDKROOT == "$default_sdk" ]]; then
    build+=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MACOSX_DEPLOYMENT_TARGET" -Xlinker "$sdk")
fi
"${build[@]}"
bin=$("${build[@]}" --show-bin-path)
helper_bin="$CARGO_TARGET_DIR/$host/release/sqlpier"
for binary in "$bin/SQLPier" "$helper_bin"; do
    linked=$(xcrun vtool -show-build "$binary")
    if [[ ! -x $binary || $(xcrun lipo -archs "$binary") != arm64 ]] ||
        ! awk -v target="$MACOSX_DEPLOYMENT_TARGET" -v sdk="$sdk" '
            $1=="platform" && $2=="MACOS" { mac=1 }
            $1=="minos" && $2==target { minimum=1 }
            $1=="sdk" && $2==sdk { current=1 }
            END { exit !(mac && minimum && current) }' <<< "$linked"; then
        printf 'Expected arm64 macOS %s, SDK %s for %s.\n%s\n' "$MACOSX_DEPLOYMENT_TARGET" "$sdk" "$binary" "$linked" >&2
        exit 1
    fi
done
mkdir -p "$(dirname "$app")"
mkdir "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
# Swift's debug map contains absolute paths. Remove it before signing the bundle.
xcrun strip -S -o "$app/Contents/MacOS/SQLPier" "$bin/SQLPier"
cp "$helper_bin" "$app/Contents/Helpers/sqlpier"
if (( updates )); then
    mkdir "$app/Contents/Frameworks"
    ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
    /usr/bin/codesign --verify --deep --strict "$app/Contents/Frameworks/Sparkle.framework"
    otool -L "$app/Contents/MacOS/SQLPier" | grep -F '@rpath/Sparkle.framework/'
fi
python3 scripts/resources.py "$app" "$@"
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
helper="$app/Contents/Helpers/sqlpier"
if (( local_build )); then
    # 构建期间若证书或配置发生变化，不改签其他身份，也不退回临时签名。
    if [[ $(local_identity) != "$identity" ]]; then
        printf '%s\n' 'Local signing identity changed. Build stopped.' >&2
        exit 1
    fi
    /usr/bin/codesign --force --sign "$identity" --identifier app.sqlpier.helper --timestamp=none "$helper"
else
    /usr/bin/codesign --force --sign - --timestamp=none "$helper"
fi
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
if (( local_build )); then
    for code in "$helper" "$app"; do
        identifier=app.sqlpier.desktop
        if [[ $code == "$helper" ]]; then identifier=app.sqlpier.helper; fi
        /usr/bin/codesign --verify --strict \
            -R="identifier \"$identifier\" and anchor apple generic and certificate leaf = H\"$identity\"" "$code"
    done
fi
python3 scripts/check_package.py "$app" "$@"
echo "Built $app"
