# CarPlayBridge（车机镜子）

把 **手机上的高德地图** 镜像到 **杜卡迪 6.5" TFT 车机**上。

一句话：不碰导航逻辑，只搬画面——系统录屏扩展抓整屏 → 裁成车机的 848×304 → 编码 JPEG →
走已验证的 mySPIN 7195 推给车机。手机上跑什么，车机上就显示什么，**包括高德的摩托车导航**。

> 为什么不用 CarPlay：高德 CarPlay 端只有汽车导航，选不到摩托车（2026-12-08 核实，
> 百度同样没有）。走 CarPlay 就等于放弃避高架、避禁摩、不上高速——那正是骑车最需要的。
> 这个误会源自 2018 年高德 v8.80 的新闻标题「升级 CarPlay 上线摩托车导航功能」：
> 那次 CarPlay 更新的是语音输入、光柱图、黑夜模式等，摩托车导航是**手机端**首批 39 城
> 上线的功能，两件事被转载时混在了一起。

> 与另一个自研高德 SDK 导航版（`DucatiMirror`，可交互、支持车机按键）是**两个独立工程**，
> 互不引用。本项目只做"屏幕转投"，改动小、追新快；那个工程未包含在本仓库内。

---

## 架构：两个进程，各管一段

```
┌──────────────────────── 同一台 iPhone ────────────────────────┐
│                                                              │
│  ① 高德地图 App（前台，横屏导航）                               │
│        │  系统录屏（ReplayKit）                                │
│        ▼                                                     │
│  ② BroadcastExtension（录屏扩展，录制期间常驻）                 │
│       processSampleBuffer → ScreenFrameEncoder               │
│         · 限流 12fps、按需渲染                                │
│         · 居中裁剪 / 等比留黑 → 848×304                       │
│         · CGImage → JPEG（质量 0.62）                         │
│        │                                                     │
│       MySpinSession（mySPIN 7195，车机按需拉帧）                │
│                                                              │
│  ③ CarPlayBridge（主 App）                                    │
│        · 写配置（车机 IP / 比例 / 帧率 / 质量 / 旋转）           │
│        · 录屏按钮（RPSystemBroadcastPickerView）               │
│        · 显示状态 / 预览 / 日志（读 App Group 共享文件）          │
└────────┼─────────────────────────────────────────────────────┘
         ▼  Wi-Fi：手机连车机热点
    杜卡迪 6.5" TFT（848×304）
```

**为什么 mySPIN 跑在扩展里、不在 App 里**：录屏一开始，用户就切到高德去了，主 App 被
系统挂起（suspend），它的 TCP 会停摆——车机上就是一张冻住的图。扩展在录制期间持续存活，
所以把 7195 这条连接放扩展里才稳。代价是扩展内存上限紧（50MB 量级），因此编码路径刻意
做得很瘦：不用 UIImage、不留 CVPixelBuffer 引用、只存一张成品 CGImage。

**两个进程怎么通信**：App Group（`group.com.example.CarPlayBridge`）——
`UserDefaults` 传配置，共享容器里三个文件传状态：

| 文件 | 谁写 | 谁读 | 内容 |
|---|---|---|---|
| `mirror-status.json` | 扩展，每秒 | App，每秒 | 抓帧 / 编码 / 投车机数、帧率、码率、状态文案 |
| `mirror-preview.jpg` | 扩展，画面变了才写 | App | 最新一帧，用于 App 里的预览 |
| `mirror.log` | 扩展，逐条追加 | App | 扩展侧日志，App 轮询后并进日志区 |

---

## 目录

```
CarPlayBridge/
├── CarPlayBridge.xcodeproj
├── CarPlayBridge/                    主 App
│   ├── App.swift
│   ├── Bridge/BridgeController.swift  写配置、轮询状态、测试图案模式
│   ├── Shared/BridgeShared.swift      两进程共用：App Group、配置结构、状态/日志读写（两个 target 都编译）
│   ├── Stream/FrameConverter.swift    旧的 CVPixelBuffer→JPEG 转换器（现只有 FitMode 枚举还在用）
│   ├── FrameSource/TestPatternSource.swift  测试图案，切分故障域
│   ├── MySpin/                        mySPIN 协议（真车逐字节验证过，别动）
│   ├── Network/DashDiscovery.swift    UDP 8158 发现车机
│   ├── Views/RootView.swift           单页 UI
│   ├── Views/BroadcastPickerView.swift 系统录屏按钮封装
│   ├── CarPlayBridge.entitlements     App Group
│   └── Info.plist
├── BroadcastExtension/                录屏扩展
│   ├── SampleHandler.swift            RPBroadcastSampleHandler 入口
│   ├── MirrorPipeline.swift           抓帧限流 + 跑 mySPIN + 回写状态
│   ├── ScreenFrameEncoder.swift       裁剪/缩放 + JPEG（CIImage/ImageIO，无 UIKit）
│   ├── BroadcastExtension.entitlements
│   └── Info.plist
├── Legacy/                            CarWithin 收流那套（不再编译，留档）
└── docs/BRIDGE-DESIGN.md              线程模型、取舍、坑
```

---

## 怎么用

前置：手机已侧载本 App，且**手机能连上车机热点**（车机热点通常要先由原厂 Ducati Connect
经蓝牙唤醒）。车机同一时间只服务一个客户端，所以原厂 App 要先从多任务里划掉。

