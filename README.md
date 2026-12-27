# LastScreen 回到刚才

记住每个 App 最后的画面，点一下就回去的越狱插件。版本 0.1.0，包名 `com.zhangyu.lastscreen`，支持 iOS 15.0–17.3.1，rootless + roothide 双包。

> ⚠️ **未做本地编译验证，也未真机测试。** 编译走 GitHub Actions（见下方「编译」）。Actions 报错把日志发回来就能修；装上进安全模式先在 Sileo/Zebra 卸载 LastScreen 再 respring。

## 怎么用

1. 正常用手机就行：你在某个 App 里停留时，它最后的画面会被记下来（默认每 4 秒检查一次，画面没变化不重复存）。
2. 屏幕边有一个半透明悬浮按钮（🕐 图标），可以拖动，松手自动贴边，位置会记住。
3. 点按钮打开「回到刚才」面板：每个 App 一张上次画面的缩略图，带名字和时间（刚刚 / 几分钟前）。
4. **点图**直接跳回那个 App；**长按**删除那一条；右上角「清空」删全部；点面板外空白关闭。

查验证码、地址、订单号时来回切 App，不用再翻半天找刚才看到哪一页。

## 设置

设置 → LastScreen 回到刚才，改完立即生效，不需要注销：

| 设置 | 说明 |
| --- | --- |
| 启用回到刚才 | 总开关，关闭立即停止记录并隐藏按钮 |
| 显示悬浮按钮 | 关掉后只能从设置页打开面板 |
| 打开回到刚才面板 | 从设置页直接打开面板 |
| 记录间隔（秒） | 2–15，默认 4。越短画面越新，越费电 |
| 保留时间（小时） | 1–72，默认 24。到期自动删除 |
| 缩略图打码显示 | 面板里的图打成马赛克，防旁人瞄见 |
| 不记录的 App | Bundle ID 名单，逗号分隔 |
| 清空全部记录 | 立即删掉所有已存画面 |

## 隐私（重要，先看）

- 截图是**缩小后的 JPEG**（宽 360px），只保存在本机 `/var/mobile/Library/LastScreen/`，不上传、不联网。
- **默认不记录**：支付宝、云闪付、1Password、Bitwarden、Google/Microsoft 验证器、钱包、设置、相机。你的**银行 App 请自己把 Bundle ID 加进名单**（不知道 Bundle ID 可以问我怎么查）。
- **微信支付在微信里面，没法单独排除**——在微信里打开付款码时如果正好被记录，画面会存下来。介意的话把微信 `com.tencent.xin` 也加进名单，或把记录间隔调长。
- 锁屏、熄屏时不记录；打开面板时不记录；记录前会先藏起悬浮按钮，按钮不会出现在缩略图里（个别情况可能残留一帧）。
- 借手机给别人前，建议先在设置里关总开关并清空记录。

## 思路 / 实现

- 只注入 SpringBoard（`LastScreen.plist` 的 Filter 只写 `com.apple.springboard`，`%ctor` 里再校验一次 bundle id），不注入任何第三方 App。
- 每秒轮询一次，到了记录间隔才真正截屏：前台 App 用 SpringBoard 的 `_accessibilityFrontMostApplication` 查，锁屏用 `SBLockScreenManager` 查，熄屏用 `SBBacklightController` 查——全是运行时按名字找私有类，查不到就跳过，不写死私有头文件。
- 截屏用私有函数 `_UICreateScreenUIImage()`（运行时动态解析），缩到 360px 宽存 JPEG；和上一张哈希相同就跳过，不重复写盘。
- 悬浮按钮和面板是自建高层级 `UIWindow`；按钮窗口重写 `hitTest:`，除按钮本体外触摸全部穿透，不挡操作。
- 点图跳回 App 用 `LSApplicationWorkspace openApplicationWithBundleID:`。
- 所有私有调用都做了 `respondsToSelector:` 检查并包 `@try/@catch`，SpringBoard 内部变了最多是记录不到，不会把 SpringBoard 搞崩。

## 编译（GitHub Actions）

把本目录内容推到 GitHub 仓库根目录，然后：

1. 打开仓库的 **Actions** 页，选 **Build LastScreen**，点 **Run workflow**（push 到 main/master 或打 `v*` 标签也会自动触发）。
2. 工作流在 macOS runner 上装 roothide/theos，matrix 并行打两个包：
   - `LastScreen-rootless`（无根，`iphoneos-arm64`）
   - `LastScreen-roothide`（隐根，`iphoneos-arm64e`，Dopamine RootHide 用这个）
3. 跑完在该次运行页面的 **Artifacts** 里下载对应 `.deb`。

本地有 Theos 的话也可以自己打：

```sh
make clean package THEOS_PACKAGE_SCHEME=rootless THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
make clean package THEOS_PACKAGE_SCHEME=roothide THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
```

## 安装与真机测试点

Dopamine RootHide 设备装 **roothide** 包（`iphoneos-arm64e`），用 Sileo / Zebra 安装后注销（respring）。

逐项测：

1. 桌面和 App 里，屏幕边悬浮按钮是否出现；拖动它、松手贴边；点图标滑屏是否正常（按钮不该挡操作）。
2. 打开微信停留 10 秒，切到 Safari 停留 10 秒，回桌面点悬浮按钮：面板里应有微信和 Safari 两张上次画面，时间和名字对不对。
3. 点其中一张图，是否跳回对应 App；长按一张，是否删除并震动。
4. 打开支付宝停留 10 秒，再看面板：支付宝**不应该**出现在里面。
5. 设置里关总开关：按钮立即消失；调记录间隔、开打码显示、清空全部，是否立即生效。
6. 锁屏再解锁、熄屏一段时间：不应新增记录，按钮在锁屏上不应出现（如果出现了，截图发我）。

**最关键的反馈**：第 2 步面板里到底有没有图。如果一直是空的，说明截屏函数在你的系统上没拿到画面，把情况告诉我，我换截屏办法。

## 已知限制

- 未本地编译、未真机测试；截屏私有函数在 iOS 16.5 上能不能拿到完整画面，要真机验证。
- 有些 App（银行、视频 DRM、密码页）系统会把截屏变黑或空白，这是系统保护，插件绕不过，缩略图会是黑的。
- 周期截屏会多耗一点电；间隔调到 8–10 秒更省电，画面新旧差别不大。
- 悬浮按钮是常驻的；不喜欢可以在设置里关掉显示，改从设置页打开面板。
- 只记每个 App 的**最后一张**画面，不是历史记录；同一个 App 里翻过的旧页面找不回来。
