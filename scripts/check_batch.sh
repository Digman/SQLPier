#!/bin/bash
# Run after a batch of changes. This entry point never launches AppKit or a
# database container, and its RPC tests start disposable, private services.
set -euo pipefail
cd -P "$(dirname "$0")/.."
if [[ $# != 0 ]]; then
    printf '%s\n' 'Usage: bash scripts/check_batch.sh' >&2
    exit 2
fi
unset SQLPIER_HOME SQLPIER_RENDER SQLPIER_TEST_PORT SQLPIER_PREVIEW_BACKGROUND SQLPIER_UPDATES
source scripts/sdk.sh
select_macos_sdk
export CARGO_BUILD_JOBS=3
python3 scripts/check_locales.py --self-test
python3 scripts/check_plan.py --self-test
python3 scripts/check_ui.py
shellcheck scripts/*.sh
nice -n 12 cargo fmt --check
nice -n 12 cargo test --release --locked
nice -n 12 cargo clippy --release --locked --all-targets -- -D warnings
nice -n 12 cargo build --release --locked
python3 scripts/check_package.py --helper "$SQLPIER_BIN"
# Type-check the desktop and its test hooks together, as one Swift module.
swift_sources=()
while IFS= read -r -d '' source; do
    swift_sources+=("$source")
done < <(find macOS -type f -name '*.swift' -print0)
nice -n 12 xcrun swiftc -sdk "$SDKROOT" -typecheck -swift-version 5 -D SQLPIER_UI_TESTS "${swift_sources[@]}"
nice -n 12 swift test -c release --jobs 3 --sdk "$SDKROOT" --scratch-path "target/sdk-$sdk/swift"
suites=(
    integration lifecycle transport interruptions connection_library cli
    mcp_tools mcp_compat mcp_http audit mcp_pool desktop_channel logical_pages catalog schema_metadata
    quick_connections workspace_connections
)
for suite in "${suites[@]}"; do
    nice -n 12 python3 "tests/$suite.py"
done
printf '%s\n' 'Command-line checks passed. App windows and external databases were not used.'