1. App 里填车机地址（一般 `192.168.10.2`，或点「自动发现」等 UDP 8158 广播）。
2. 选好比例（默认「居中裁剪」）、抓屏帧率、JPEG 质量——**点一次「保存参数」**。
3. 点界面上的录制图标 → 选「车机镜子」→ 开始。状态栏出现红点即表示在抓屏。
4. 切到高德，**把手机横过来**开摩托车导航（横屏下 3D 视角是宽幅，裁掉的最少）。
5. 车机屏上应出现手机画面。App 回到前台能看到状态、预览和日志。

> 第一次用，建议先把手机「设置 → 显示与亮度 → 自动锁定」改成**永不**：镜像期间手机必须
> 亮屏，锁屏会停止抓屏。

---

## 能力边界（重要，先看清楚）

| 能做到 | 做不到 / 有代价 |
|---|---|
| 车机上看到高德的**摩托车导航**、实时路况、车道指引 | **不能操作**：ReplayKit 只单向抓屏，车机触摸和车把按键回传不到高德。路线必须在手机上设好再出发 |
| 高德语音播报正常出声（我们不碰音频会话） | 手机必须保持亮屏、高德保持前台、屏幕常亮，发热和耗电都明显 |
| 车机端按需拉帧，抓屏率可调 | 镜像里会带上手机状态栏、红点、通知横幅——这些都会被投上车机 |
| 测试图案模式可单独验证"JPEG→mySPIN→车机"这一段 | 横屏建议：竖屏画面裁进 2.79:1 的屏幕只剩中间一条 |

如果想**在车机上操作**（缩放、切路线、选途经点），还是得回到 `DucatiMirror` 那条自研路线；
本项目的定位是"看得见、看得清"，不是"能操作"。

---

## 已验证 / 未验证

- ✅ 主 App 与录屏扩展都编译通过：`BUILD SUCCEEDED`（模拟器 + 真机 arm64，Xcode 14.2 / iOS 16.2 SDK，免签名）
- ✅ 产物结构正确：`CarPlayBridge.app/PlugIns/BroadcastExtension.appex`，
  扩展 Info.plist 的 `NSExtensionPointIdentifier = com.apple.broadcast-services-upload`、
  `RPBroadcastProcessMode = RPBroadcastProcessModeSampleBuffer` 均已写入
- ✅ mySPIN 7195 协议层是从 DucatiMirror 原样复制的（真车验证过的字节流，没改协议，只加了可配置的回调队列）
- ⬜ **没上真机**：录屏授权、扩展能否连局域网、扩展常驻内存、848×304 的实际观感，全都待验
- ⬜ 延迟未测：抓屏→编码→车机拉帧，预计 150–300ms

---

## 已知风险（按优先级）

1. **App Group 需要付费开发者账号**。免费账号创建不了 App Group，签名会报
   "Provisioning profile doesn't support the App Groups capability"。真是免费账号的话：
   删掉两个 target 的 `CODE_SIGN_ENTITLEMENTS` 即可编译安装，代价是扩展只能用默认参数
   （`192.168.10.2:7195`、裁剪、12fps），App 里改地址不生效。
2. **扩展里的本地网络权限**。iOS 14+ 连局域网要授权，而扩展弹不出授权框。缓解：先在主 App
   里点「自动发现车机」（触发一次授权）再开始录屏。若扩展里 TCP 仍连不上，备选方案是把
   mySPIN 挪回主 App，用后台音频保活——但那会抢走高德的语音输出，不理想。
3. **扩展内存上限**。编码路径已按"不留大对象"写，但真机上仍需盯 `mirror.log` 有没有
   被系统杀（`broadcastFinished` 提前触发）。
4. **车机热点仍需原厂 App 唤醒**：第三方 App 不能模拟（经典蓝牙/MFi 沙盒隔离）。
5. **7195 被原厂 App 占着**时车机会立刻断开，旧工程的 12 次自动重连会接上，但要先把原厂 App 划掉。

---

## 改哪个文件

| 想改什么 | 改哪里 |
|---|---|
| 裁剪方式、JPEG 编码 | `BroadcastExtension/ScreenFrameEncoder.swift` |
| 抓屏限流、状态回写频率 | `BroadcastExtension/MirrorPipeline.swift` |
| 扩展启动逻辑 | `BroadcastExtension/SampleHandler.swift` |
| 配置项 / 共享状态结构 | `CarPlayBridge/Shared/BridgeShared.swift`（两个 target 都编译） |
| UI、按钮、统计项 | `CarPlayBridge/Views/RootView.swift` |
| 主 App 轮询与状态映射 | `CarPlayBridge/Bridge/BridgeController.swift` |
| mySPIN 协议 | `CarPlayBridge/MySpin/`（**别动**；线格式说明已内联在源码注释里） |

---

## 许可证

[MIT License](LICENSE)。

第三方与合规说明：

- 本仓库**不含任何第三方二进制**：不链接、不分发高德 SDK、CarPlay 组件或 CarWithin 的 IPA。
  运行时画面来自使用者自己手机上已安装的高德地图 App。
- `CarPlayBridge/MySpin/` 的协议实现来自对自有车机的抓包分析，仅用于与该车机通信。
- `Legacy/` 是早期对 CarWithin（xmz28/CarWithin，AGPL-3.0）接收端 WebSocket 帧格式的
  逆向分析代码，**不参与编译**，也不包含该项目的任何源码或二进制产物。
- mySPIN、Ducati、CarPlay、高德地图等名称归各自权利人所有。本项目与上述各方无隶属、
  授权或背书关系，仅供个人研究与自用。
