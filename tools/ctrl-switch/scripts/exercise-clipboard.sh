#!/bin/zsh
# Local UI QA only. Uses synthetic data, an isolated pasteboard and temporary storage.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$task_root/artifacts/clipboard-fixture-module-cache"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
    -module-cache-path "$task_root/artifacts/clipboard-fixture-module-cache" \
    "$task_root/src/ShortcutTransformer.swift" "$task_root/src/ClipboardState.swift" \
    "$task_root/src/ClipboardStore.swift" "$task_root/src/ClipboardService.swift" \
    "$task_root/src/ClipboardUIProtocol.swift" \
    "$task_root/src/ClipboardPanel.swift" "$task_root/src/ClipboardController.swift" \
    "$task_root/tests/fixtures/ClipboardFixture.swift" \
    -framework AppKit -framework ApplicationServices -framework ImageIO \
    -o "$task_root/artifacts/ClipboardFixture"
"$task_root/artifacts/ClipboardFixture" "$task_root/artifacts/clipboard-fixture.json"
if [[ "${1:-}" == '--stress' ]]; then
    task_store="$(mktemp -d "$task_root/artifacts/clipboard-stress-XXXXXX")"
    "$task_root/artifacts/ClipboardFixture" --prepare-stress "$task_store"
    "$task_root/artifacts/ClipboardFixture" --stress "$task_store" "$task_root/artifacts/clipboard-stress.json"
fi
