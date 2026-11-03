# Mac 与 iPhone 日常安装

工程：`clients/apple/MyRSS.xcodeproj`，scheme：`MyRSS`。使用完整 Xcode（本次为 27.2），Mac 需 macOS 14+，iPhone 需 iOS 17+。以下命令从仓库根目录运行。

## Mac

已安装版本在 `/Applications/MyRSS.app`，可从 Finder「应用程序」打开或拖入 Dock。更新时先正常退出 myrss，然后运行：

```sh
xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/myrss-release-mac -allowProvisioningUpdates build
ditto /tmp/myrss-release-mac/Build/Products/Release/MyRSS.app /Applications/MyRSS.app
open /Applications/MyRSS.app
```

没有 `/Applications` 写权限时，将复制目标改为 `~/Applications/MyRSS.app`。工程使用当前 Personal Team `M7FNUMRM94` 和 Apple Development 签名；保持同一证书、团队和 Mac bundle ID `app.myrss.client`，不要每次重签为临时身份。另一台 Mac 需在 Xcode「Settings → Accounts」登录自己的 Apple ID，并在「Signing & Capabilities」选择自己的团队。签名证书的私钥由系统管理；首次构建若出现 codesign 授权提示，请由用户本人处理。

Mac 启动会读取现有私有文件，无需重新输入有效 API token，也不读取或迁移旧 Keychain 项。沙盒位置：`~/Library/Containers/app.myrss.client/Data/Library/Application Support/MyRSS/credentials.json`，目录权限 `0700`、文件权限 `0600`。不要将该文件提交到 Git、复制到日志或发到聊天中。服务地址保存在应用偏好，连接设置可用 `⌘,` 打开。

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

第一次打开显示连接页；已配置时从工具栏「设置 → 连接」进入。服务地址填 `https://api.yuweijie101.top`（不要加 `/api/v1`），将管理员提供的有效 API token 粘贴到「访问令牌」，点「测试连接」，确认「已连接」后点「保存」。回到订阅列表确认分组、订阅和文章可见。

手机 token 仅由 App 存入 iOS Keychain（`AfterFirstUnlockThisDeviceOnly`，不同步到 iCloud），服务 URL 存入 App 的 UserDefaults；它不会自动取得 Mac 私有文件内的 token。不要把 token 作为脚本参数、环境变量或 Git 文件传递。已保存 token 时输入框留空表示保持不变；修改 token 后保存即可。

## 免费 Apple ID 每 7 天续签

Personal Team 的设备描述文件有效期为 7 天，过期后 App 可能打不开；这不是服务器或 API token 失效。将手机连接这台 Mac、解锁，确保 Xcode Apple ID 登录有效，再运行同一个 `install-ios.sh`，或在 Xcode 选同一团队、bundle ID 和手机重新 Run。Xcode 会管理签名与可用描述文件；若仍复用尚未到期的文件，续签后应检查 Xcode 的签名有效期，不要假定每次安装都会把期限延后 7 天。

保持相同团队与 bundle ID，直接覆盖安装，不要先删除手机 App；这样保留服务地址和 Keychain token。若 Xcode 提示账号过期或设备数量限制，先在 Accounts 重新认证并按具体错误处理。脚本会输出实际描述文件的 UTC 到期时间，本次验收记录见 [DAILY-VALIDATION.md](DAILY-VALIDATION.md)。Apple 官方说明：[Developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account)。
