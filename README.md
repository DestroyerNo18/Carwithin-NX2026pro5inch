# CarWithin · 小牛 NX 风速 Pro 5 寸投屏

> 基于 [CarWithin](https://github.com/xmz28/CarWithin) 的 iOS 修改版：新增「小牛 NX 风速 Pro 5 寸 WiFi 仪表」输出，把本机 CarPlay 以 800×480 H.264 推送到仪表（TCP 11119）。
>
> 当前版本：**1.5.31（35）**
> 许可证：**AGPL-3.0**（见 `LICENSE`）
> 上游说明：原始 `README.md` / `README.en.md` 保留为 `README.upstream.md` / `README.upstream.en.md`
>
> 注意：`android/` 是上游 CarWithin 的 Android 端源码，**不包含**小牛 NX 输出；本项目的小牛功能仅 iOS。
>
> 本修改版由 **DeepSeek V4.1 Flash** 辅助开发（协议分析整理、代码实现与文档编写）；实车测试、参数取舍与发布由项目维护者完成。

---

## 功能

- 本机 CarPlay 画面 → 小牛 NX 风速 Pro 5 寸仪表，800×480 全屏
- TCP 11119 协议：`05 09/07/08` 控制帧、4096 字节分片、H.264 Annex-B
- H.264 High、无 B 帧、无 AUD、IDR 约 1 秒并重复 SPS/PPS
- 帧率 10–60 FPS、分辨率 800×480 / 720×432 / 640×384、码率 2–6 Mbps 或自动
- CarPlay 源帧率 30/60 FPS
- 静止画面去重；静止时每秒补 IDR
- 逐片发送与 0–100 ms 分片间隔，缓解仪表解码花屏
- 内部刷新（不重连 TCP）、深度刷新、定时自动刷新、大变化后自动刷新
- CarPlay 显示区域（`viewAreas`），默认避让仪表顶部状态栏 48 px
- 断线自动重连；本机 Wi-Fi 地址变化自动重新解析

## 兼容性

| 项 | 要求 |
|---|---|
| iPhone | iOS 16.0 及以上（实车验证 iPhone 16 Pro / iOS 27） |
| 仪表 | 小牛 NX 风速 Pro 5 寸 WiFi 仪表 |
| 热点 | 仪表热点，手机地址通常为 `192.168.1.x`，仪表 `192.168.1.1` |
| 构建 | macOS + Xcode 16.2 + iOS 18.2 SDK（当前工程配置） |

> 仪表无触屏，导航操作仍在 iPhone 上完成。

---

## 快速开始

1. 安装 App（见「签名与安装」）。
2. 仪表通电，手机在系统设置加入仪表热点。
3. 打开 CarWithin → 输出方式选择「小牛 NX 风速 Pro 5 寸」。
4. 启动本机 CarPlay，手机打开导航。
5. 仪表出现 800×480 画面；主卡片会显示连接/投屏状态。

### 1.5.31 默认参数

| 设置 | 默认值 |
|---|---|
| 分辨率 | 800×480 |
| 输出帧率 | 60 FPS |
| 画质 | 极清 |
| 码率 | 6 Mbps |
| CarPlay 源帧率 | 60 FPS |
| 逐片发送 | 开 |
| 逐片发送间隔 | 1 ms |
| 自动刷新画面 | 3 秒 |
| 大变化后刷新画面 | 开 |
| CarPlay 显示区域 | 上 48 px |

升级到 1.5.31 后首次启动会一次性写入以上推荐值；之后修改会正常保存。

---

## 设置说明

| 设置 | 作用 |
|---|---|
| 帧率 | 发送到仪表的输出帧率；源只有 30 FPS 时，>30 不会产生更多新画面 |
| 分辨率 | 800×480 与官方一致；降低可减轻仪表解码压力，但仪表不一定缩放铺满 |
| 画质 | 自动码率下的 bit/px：省流 0.10 / 标准 0.16 / 清晰 0.24 / 超清 0.32 / 极清 0.40 |
| 码率 | 自动或固定 2–6 Mbps；固定后「画质」不再生效 |
| CarPlay 源帧率 | 30/60 FPS；60 FPS 让每帧运动量减半，P 帧更小 |
| 逐片发送 | 每个 4096 字节分片单独 write，缓解仪表大突发写入花屏 |
| 逐片发送间隔 | 0–100 ms；越大越稳，但帧率会下降 |
| 自动刷新画面 | 每 N 秒重建编码器并补新 IDR，不重连 TCP |
| 大变化后刷新画面 | 拖动/大幅重绘结束约 0.3 秒后自动刷新一次 |
| 刷新画面（不重连） | 暂停 1 秒、重建编解码器、请求新关键帧；不重连 |
| 重连仪表（深度刷新） | 额外重连 NIU TCP，约 1.5 秒黑屏，最后手段 |
| CarPlay 显示区域 | 上/下/左/右留黑，避让仪表自带状态栏或浮窗 |

---

## 从源码构建

```bash
python3 Tools/generate_project.py

xcodebuild -project TDSCarKit.xcodeproj \
  -target TDSCarKit -configuration Release -sdk iphoneos18.2 \
  CODE_SIGNING_ALLOWED=NO \
  SYMROOT=/tmp/cw/products OBJROOT=/tmp/cw/obj build
```

打包未签名 IPA：

```bash
cd /tmp/cw/products/Release-iphoneos
xattr -cr TDSCarKit.app
find TDSCarKit.app -name "._*" -delete
mkdir Payload && cp -R TDSCarKit.app Payload/
xattr -cr Payload
zip -qry -X CarWithin-1.5.31-niu-unsigned.ipa Payload
```

首次使用 Xcode 16.2 可能需要：

```bash
sudo xcodebuild -license accept
sudo xcodebuild -runFirstLaunch
xcodebuild -downloadPlatform iOS -buildVersion 18.2
```

---

## MFi 身份文件（必须自己提供）

App 运行 CarPlay 接收端需要 MFi 身份三件套：

```text
certificate.p7b
leaf.cer
private.x963
```

本仓库**不包含**这些文件（它们是私钥/证书，不应公开）。请从你合法持有的 CarWithin 发布包中提取，放到：

```text
App/BundledIdentity/
```

再运行 `Tools/generate_project.py` 打包；或直接注入到已构建 App 的根目录后重签。

`App/BundledIdentity/` 已在 `.gitignore` 中忽略，请不要提交。

---

## 签名与安装

本仓库的 Release IPA 是**未签名**的，且已移除 MFi 身份文件，不能直接安装使用。

### 推荐：Sideloadly + 自己的 Apple ID

1. 删除手机上旧的 CarWithin（换证书覆盖常失败）。
2. Mac/Windows 下载 [Sideloadly](https://sideloadly.io)。
3. 数据线连接 iPhone，信任电脑。
4. 拖入 IPA，输入 Apple ID，Start。
5. 手机：设置 → 通用 → VPN 与设备管理 → 信任；设置 → 隐私与安全性 → 打开「开发者模式」。

免费 Apple ID：7 天有效、最多 3 个 App；付费开发者账号：1 年、无 3 个限制。

### 小白签 / 企业证书

企业证书必须包含本机 UDID；如果签名日志出现：

```text
警告：本机 UDID 未包含在证书！可能无法安装
```

则无论签多少次都会安装失败，需换证书或改用个人 Apple ID。

---

## 常见问题

### 仪表连接失败：`bind 192.168.x.x:0 失败 (49)`

errno 49 = `EADDRNOTAVAIL`，当前 Wi-Fi 地址不可用或不是仪表热点。

- 确认手机连的是仪表热点，地址为 `192.168.1.x`；
- 不要连 `192.168.2.x` 等其它网络；
- 1.3.1 起会重新解析地址并做网段检查。

### CarPlay 一直「正在连接」

- 先确认 Wi-Fi 已连接且地址可用；
- 查看日志 `本机 CarPlay 启动参数`、`CarPlay 连接阶段`；
- 地址失效时 App 会等待 Wi-Fi，而不是带旧地址启动。

### 仪表花屏 / 彩色噪点

按顺序尝试：

1. 点「刷新画面（不重连）」；
2. 开启「大变化后刷新画面」；
3. 开启「逐片发送」，间隔从 1 → 5 → 10 → 20 ms 逐档试；
4. 提高码率/画质，或把 CarPlay 源帧率改为 60；
5. 仍花可试 720×432；
6. 只有「重连仪表」能恢复时，说明仪表需要 TCP 层复位。

### 顶部被仪表状态栏遮挡

设置 → 输出设置 → 小牛 → CarPlay 显示区域 → 上边距 48 px（默认已设）；不够可加到 56/64。

---

## 文档

- [使用说明](docs/使用说明.md)
- [开发记录与版本历史](docs/小牛5寸仪表适配-开发记录与版本历史.md)
- [协议抓包与压测报告](docs/小牛5寸仪表适配-调研报告-20261210.md)
- 上游 CarWithin 文档：`README.upstream.md`

## Release

```text
Release/CarWithin-1.5.31-niu-unsigned-sanitized.ipa
SHA-256: cd8bc5d8ccae077a3e8dceeb6d4192ea4ba02de0ee7f556be07e2969068346f7
```

该包已移除 MFi 身份文件；使用前需自行注入并重签，详见 `Release/README.md`。

## 致谢

- 感谢 **xmz**（GitHub: [xmz28](https://github.com/xmz28)）开源 **CarWithin**。本项目的本机 CarPlay 接收、输出框架、工程结构与大量基础能力都来自该项目；没有原作者的工作，就没有这个修改版。
- 感谢 CarWithin 的所有贡献者与提交 issue / 测试反馈的机友。
- 本修改版（小牛 NX 风速 Pro 5 寸输出）的协议分析整理、代码实现与文档由 **DeepSeek V4.1 Flash** 辅助开发；实车测试、参数取舍、签名与发布由项目维护者完成。

## 许可证

- 本项目基于 CarWithin（AGPL-3.0）修改，遵循 AGPL-3.0；
- 原始版权与第三方声明见 `LICENSE`、`LICENSES/`、`THIRD_PARTY_NOTICES.txt`；
- 协议逆向仅用于设备互操作与个人使用。

## 免责声明

本项目是非官方社区修改版，与 **小牛（NIU）**、**Apple** 及 CarWithin 原作者无隶属、授权或背书关系。向仪表推送自定义 H.264、修改显示区域、长时间投屏可能导致仪表发热、花屏、黑屏、重启或保修受影响；请在合法持有的设备与软件范围内使用，并自行承担全部风险。MFi 身份文件请勿公开传播。

**完整条款（使用即表示同意）：[DISCLAIMER.md](DISCLAIMER.md)**
