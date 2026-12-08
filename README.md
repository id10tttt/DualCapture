# DualCapture 1.1

一个原生 SwiftUI + AVFoundation 双摄相机初始工程。没有第三方依赖、服务器或网络请求。目标为支持 MultiCam 的 iPhone（例如 iPhone 16 Pro Max）；最低系统 iOS 16.0。请用 iPhone 真机测试，模拟器没有可用的前后摄像头组合。

## Xcode 运行

1. 解压 ZIP，在终端进入 `DualCapture` 目录，执行 `open DualCapture.xcodeproj`（或者双击工程）。
2. 在 Xcode 左侧选择蓝色 DualCapture 工程 → TARGETS → DualCapture → Signing & Capabilities。
3. 选择自己的 Team（个人 Apple Developer 账号也可以），保持 Automatically manage signing 开启。如果 `com.example.dualcapture` 被占用，改成自己的 Bundle Identifier（例如 `com.yourname.dualcapture`）。
4. 用数据线连接 iPhone，信任电脑，必要时在 iPhone 设置 → 隐私与安全性 → 开发者模式中开启 Developer Mode 并重启。
5. 在 Xcode 顶部选中该 iPhone，按 Command + R。第一次启动时授权相机、麦克风；第一次保存时授权添加到相册。

无需 CocoaPods、Swift Package Manager、额外 entitlement 或配置文件。不需要 App Store 上架。

也可以在 Mac 上执行无签名编译检查（此命令不能直接安装到真机）：

```bash
xcodebuild -project DualCapture.xcodeproj -scheme DualCapture \
  -configuration Debug -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

## 原生相机风格界面（1.1）

- 黑色全屏背景、隐藏状态栏、最大化 16:9 竖屏取景区，不裁掉成片中的小窗。
- 顶部：双摄布局菜单、录像时长、固定 HD / 30 规格提示（非可切换选项）。
- 底部：1x / 2x 数字变焦、录像/照片模式（点击或左右滑动切换）、单一快门（录像红色，拍照白色，录制时红色停止方块）。
- 左下角：最近一次拍摄的真实缩略图，点击查看照片或播放视频，并可分享；仅本次运行生成的最近文件，不会读取整个系统相册。
- 右下角：交换前后摄像头主画面。录像期间仍可交换主画面、切换双摄布局及数字变焦。
- 变焦通过合成器裁切主画面实现，预览与输出一致，不代表切换光学镜头。

## 当前实现

- 后置主摄（广角）+ 前置摄像头同时采集（AVCaptureMultiCamSession）。
- 同一个 Core Image 合成器用于实时预览、视频及 JPEG，画面一致。
- 画中画可选 4 个角落；上下分屏；可交换主画面，录像过程中也可切换。
- 竖屏 SDR H.264 MP4，720×1280，目标 30 fps，音频 AAC（麦克风未授权时无声录像）。
- 双摄合成 JPEG 快照（720×1280），不是原生相机的全分辨率照片。
- 保存至系统相册，左下角最近拍摄入口可查看和分享 MP4/JPEG（临时文件）。
- 进入后台时尝试结束并保存正在进行的录像；回到前台重新连接相机。

## 源码

| 文件 | 作用 |
| --- | --- |
| `DualCaptureApp.swift` | SwiftUI 入口 |
| `CameraView.swift` | 预览、录制、拍照和画面布局操作 |
| `CameraController.swift` | 权限、会话、采集、生命周期和相册保存 |
| `FrameCompositor.swift` | Core Image 画中画/分屏合成 |
| `MovieRecorder.swift` | AVAssetWriter 视频和音频写入 |

采集和编码工作在同一串行队列上。以前摄最近一帧匹配后摄时间戳，超过 250ms 则丢弃，不是硬件级同步。预览降为 360×640、最高约 15 fps 以节约处理资源；录像独立合成到 720×1280。若编码器不及时接收数据则丢帧，实际帧率受设备和温度影响。前摄镜像会保留在输出中。

## 真机测试清单

- [ ] 首次启动，授权相机/麦克风，预览可见两路画面。
- [ ] 点击录像 10 秒、讲话，停止后在相册播放，检查画面方向、音频、同步。
- [ ] 切换四个角、上下分屏、主画面互换，检查预览与成片一致。
- [ ] 拍照保存，检查相册 JPEG；拒绝相册权限时检查左下角最近拍摄入口的分享功能。
- [ ] 拒绝麦克风权限，检查无声视频；返回前台检查会话恢复。
- [ ] 1x/2x 变焦，确认主画面裁切、小窗不变，输出与预览一致。
- [ ] 查看最近照片、播放视频及分享，关闭查看页面后确认双摄恢复。
- [ ] 连续录像 5 分钟，观察温度、掉帧、音画同步。

## 当前限制与后续方向

本项目是 MVP，并非苹果原生相机的完整复刻。暂不支持 4K、HDR、杜比视界、横屏、光学镜头切换、手势拖动小窗、独立保存两路视频、全分辨率拍照。未做不同 iPhone 型号的真机兼容性/性能调优。部分设备即使支持 MultiCam 也可能因格式组合或热负载导致会话失败或掉帧。

工程在非 macOS 环境生成；仅能执行 Swift 语法解析及工程文件、归档结构检查，不能在此环境用 iOS SDK 编译、签名或进行真机验证。若出现编译或运行错误，请以 Xcode 输出为准。

参考：Apple [AVMultiCamPiP](https://developer.apple.com/documentation/avfoundation/avmulticampip-capturing-from-multiple-cameras)。代码为独立实现，未复制 Apple 示例源码。
# DualCapture
# DualCapture
