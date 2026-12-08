# CarPlayBridge 设计说明

> 版本：2026-12-08，把画面源从「CarWithin 的本机 CarPlay」换成「系统录屏抓手机屏幕」。
> 旧的收流方案代码在 `Legacy/`（不再编译），协议细节见 git 历史。
> 配套：`DucatiMirror/docs/PROTOCOL-DUCATI.md`（mySPIN 投屏协议，真车抓包还原）。

---

## 1. 目标与约束

目标只有一条：**让车机上看到高德的摩托车导航**。

由此推出的硬约束：

| 约束 | 来源 | 结果 |
|---|---|---|
| 高德 CarPlay 端没有摩托车导航 | 各图商都没做（2026-12-08 核实） | CarPlay 路线作废，必须搬"手机 App 的画面" |
| iOS 不允许读取别的 App 的窗口 | 沙盒 | 只能整屏镜像（ReplayKit），做不到"只抓高德" |
| 杜卡迪车机只认 mySPIN 7195 | 车机固件 | 必须保留 mySPIN 投屏层，JPEG 帧 |
| 车机面板 848×304（2.79:1） | ICC_6_5 | 手机画面必须裁剪或加黑边 |
| 录屏期间主 App 会被挂起 | iOS 后台策略 | mySPIN 必须跑在**录屏扩展**里 |

---

## 2. ReplayKit 的几条事实（决定了整个结构）

- **必须用户手动确认**才开始录屏，代码不能偷偷开。所以用 `RPSystemBroadcastPickerView`
  嵌一个系统按钮，`preferredExtension` 指向自己，省得用户在一堆直播平台里找。
- **只单向**：抓到的是画面，没有任何办法把触摸注入回高德。车机侧看到的是一面"镜子"，
  不是可操作的界面。车把按键能到我们手里（mySPIN `clientCustomData` kind=5），但转不进去。
- **音频不碰**：`RPSampleBufferType.audioApp/audioMic` 一律忽略，也不激活 AVAudioSession。
  好处是高德的语音播报照常从手机扬声器或头盔蓝牙出声，不会被我们抢走、也不会互相打断。
- **扩展生命周期**：`broadcastStarted` → 持续 `processSampleBuffer` → `broadcastFinished`。
  扩展在录制期间常驻，这就是把 7195 放进去的根据。
- **扩展内存上限约 50MB**，所以：不建 UIImage、不缓存 CVPixelBuffer、只留一张 848×304 CGImage。

---

## 3. 两进程通信：为什么是 App Group 文件

可选方案与取舍：

| 方案 | 结论 |
|---|---|
| App Group + `UserDefaults` + 共享文件 | **采用**。零依赖、崩溃安全、App 被挂起也能读 |
| 扩展连 `127.0.0.1` 的 app 内 socket | 主 App 挂起后监听器就停，反而更脆 |
| `CFMessagePort` / Mach 端口 | 主 App 挂起无人应答，且要额外私有 entitlement |
| `UIPasteboard` 传配置 | 没有 App Group 时的备选，慢、会污染剪贴板，未实现 |

写侧用 `.atomic` 覆盖（读到的永远是完整 JSON）；日志是追加写，超过 256KB 自动截到最后 200 行。

---

## 4. 抓帧与编码时序

```
processSampleBuffer（ReplayKit 私有串行队列）
  ├─ 距上帧 < 1/maxFPS  → dropped++，直接返回            ← 限流在最前面
  ├─ CIImage(cvPixelBuffer:)
  ├─ 旋转（可选 90°）
  ├─ crop：居中裁到 2.79:1 → 缩放到 848×304 一次成型
  │  fit ：等比缩放 → 合成到黑底画布中央
  └─ CIContext.createCGImage → 存 latestImage，generation++

车机发 framebufferUpdateRequest（MySpinSession 的 frameQ）
  └─ delegate 同步要 JPEG
       ├─ generation 没变 → 返回缓存 Data（不重复编码）
       └─ 变了 → CGImageDestination 编一张 → 缓存 → 返回
```

两个要点：

1. **限流放在最前面**。手机整屏 1179×2556 的 BGRA 约 12MB/帧，60fps 全渲染会把 GPU 和内存
   都吃满；先按 `maxFPS` 丢掉，再渲染。
2. **按代缓存**。车机拉帧频率和抓屏频率不同步，同一张图经常被要两次；用 `generation` 判断，
   相同就复用上一次的 JPEG，编码次数 ≈ 抓屏次数。

---

## 5. 线程模型

| 队列 | 谁在上面 | 注意 |
|---|---|---|
| ReplayKit 私有串行队列 | `processSampleBuffer` | 只做"限流 + 渲染一张小图"，其他活全部下放 |
| `mirror.frames`（MySpinSession 内） | `jpegForFrameOfSize` | 必须**同步**返回 Data；JPEG 编码在这里做 |
| `mirror.callback` | 扩展侧 delegate（状态、日志、按键） | 扩展里没有可靠的 main runloop，所以 `MySpinSession.callbackQueue` 改成可配，不再硬编码主队列 |
| `mirror.status` | 每秒回写 `mirror-status.json` + 落预览 | 与上面共享计数，用 `statLock` 保护 |
| 主 App 主队列 | SwiftUI + 每秒轮询 | 只读共享文件，不参与推流 |

`MySpinSession` 的协议字节流一个字没改，只把 delegate 派发从 `DispatchQueue.main` 换成
`callbackQueue`（主 App 仍传 `.main`，行为不变）。

---

## 6. 比例与旋转

- 手机竖屏 1179×2556 是 0.46:1，车机是 2.79:1。竖屏硬裁只剩中间一条，所以**建议横屏导航**
  （2556×1179 = 2.17:1，裁掉左右各约 11%，视觉损失最小）。
- 「居中裁剪」画面最大；「等比留黑边」完整但只占中间一条。默认裁剪。
- 旋转做成手动三档（不旋转 / 顺时针 / 逆时针 90°）：ReplayKit 给的 buffer 方向在不同机型、
  系统版本上不一致，宁可给个开关，也别让用户对着躺倒的画面无从下手。

---

## 7. 失败模式与排查

| 现象 | 先看哪里 |
|---|---|
| 录屏开始了，车机一直黑屏 | `mirror.log` 里有没有 `dash screen ...`；没有就是 7195 没连上（本地网络权限 / 原厂 App 占着） |
| 有画面但是躺倒的 | 旋转开关切一档 |
| 画面只占中间一条 | 比例切「居中裁剪」，并把手机横过来 |
| 卡成一张图 | 高德被切到后台，或手机锁屏了（锁屏会停止抓屏） |
| 状态栏显示"已停止"但还在录 | 扩展被系统杀了，看 `mirror.log` 末尾 |
| App 里改地址没生效 | 扩展只在 `broadcastStarted` 读一次配置，改完要重开录屏 |

---

## 8. 路线图

- [ ] 真机联调：录屏授权 → 扩展连 7195 → 848×304 实际观感 → 延迟
- [ ] 用 `broadcastFinished` 的 `RPBroadcastError` 细分失败原因，写进状态
- [ ] 抓屏率自适应：车机拉帧慢就降 `maxFPS`，省电省热
- [ ] 可选：顶部裁掉状态栏区域，避免红点/时间被投上车机
- [ ] ~~车机按键映射回高德~~：ReplayKit 无触摸注入通道，除非越狱，不做
