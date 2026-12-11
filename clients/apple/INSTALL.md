# Mac 与 iPhone 日常安装

工程：`clients/apple/MyRSS.xcodeproj`，scheme：`MyRSS`。使用完整 Xcode（本次为 27.2），Mac 需 macOS 14+，iPhone 需 iOS 17+。以下命令从仓库根目录运行。

服务地址填写 `https://local.xinsuanzhiqing.com/myrss`。旧地址 `https://120.26.210.200/myrss`、`https://api.yuweijie101.top` 暂时仍可使用。

## Mac

已安装版本在 `/Applications/MyRSS.app`，可从 Finder「应用程序」打开或拖入 Dock。首次安装或手动重建时运行：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-release-mac -allowProvisioningUpdates build
ditto /tmp/myrss-release-mac/Build/Products/Release/MyRSS.app /Applications/MyRSS.app
open /Applications/MyRSS.app
```

没有 `/Applications` 写权限时，将复制目标改为 `~/Applications/MyRSS.app`；菜单自动更新仅支持 `/Applications/MyRSS.app`，权限不足时会报错，已安装应用不会被替换。工程使用当前 Personal Team `M7FNUMRM94` 和 Apple Development 签名；保持同一证书、团队和 Mac bundle ID `app.myrss.client`，不要每次重签为临时身份。另一台 Mac 需在 Xcode「Settings → Accounts」登录自己的 Apple ID，并在「Signing & Capabilities」选择自己的团队。签名证书的私钥由系统管理；首次构建若出现 codesign 授权提示，请由用户本人处理。

### 从应用菜单更新

从 `/Applications/MyRSS.app` 启动，打开「MyRSS → 检查更新…」。应用构建时将 Git 提交、分支和仓库绝对路径写入 Info.plist；没有 Git 信息的构建会显示明确错误。检查会在原仓库执行 `git fetch origin feat/apple-client`，比较构建提交与 `origin/feat/apple-client`，显示「已是最新版本」或「有新版本 (N 个提交)」及最近五条提交。只有可快进的更新可点击「更新并重启」。

点击后应用退出，独立脚本先确认源码仓库位于 `feat/apple-client` 且 `clients/apple` 无已跟踪或未跟踪的改动，再执行 `git pull --ff-only`、完整 Xcode 的 macOS Release 构建和签名校验。构建成功后等待当前进程退出，在目标目录暂存新 App，并使用原子目录交换替换。旧版本保存在 `~/Library/Application Support/MyRSS/MyRSS.app.bak`，过程记录在 `~/Library/Logs/MyRSS/update.log`；Xcode 缺失、拉取失败、构建失败、写入权限不足等情况会弹出错误框并留下日志。此过程只更新 Mac App，不部署服务端，也不使用 Sparkle/appcast。

此个人签名的 Mac 构建关闭了 App Sandbox，使其能访问源码并运行 Git/Xcode；因此应用获得普通用户的文件访问权限，不能作为 Mac App Store 沙盒版分发。API 认证仍开启。已有凭据继续使用原沙盒容器中的私有文件 `~/Library/Containers/app.myrss.client/Data/Library/Application Support/MyRSS/credentials.json`，不会读取或迁移旧 Keychain；若普通偏好设置还没有服务地址，会从原沙盒偏好中恢复该地址。没有旧凭据的新安装使用 `~/Library/Application Support/MyRSS/credentials.json`。不要把这两个文件、更新日志或签名材料加入 Git。

在干净的开发分支验证脚本时，只用 `/tmp` 下的应用副本，不操作正在使用的安装版：

```sh
test_dir="$(mktemp -d /tmp/myrss-updater-e2e.XXXXXX)"
ditto /tmp/myrss-release-mac/Build/Products/Release/MyRSS.app "$test_dir/MyRSS.app"
MYRSS_UPDATE_LOG_PATH="$test_dir/update.log" \
MYRSS_UPDATE_BACKUP_DIR="$test_dir/backup" \
MYRSS_UPDATE_NO_RELAUNCH=1 MYRSS_UPDATE_NO_DIALOG=1 \
  bash clients/apple/Resources/update.sh "$PWD" "$test_dir/MyRSS.app" 0
codesign --verify --deep --strict "$test_dir/MyRSS.app"
ls -d "$test_dir/backup/MyRSS.app.bak"
```

Mac 启动会读取现有私有文件，无需重新输入有效 API token，也不读取或迁移旧 Keychain 项。凭据目录权限 `0700`、文件权限 `0600`。不要将该文件提交到 Git、复制到日志或发到聊天中。服务地址保存在应用偏好，连接设置可用 `⌘,` 打开。

## iPhone 首次安装

1. 在 Xcode「Settings → Accounts」登录免费 Apple ID；工程「MyRSS → Signing & Capabilities」启用 Automatically manage signing，选择自己的 Personal Team。当前团队是 `M7FNUMRM94`，iOS 独立 bundle ID 是 `app.myrss.yuweijie101.ios`。
2. 用 USB 连接并解锁 iPhone，点「信任此电脑」。在「设置 → 隐私与安全性 → 开发者模式」启用并按提示重启、确认；已配对且 Xcode 支持网络连接的设备也可无线安装。
3. 在 Xcode 选择真实 iPhone 后按 Run，或运行以下脚本：

```sh
xcrun devicectl list devices
clients/apple/scripts/install-ios.sh
# 多台真机时，显式传入上一步的 UDID：
clients/apple/scripts/install-ios.sh <iPhone-UDID>
```

脚本仅在恰好一台已配对真机时自动选择，不会选中 Simulator；自动签名、注册设备、构建 Release、覆盖安装并启动。可用 `MYRSS_DEVELOPMENT_TEAM` 覆盖团队 ID。若提示 Locked，安装可能已成功：解锁手机后直接打开 myrss，或再次运行脚本。若提示不受信任的开发者，在「设置 → 通用 → VPN 与设备管理」选择该 Apple ID 并信任，然后再打开。

## 在手机设置服务与令牌

第一次打开显示连接页；已配置时从工具栏「设置 → 连接」进入。服务地址填 `https://local.xinsuanzhiqing.com/myrss`（不要加 `/api/v1`），将管理员提供的有效 API token 粘贴到「访问令牌」，点「测试连接」，确认「已连接」后点「保存」。回到订阅列表确认分组、订阅和文章可见。

手机 token 仅由 App 存入 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`，不同步到 iCloud），服务 URL 存入 App 的 UserDefaults；它不会自动取得 Mac 私有文件内的 token。不要把 token 作为脚本参数、环境变量或 Git 文件传递。已保存 token 时输入框留空表示保持不变；修改 token 后保存即可。

## 免费 Apple ID 每 7 天续签

Personal Team 的设备描述文件有效期为 7 天，过期后 App 可能打不开；这不是服务器或 API token 失效。将手机连接这台 Mac、解锁，确保 Xcode Apple ID 登录有效，再运行同一个 `install-ios.sh`，或在 Xcode 选同一团队、bundle ID 和手机重新 Run。Xcode 会管理签名与可用描述文件；若仍复用尚未到期的文件，续签后应检查 Xcode 的签名有效期，不要假定每次安装都会把期限延后 7 天。

保持相同团队与 bundle ID，直接覆盖安装，不要先删除手机 App；这样保留服务地址和 Keychain token。若 Xcode 提示账号过期或设备数量限制，先在 Accounts 重新认证并按具体错误处理。脚本会输出实际描述文件的 UTC 到期时间，本次验收记录见 [VALIDATION.md](VALIDATION.md)。Apple 官方说明：[Developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account)。
