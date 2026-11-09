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

## 解锁后续验与用户接管（2026-11-06）

本轮从干净的 `6b724d0335a7d90df4d42f403f497c148a487090` 文档提交继续；运行源码仍为上述 `ccd3cc6`，未重复构建、安装或执行已通过的广泛测试。真机 `app.myrss.yuweijie101.ios` 启动成功，原锁屏启动阻塞解除。

Computer Use 成功选中系统 iPhone Mirroring（`com.apple.ScreenContinuity`）；初始要求手机锁屏，用户锁屏后点击 Connect 成功连接真实 iPhone 17。镜像显示真实订阅、文章列表和《The Iron(wood) Throne: Google's TPU Stakes Its Claim on Inference》中文正文，未读取或修改凭据。

- 已观察：正文中向上滚动后出现顶部紧凑栏（标题缩略为 `Th...`、返回及操作按钮）；点击状态栏回到顶部，稳定后显示完整大标题、作者和正文内操作行，顶部仅保留返回按钮。两状态证据分别为 [compact-toolbar.png](screenshots/iphone-final/compact-toolbar.png)、[large-title.png](screenshots/iphone-final/large-title.png)，均为 Computer Use 获取的真实 iPhone 镜像窗口截图。
- 图片：列表缩略图可见，但未完成正文图片加载验证，不据此判正文图片通过。
- 阅读位置：首次打开文章位于正文中段，但没有受控的切换文章或退出重开对照，因此两个恢复项目均未验收。
- 镜像期间一次 scroll 调用返回进程不可用错误；重新打开镜像成功，最后显示上述文章开头，正文延伸至 TPUv7 / B200 / B300 段落；此时镜像中标题靠近状态栏，未完成稳定性复核，不宣称所有滚动布局均已通过。

协调者转达用户愿意手动验收后，立即停止所有 iPhone / Mirroring 点击、滚动、重启操作，将设备交还用户。尚待用户反馈：正文图片、文章 A→B→A 的位置恢复、退出重开恢复，以及顶部切换手感与布局确认；这些项目不可标为通过。未修改实现或服务器。
