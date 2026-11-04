#!/bin/bash
set -Eeuo pipefail
umask 077

repo="${1:-}"
target="${2:-}"
app_pid="${3:-}"
log_path="${MYRSS_UPDATE_LOG_PATH:-$HOME/Library/Logs/MyRSS/update.log}"
mkdir -p "$(dirname "$log_path")"
exec >> "$log_path" 2>&1

scratch=""
staging_dir=""
backup_temp=""
cleanup() {
    [[ -z "$scratch" ]] || rm -rf "$scratch" 2>/dev/null || true
    [[ -z "$staging_dir" ]] || rm -rf "$staging_dir" 2>/dev/null || true
    [[ -z "$backup_temp" ]] || rm -rf "$backup_temp" 2>/dev/null || true
}
trap cleanup EXIT

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
fail() {
    trap - ERR
    local reason="$1"
    log "ERROR: $reason"
    if [[ "${MYRSS_UPDATE_NO_DIALOG:-0}" != 1 ]]; then
        MYRSS_UPDATE_ERROR="$reason 详细日志：$log_path" \
            /usr/bin/osascript -e 'display alert "MyRSS 更新失败" message (system attribute "MYRSS_UPDATE_ERROR") as critical buttons {"好"}' \
            >/dev/null 2>&1 || true
    fi
    exit 1
}
trap 'fail "更新步骤失败（第 $LINENO 行），请检查更新日志。"' ERR

log "开始本地源码更新"
[[ "$repo" == /* && "$target" == /* && "$app_pid" =~ ^[0-9]+$ ]] || fail "更新参数无效。"
command -v xcodebuild >/dev/null 2>&1 || fail "未找到 xcodebuild，请安装完整 Xcode。"
xcodebuild -version >/dev/null 2>&1 || fail "无法使用完整 Xcode，请检查 xcode-select 设置。"
command -v xcrun >/dev/null 2>&1 || fail "未找到 Xcode 命令行工具。"

[[ -d "$repo/clients/apple" && -d "$target" && ! -L "$target" ]] || fail "仓库或已安装应用不存在。"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" == app.myrss.client ]] || fail "安装目标不是 MyRSS.app。"
[[ "$(git -C "$repo" rev-parse --show-toplevel)" == "$repo" ]] || fail "源码路径不是预期仓库。"
[[ "$(git -C "$repo" branch --show-current)" == feat/apple-client ]] || fail "源码仓库必须位于 feat/apple-client 分支。"
[[ -z "$(git -C "$repo" status --porcelain --untracked-files=all -- clients/apple)" ]] || fail "clients/apple 有未提交的改动；请先提交或清理后重试。"

log "拉取 origin/feat/apple-client"
git -C "$repo" pull --ff-only origin feat/apple-client >/dev/null 2>&1 || fail "Git 快进拉取失败，请检查网络、认证或分支状态。"
commit="$(git -C "$repo" rev-parse HEAD)"
log "源码已更新至 $commit"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/myrss-update.XXXXXX")"
resources="$(cd "$(dirname "$0")" && pwd -P)"
xcrun clang -O2 -Wall -Wextra -Werror "$resources/swap-app.c" -o "$scratch/swap-app" || fail "无法准备原子替换工具。"

log "构建 macOS Release"
xcodebuild -quiet -project "$repo/clients/apple/MyRSS.xcodeproj" -scheme MyRSS \
    -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$scratch/DerivedData" -allowProvisioningUpdates build \
    || fail "Xcode Release 构建失败；已安装应用未修改。"
candidate="$scratch/DerivedData/Build/Products/Release/MyRSS.app"
[[ -d "$candidate" ]] || fail "构建成功但找不到 MyRSS.app。"
/usr/bin/codesign --verify --deep --strict "$candidate" || fail "新构建的签名校验失败。"
plist="$candidate/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == app.myrss.client ]] || fail "新构建的 bundle ID 不正确。"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :MyRSSGitCommit' "$plist")" == "$commit" ]] || fail "新构建的 Git 版本信息不正确。"

parent="$(dirname "$target")"
[[ -w "$parent" ]] || fail "没有目标应用目录的写入权限。"
staging_dir="$(mktemp -d "$parent/.myrss-update.XXXXXX")"
staged="$staging_dir/MyRSS.app"
/usr/bin/ditto "$candidate" "$staged" || fail "无法将新应用复制到安装目录。"

backup_root="${MYRSS_UPDATE_BACKUP_DIR:-$HOME/Library/Application Support/MyRSS}"
mkdir -p "$backup_root"
backup_temp="$(mktemp -d "$backup_root/.myrss-backup.XXXXXX")"
backup="$backup_root/MyRSS.app.bak"
/usr/bin/ditto "$target" "$backup_temp/MyRSS.app.bak" || fail "无法备份已安装应用。"
previous=""
if [[ -e "$backup" ]]; then
    previous="$backup_root/.MyRSS.app.bak.previous.$$"
    mv "$backup" "$previous" || fail "无法替换旧备份。"
fi
if ! mv "$backup_temp/MyRSS.app.bak" "$backup"; then
    [[ -z "$previous" ]] || mv "$previous" "$backup" || true
    fail "无法保存应用备份。"
fi
[[ -z "$previous" ]] || rm -rf "$previous" || true
log "旧应用已备份到 $backup"

log "等待当前应用退出"
for ((i = 0; i < 120; i++)); do
    if [[ "$app_pid" == 0 ]] || ! kill -0 "$app_pid" 2>/dev/null; then break; fi
    sleep 1
done
if [[ "$app_pid" != 0 ]] && kill -0 "$app_pid" 2>/dev/null; then
    fail "应用未在两分钟内退出，安装已取消。"
fi
[[ -d "$target" && ! -L "$target" ]] || fail "安装目标在更新期间被移动。"

log "原子替换 $target"
"$scratch/swap-app" "$staged" "$target" || fail "无法原子替换应用；旧应用保持不变。"
if [[ "${MYRSS_UPDATE_NO_RELAUNCH:-0}" != 1 ]]; then
    if ! /usr/bin/open "$target"; then
        "$scratch/swap-app" "$staged" "$target" || true
        fail "重新启动失败，已尝试恢复旧应用。"
    fi
fi
log "更新完成：$commit"
