#!/bin/zsh
# Desktop-only integration; unique pasteboard, synthetic records, no automatic paste.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$task_root/artifacts/clipboard-fixture-module-cache"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
    -module-cache-path "$task_root/artifacts/clipboard-fixture-module-cache" \
    "$task_root/src/ShortcutTransformer.swift" "$task_root/src/ClipboardState.swift" \
    "$task_root/src/ClipboardStore.swift" "$task_root/src/ClipboardService.swift" \
    "$task_root/src/ClipboardUIProtocol.swift" "$task_root/src/ClipboardPanel.swift" \
    "$task_root/src/ClipboardUIHost.swift" "$task_root/src/ClipboardUIProcess.swift" \
    "$task_root/src/ClipboardController.swift" "$task_root/tests/fixtures/ClipboardProcessFixture.swift" \
    -framework AppKit -framework ApplicationServices -framework ImageIO \
    -o "$task_root/artifacts/ClipboardProcessFixture"
"$task_root/artifacts/ClipboardProcessFixture" "$task_root/artifacts/clipboard-process-fixture.json"
