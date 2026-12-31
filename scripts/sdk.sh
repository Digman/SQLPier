#!/bin/bash
# 本机与 CI 只使用同一套 Xcode 自带的 SDK，不拼接其他工具链的 SDK。
select_macos_sdk() {
    local xcode
    xcode=$(xcodebuild -version)
    sdk=$(xcrun --sdk macosx --show-sdk-version)
    if [[ $xcode != $'Xcode 27.3\nBuild version 27C47' || $sdk != 27.3 || ${SQLPIER_SDK:-27.3} != 27.3 ]]; then
        printf 'Expected Xcode 27.3 (27C47) and macOS SDK 27.3. Check DEVELOPER_DIR and SQLPIER_SDK.\nFound %s, SDK %s.\n' "$xcode" "$sdk" >&2
        return 1
    fi
    SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
    export SDKROOT MACOSX_DEPLOYMENT_TARGET=13.0
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}/sdk-$sdk"
    # 构建、集成测试和装包必须使用同一目标，不能误取另一目录的旧二进制。
    export CARGO_BUILD_TARGET=aarch64-apple-darwin
    export SQLPIER_BIN="$CARGO_TARGET_DIR/$CARGO_BUILD_TARGET/release/sqlpier"
    echo "macOS minimum $MACOSX_DEPLOYMENT_TARGET, SDK $sdk"
}

# 布局测试使用独立应用与截图目录，不重复运行数据库套件。
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    cd -P "$(dirname "$0")/.."
    if [[ $# != 1 || $1 != --check-layout ]]; then
        echo 'Usage: bash scripts/sdk.sh --check-layout' >&2
        exit 2
    fi
    unset SQLPIER_GRID_REVIEW
    mkdir -p target
    out=$(mktemp -d target/layout-XXXXXXXX)
    bash scripts/build.sh "$out.app" --ui-tests
    SQLPIER_LAYOUT_REVIEW=1 bash scripts/visual.sh "$out.app" "$out"
fi
