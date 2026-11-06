# iPhone 收尾验收（2026-11-06）

## 构建与安装已验证

- 工作目录 `/Users/cherrywj/Desktop/20-venture/myrss`，分支 `feat/apple-client`，源码提交 `ccd3cc6586a4706e8a4807ef914c13a148062e78`；开始时工作树干净。
- Xcode 工程 MyRSS / Debug / 真机目标构建成功，输出 `/tmp/myrss-iphone-final/Build/Products/Debug-iphoneos/MyRSS.app`；构建日志 `/tmp/myrss-iphone-final-build.log` 为临时本机证据。
- `codesign --verify --deep --strict` 成功。通过 `devicectl device install app` 覆盖安装到已配对的 iPhone-cherry（iPhone 17 / iPhone18,3），未卸载应用、未覆盖凭据。
- 安装后设备查询确认 `app.myrss.yuweijie101.ios`，版本 `0.1.0` / build `1`。iOS 构建 Info.plist 没有 `MyRSSGitCommit` 字段，因此版本号不能单独辨认源码；本次源码关联以干净工作树与上述构建记录为准。
- 未修改实现，没有重复运行协调者已报告通过的 216 项测试；该测试结果不是本次重新执行的结果。

## 交互验收未完成

真机 lockState 返回 `passcodeRequired: true`、`unlockedSinceBoot: true`；安装后启动返回 CoreDeviceError 10002，底层 `FBSOpenApplicationErrorDomain 7 / Locked`，明确说明设备未解锁，不能启动应用。安装成功不代表阅读器已运行或交互通过。

回退设备是真正的 iOS 27.2 Simulator，已启动的 iPhone 18 Pro（iPhone19,2）。Computer Use 的 `cua.getApp` 分别尝试 `com.apple.iphonesimulator`、`/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app`、`Simulator`，均返回 `Invalid app`；当前 Computer Use 无法选择模拟器窗口，故没有采用其他 UI 自动化旁路，也没有用 Mac 窄窗口或离屏快照代替 iPhone。

| 验收项目 | 结果 |
| --- | --- |
| 真机构建、签名验证、覆盖安装、版本查询 | 通过 |
| 真机启动 | 锁屏阻塞 |
| 阅读器顶部细栏 / 大标题随滚动切换 | 未验收 |
| 正文图片实际加载 | 未验收 |
| 切换文章后阅读位置恢复 | 未验收 |
| 退出重开后阅读位置恢复 | 未验收 |

继续验收需要解锁真机并提供可操作的设备界面，或让合规 Computer Use 能选择实际 Simulator 窗口。此次没有读取旧 macOS Keychain、输出 token、修改服务端或更改 API 认证。
