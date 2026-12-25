# Release · 1.5.476

## 两个包

### 1. GitHub Release 附件（推荐直接安装）

```text
CarWithin-1.5.476-niu-unsigned.ipa
大小：6,221,046 字节
SHA-256: 05f6fc8abc09224430beaefc005b2ff4b65d24fb404c74e1f85d5ff6a99966ea
```

- 版本：1.5.476（476）
- Bundle ID：`com.hanlinzhou.SameDeviceCarPlayPoC`
- 未签名；已内置 **xmz 公开 CarWithin 1.1.1 发布包的 MFi 身份三件套**（`certificate.p7b` / `leaf.cer` / `private.x963`），与 `v1.5.473` 完整包身份一致，可直接重签安装
- 启动日志标记：`1.5.476 修订版 4（基于 1.5.475 核心，已移除云组网网络维护/等待代码）…`

### 2. 仓库内 sanitized 包

```text
Release/CarWithin-1.5.476-niu-unsigned-sanitized.ipa
大小：6,219,637 字节
SHA-256: eb6b9f171337fb9d31b9d72ce68e9dcb8b227ab320ca2a4f37593850f7f5cf81
```

- 已移除 MFi 身份，不能直接完成 CarPlay 认证；适合自行注入合法身份后重签

## 稳定性与已知场景

- 经几十名车友长途稳定测试：**1.5.476 与 1.5.475 一样稳定**；连续长途骑行 24 小时未出现软件卡死等情况。
- **高德地图导航经过周边有复杂建筑群、城市高架桥下方时**：GPS 信号弱、可能反复触发定位请求，花屏现象会加剧（可能与系统/渲染干扰有关，尚待进一步定位）；离开后恢复，不属于软件卡死或持续断链。
- 其余场景均可轻松应对。
- 本版已彻底移除 V11X 云组网网络维护/等待/快照代码，不包含之前会干扰渲染运行的网络优化部分。

## 身份与兼容性声明

- 源码仓库不收录 MFi 身份私钥（`App/BundledIdentity/` 仅保留 `.gitkeep`）；如权利人要求，可移除 Release 附件。
- **本 IPA 虽可用于小牛 NX / NXT 赛道版 / U3 Pro，但仅针对「小牛 NX 风速 Pro 5 寸」进行最大程度优化；其他车型仅保持协议兼容，未做针对性适配。**
- 高德地图弱 GPS 复杂建筑/高架场景仍可能花屏加剧，其余场景可轻松应对；详见 Release Notes 与 README。
- 历史版本 `v1.5.473`、`v1.5.441`、`v1.5.44`、`v1.5.31` 仍保留在 Releases。

## 签名提示

- 免费 Apple ID（Sideloadly）：7 天有效、最多 3 个 App；付费开发者账号 1 年；
- 企业证书必须包含本机 UDID，否则会报「本机 UDID 未包含在证书」；
- 换证书覆盖安装失败时先卸载旧版（设置会重置，Wi-Fi 预设可从 Keychain 恢复）。
