# CarWithin · 小牛 NX 风速 Pro 5 寸投屏 1.5.31

- **版本**：1.5.31（35）
- **标签**：`v1.5.31`
- **日期**：2026-12-12
- **Bundle ID**：`com.hanlinzhou.SameDeviceCarPlayPoC`
- **最低 iOS**：16.0

## 本次更新

1.5.31 是实车调参后的推荐默认版本，功能与 1.5.3 相同，主要变化是默认值：

| 设置 | 默认值 |
|---|---|
| 分辨率 | 800×480 |
| 输出帧率 | 60 FPS |
| 画质 | 极清（0.40 bit/px） |
| 码率 | 6 Mbps |
| CarPlay 源帧率 | 60 FPS |
| 逐片发送 | 开 |
| 逐片发送间隔 | 1 ms |
| 自动刷新画面 | 3 秒 |
| 大变化后刷新画面 | 开 |
| CarPlay 显示区域 | 上 48 px |

升级后首次启动会一次性写入上述推荐值；之后修改会正常保存。

## 资产

```text
CarWithin-1.5.31-niu-unsigned-sanitized.ipa
SHA-256: cd8bc5d8ccae077a3e8dceeb6d4192ea4ba02de0ee7f556be07e2969068346f7
```

**重要：该 IPA 已移除 MFi 身份三件套，不能直接完成 CarPlay 认证。**

使用前需：

1. 从你合法持有的 CarWithin 发布包中提取：
   - `certificate.p7b`
   - `leaf.cer`
   - `private.x963`
2. 注入到 `Payload/TDSCarKit.app/` 根目录；
3. 重新压缩并用自己的证书重签。

或者：把三件套放入源码 `App/BundledIdentity/`，按仓库 README 重新构建。

## 安装

- 未签名 IPA；免费 Apple ID（Sideloadly）7 天 / 3 个 App，付费开发者账号 1 年；
- 企业证书必须包含本机 UDID，否则会安装失败；
- 换证书覆盖安装失败时，先卸载旧版；
- iOS 16+ 需在设置中信任开发者并开启「开发者模式」。

## 主要功能

- 本机 CarPlay → 小牛 NX 5 寸仪表，TCP 11119，800×480 H.264
- 帧率 10–60、分辨率 800×480 / 720×432 / 640×384、码率 2–6 Mbps
- CarPlay 源 30/60 FPS
- 逐片发送 + 0–100 ms 间隔
- 内部刷新（不重连）、深度刷新、定时自动刷新、大变化后刷新
- 显示区域 `viewAreas`，默认避让顶部状态栏 48 px

## 文档

- [使用说明](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/使用说明.md)
- [开发记录与版本历史](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/小牛5寸仪表适配-开发记录与版本历史.md)
- [协议抓包与压测报告](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/小牛5寸仪表适配-调研报告-20261210.md)

## 免责声明

本项目为非官方修改版，与 小牛（NIU）、Apple 及 CarWithin 原作者无关联。向仪表推送自定义视频流、修改显示区域、长时间投屏可能导致仪表发热、花屏、黑屏、重启或保修受影响；请在合法持有的设备与软件范围内使用，并自行承担全部风险。MFi 身份文件请勿公开传播。

**完整条款（使用即表示同意）：[DISCLAIMER.md](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/DISCLAIMER.md)**

## 致谢

- 感谢 **xmz**（GitHub: [xmz28](https://github.com/xmz28)）开源 **CarWithin**；
- 感谢 CarWithin 的所有贡献者与测试反馈的机友；
- 本修改版的协议分析整理、代码实现与文档由 **DeepSeek V4.1 Flash** 辅助开发；实车测试、参数取舍、签名与发布由项目维护者完成。
