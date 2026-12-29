#!/bin/bash
release_sdk=26.5
clt_sdks=/Library/Developer/CommandLineTools/SDKs

# Shared by the app build and the offline checks. Only --local prefers the release SDK.
select_macos_sdk() {
    local prefer_release=${1:-0} requested=${SQLPIER_SDK:-} directory candidate
    if (( prefer_release )) && [[ -z $requested ]]; then requested=$release_sdk; fi
    if [[ -n $requested && ! $requested =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo 'SQLPIER_SDK must be an exact macOS SDK version, for example 26.5.' >&2
        return 1
    fi
    default_sdk=$(xcrun --sdk macosx --show-sdk-path)
    SDKROOT=$default_sdk
    sdk=$(plutil -extract Version raw -o - "$SDKROOT/SDKSettings.plist")
    if [[ -n $requested && $sdk != "$requested" ]]; then
        for directory in "${SDKROOT%/*}" "$clt_sdks"; do
            candidate="$directory/MacOSX$requested.sdk"
            [[ -d $candidate ]] || continue
            SDKROOT=$candidate
            sdk=$(plutil -extract Version raw -o - "$SDKROOT/SDKSettings.plist")
            break
        done
        if [[ $SDKROOT == "$default_sdk" && -z ${SQLPIER_SDK:-} ]]; then
            echo "macOS SDK $requested unavailable. Using the default SDK $sdk." >&2
        elif [[ $sdk != "$requested" ]]; then
            echo "Requested macOS SDK $requested is unavailable (found $sdk)." >&2
            return 1
        fi
    fi
    swift_sdk=(--sdk "$SDKROOT")
    # Swift Build can override --sdk with Xcode's default when compiling sources.
    if [[ $SDKROOT != "$default_sdk" ]]; then swift_sdk+=(--build-system native); fi
    export SDKROOT MACOSX_DEPLOYMENT_TARGET=13.0
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}/sdk-$sdk"
    echo "macOS minimum $MACOSX_DEPLOYMENT_TARGET, SDK $sdk ($SDKROOT)"
}

# Opt-in window checks. Never run the database suites a second time for another SDK.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    cd -P "$(dirname "$0")/.."
    if [[ $# != 1 || $1 != --check-layout ]]; then
        echo 'Usage: bash scripts/sdk.sh --check-layout' >&2
        exit 2
    fi
    versions=()
    if [[ -n ${SQLPIER_SDK:-} ]]; then
        versions+=("$SQLPIER_SDK")
    else
        active=$(xcrun --sdk macosx --show-sdk-path)
        for major in 26 27; do
            selected=
            for path in "$active" "${active%/*}"/MacOSX"$major".*.sdk "$clt_sdks"/MacOSX"$major".*.sdk; do
                [[ -d $path ]] || continue
                version=$(plutil -extract Version raw -o - "$path/SDKSettings.plist")
                [[ $version == "$major".* ]] || continue
                if [[ -z $selected || $version == "$release_sdk" ]]; then selected=$version; fi
            done
            if [[ -n $selected ]]; then
                versions+=("$selected")
            else
                echo "SKIP: macOS SDK $major not installed."
            fi
        done
    fi
    (( ${#versions[@]} )) || exit 2
    unset SQLPIER_GRID_REVIEW
    mkdir -p target
    out=$(mktemp -d target/layout-XXXXXXXX)
    for version in "${versions[@]}"; do
        app="$out-${version//./-}.app"
        SQLPIER_SDK=$version bash scripts/build.sh "$app" --ui-tests
        SQLPIER_LAYOUT_REVIEW=1 bash scripts/visual.sh "$app" "$out/$version"
    done
fi
