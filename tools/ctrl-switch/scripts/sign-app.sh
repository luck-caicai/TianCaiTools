#!/bin/zsh
# Stable local signing is opt-in. The profile contains only a public certificate SHA-1.
set -euo pipefail
task_app="${1:?Usage: zsh sign-app.sh <app-bundle>}"
task_profile="${CTRLSWITCH_SIGNING_PROFILE:-$HOME/Library/Application Support/TianCaiTools/Signing/ctrl-switch-identity.txt}"
if (( ${+CTRLSWITCH_SIGNING_IDENTITY} )); then
    task_identity="$CTRLSWITCH_SIGNING_IDENTITY"
elif [[ "${GITHUB_ACTIONS:-false}" != 'true' && -f "$task_profile" ]]; then
    task_identity=''
    IFS= read -r task_identity < "$task_profile" || [[ -n "$task_identity" ]]
else
    task_identity='-'
fi
task_args=(--force --sign "$task_identity" --timestamp=none)
if [[ "$task_identity" != '-' ]]; then
    if [[ ${#task_identity} -ne 40 || "$task_identity" == *[^0-9a-fA-F]* ]]; then
        print -u2 '固定签名配置无效：需要证书的 40 位 SHA-1；不会回退为临时签名。'
        exit 1
    fi
    if [[ -n "${CTRLSWITCH_SIGNING_KEYCHAIN:-}" ]]; then
        task_args+=(--keychain "$CTRLSWITCH_SIGNING_KEYCHAIN")
    fi
fi
codesign "${task_args[@]}" "$task_app"
codesign --verify --deep --strict "$task_app"
if [[ "$task_identity" != '-' ]]; then
    task_requirement="$(codesign -d -r- "$task_app" 2>&1)"
    task_requirement="${task_requirement#*designated => }"
    if [[ "$task_requirement" == *'cdhash'* || ( "$task_requirement" != *'certificate'* && "$task_requirement" != *'anchor'* ) ]]; then
        print -u2 '签名没有形成稳定的证书身份；构建中止，现有安装不变。'
        exit 1
    fi
    print '已使用固定证书身份签名。'
else
    print '已使用 ad-hoc 签名；此类构建更新后可能需要重新授权。'
fi
