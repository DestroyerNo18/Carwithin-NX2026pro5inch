# CarWithin · 小牛 NX / NXT 5 寸投屏 1.5.44

- **版本**：1.5.44（40）
- **标签**：`v1.5.44`
- **日期**：2026-12-17
- **Bundle ID**：`com.hanlinzhou.SameDeviceCarPlayPoC`
- **最低 iOS**：16.0

## 社区实测

根据车友群反馈：

- 1.5.44 默认输出参数（800×480 / 60 FPS / 极清 / 6 Mbps / 源 60 FPS / 逐片 1 ms + 自适应分片 / 静止呼吸光影 15 秒）**已经过几十名车友长时间压力测试**；
- **NX 风速 Pro、NX 赛道版、NXT 等 5 寸车型稳定适配**，按默认设置几乎不发生卡屏、花屏、断链；
- **U3 Pro 4.3 寸**也可使用，但受较小仪表/分辨率影响可能略有卡顿；请到「输出设置 → 分辨率」选择 **568×320（4.3 寸 U3 Pro）** 试试，后续继续优化。

> 以上为社区反馈，不同车型、固件、手机与路况可能有差异。

## ⚠️ 必须确认

1. **开启「始终使用位置信息」并到系统设置确认**
   - 设置 → 隐私与安全性 → 定位服务 → CarWithin → **始终**
   - 否则锁屏/切后台容易卡帧、黑屏、断链。定位仅低精度后台保活，不记录、不上传坐标。
2. **屏幕上的“白圈”是静止刷新机制**
   - 来自「呼吸光影」静止动态层，用于让仪表静止画面持续重绘、消除静止区域花屏；
   - 可在「输出设置 → 小牛 → 显示呼吸光圈（白圈）」关闭；也可将「静止黑场间隔」设关闭；
   - 关闭后不保证消除花屏。
3. **U3 Pro 4.3 寸**选 `568×320（4.3 寸 U3 Pro）`；NX/NXT 5 寸保持 `800×480`。
4. 首次启动会弹「使用前必读」，按提示检查定位设置。

## 1.5.44 主要变化（相对 1.5.31）

- 静止动态层：呼吸光影（默认）/ 水波光影 / 暗场 / 黑场，解决等红绿灯时只刷新红绿灯、静止区域花屏；动画模式 GOP 60 秒，避免大 IDR。
- 显示呼吸光圈（白圈）开关。
- 始终使用位置信息默认开启 + 首次启动使用前必读弹窗 + viewDidAppear 定位弹窗修复。
- BMS 悬浮窗合成进 NIU 编码流（手机预览之外，仪表也能看到 BMS 卡片）。
- 链路看门狗：仪表心跳 20 秒超时、发送停滞 4 秒、TCP 发送积压连续 3 秒 >96 KB 自动重连；可关闭「链路卡顿自动重连」。
- 主动延迟 0.1–2.0 秒 + 独立输出帧率。
- 静止黑场间隔 5–30 秒可调；自适应逐片间隔；关键帧间隔 1/2/3/5 秒；极清/6 Mbps。
- 日志导出到用户自选 iPhone 文件夹；Wi-Fi 当前网络选择 + Keychain 预设/密码恢复。
- U3 Pro 4.3 寸 **568×320** 分辨率档位。
- 免责声明、SECURITY、使用说明、开发记录与版本历史更新。

## 资产

### 完整 IPA（Release 附件，含公开 MFi 身份）

```text
CarWithin-1.5.44-niu-unsigned.ipa
SHA-256: d5952aa0e1ec835d7acb69a2a56151be9bfc9932f2db08a7b3c574608a6c9345
```

- 未签名；已内置 `certificate.p7b` / `leaf.cer` / `private.x963`；
- 身份三件套来自 xmz 公开 CarWithin 1.1.1 发布包；如权利人要求可移除；
- 可直接用 Sideloadly 或自己的证书重签。

### Sanitized IPA（仓库内）

```text
Release/CarWithin-1.5.44-niu-unsigned-sanitized.ipa
SHA-256: 09a1b4c6605b3a7c2387473d1359f39cc3dd2412027c01714d9c5d2fbbb25309
```

- 已移除 MFi 身份，使用前需自行注入。

## 安装

- Sideloadly + 免费 Apple ID：7 天有效、最多 3 个 App；付费账号 1 年；
- 企业证书必须包含本机 UDID，否则安装失败；
- 换证书覆盖安装失败先卸载旧版。

## 文档

- [使用说明](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/使用说明.md)
- [开发记录与版本历史](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/小牛5寸仪表适配-开发记录与版本历史.md)
- [协议抓包与压测报告](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/docs/小牛5寸仪表适配-调研报告-20261210.md)
- [DISCLAIMER.md](https://github.com/DestroyerNo18/Carwithin-NX2026pro5inch/blob/main/DISCLAIMER.md)

## 致谢

- 感谢 **xmz**（GitHub: [xmz28](https://github.com/xmz28)）开源 **CarWithin**；
- 感谢 CarWithin 贡献者与测试反馈的机友；
- 本修改版协议分析整理、代码实现与文档由 **DeepSeek V4.1 Flash** 辅助开发；实车测试、参数取舍、签名与发布由项目维护者完成。

## 免责声明

本项目为非官方修改版，与 小牛（NIU）、Apple 及 CarWithin 原作者无关联。向仪表推送自定义视频流、修改显示区域、长时间投屏可能导致仪表发热、花屏、黑屏、重启或保修受影响；请在合法持有的设备与软件范围内使用，并自行承担全部风险。完整条款见 `DISCLAIMER.md`。
