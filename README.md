# LCReturnButton — LiveContainer 返回按钮插件（v1.4）

在 LC 里打开的客 App 顶部，显示一个半透明圆形返回按钮（）。

## 状态

- **完整按钮**：进 App 先显示 52px 半透明圆钮，中间是 ，点一下返回 LC
- **3 秒后**：吸附到屏幕边缘，变成一条 24×64 的小微珠（中间有个小 ），点一下返回 LC
- **再过 5 秒**：彻底隐藏，只留一个 30×96 的边缘热区
- **点热区**：微珠重新出现；**再点微珠**：返回 LC
- **长按（0.35 秒）拖动**：松手吸附到最近边缘，位置会记住，下次进任何客 App 都还是这个位置

## 位置

- 默认初始位置：右侧、屏幕高度约 38% 处（差不多电源键的高度）
- 长按拖动一次之后，位置就固定在你拖的地方，不会再回到中间

## v1.1 改了什么（v1.0 的 bug）

- 点返回后 App 卡死：v1.0 自己建了一个独立 UIWindow，在 iOS 26/27 的 Scene 架构下会抢 keyWindow；而且返回后自己 kill 进程，和 LC 自己的杀进程抢跑。v1.1 照 LCFloatingMenu / LCSwitcher 的做法，不建自己的窗口，直接挂到客 App 自己的 keyWindow 顶层，不抢 keyWindow。
- 返回方法：v1.0 是删掉 `selected`；v1.1 照 LCFloatingMenu 的做法，把 `selected` 写成 `@"ui"`，再调 `LCSharedUtils launchToGuestAppWithClassicMode:0`，由 LC 自己在 FrontBoard 打开完成后杀进程，只留 2.5 秒兜底。
- 有些 App 不显示：v1.0 只在启动后挂一次；v1.1 每 1.5 秒检查一次，keyWindow 变了就重新挂上去置顶；多任务子进程（LiveProcess）里也会显示。

## 安装（LC 3.8.x，经典单任务模式）

1. 下载 `LCReturnButton.dylib`
2. 打开 **LiveContainer → Tweaks（模块）→ 全局根目录 → Import Tweak**，导入这个 dylib
3. 点 Tweaks 页右上角的**签名按钮**，用当前证书重签
4. 重新打开 LC 里的客 App，0.6 秒后按钮出现在屏幕右侧中间偏上

v1.4：**打开** LC 设置里的「Load Tweaks to LiveContainer Itself / 向 LiveContainer 加载模块」。
插件会在 LC 本体里把自己登记到预加载列表，客 App 开「不注入 TweakLoader / 不加载 TweakLoader」
过注入检测时，返回按钮仍然可用。装好后先回 LC 主页停几秒再打开客 App。

## 改参数

改 `LCReturnButton.m` 顶部的三个数，重新编译即可：

- `kAutoHideSeconds = 3.0`：几秒后自动隐藏
- `kButtonAlpha = 0.65`：按钮透明度，越小越透明
- `kHotspotAlpha = 0.02`：隐藏后热区透明度，别设成 0，否则 iOS 不再接收点击

## 编译

macOS + Xcode：

```sh
chmod +x build.sh && ./build.sh
```

产物：`LCReturnButton.dylib`（arm64）

也可以用 GitHub Actions 编译：推送 `v*` 标签或手动触发，产物在 Actions 的 Artifact / Release 里。

## 局限

- 只在经典单任务模式下测试 / 设计，多任务模式下不保证。
- 返回时会结束当前客 App（和 LC 本身切应用的行为一样），未保存的内容先保存好。
- 极少数全屏游戏 / 视频 App 可能会盖住悬浮窗。

## 致谢

返回宿主的流程参考了开源项目 [LCSwitcher](https://github.com/oilycn/LCSwitcher)（MIT License）：先清掉 LC 的启动选择，再调 `LCSharedUtils launchToGuestAppWithClassicMode:`，兜底用 `livecontainer://livecontainer-relaunch`。
