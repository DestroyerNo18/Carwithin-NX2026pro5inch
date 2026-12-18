# Release · 1.5.473

## 两个包

### 1. GitHub Release 附件（推荐直接安装）

```text
CarWithin-1.5.473-niu-unsigned.ipa
SHA-256: 3eb0f51dc0615964146724bf07ee9bf12a6a1d88305b4d0874c1b3277efc7314
```

- 版本：1.5.473（473）
- Bundle ID：`com.hanlinzhou.SameDeviceCarPlayPoC`
- 未签名；已内置 xmz 公开 CarWithin 1.1.1 发布包的 MFi 身份三件套（`certificate.p7b` / `leaf.cer` / `private.x963`），可直接重签安装

### 2. 仓库内 sanitized 包

```text
Release/CarWithin-1.5.473-niu-unsigned-sanitized.ipa
SHA-256: 855172e4e15755aaed1cce6933ecf0d62033994b1f6bb9f317d54c680adcb26c
```

- 已移除 MFi 身份，不能直接完成 CarPlay 认证；适合自行注入合法身份后重签

## 身份与兼容性声明

- 源码仓库不收录 MFi 身份私钥（`App/BundledIdentity/` 仅保留 `.gitkeep`）；如权利人要求，可移除 Release 附件。
- **本 IPA 虽可用于小牛 NX / NXT 赛道版 / U3 Pro，但仅针对「小牛 NX 风速 Pro 5 寸」进行最大程度优化；其他车型仅保持协议兼容，未做针对性适配。**
- 本版保持原始 1.5.44 其他参数不变，新增「弹跳图案（自定义）」与「大帧动态压缩」（默认 128→60 KB，范围至 256 KB）。高德全屏 3D 地图在复杂路口仍可能偶发短花屏，详见 Release Notes 与 README。
- 历史版本 `v1.5.441`（未修改的原始 1.5.44 内核）仍保留在 Releases。

## 签名提示

- 免费 Apple ID（Sideloadly）：7 天有效、最多 3 个 App；付费开发者账号 1 年；
- 企业证书必须包含本机 UDID，否则会报「本机 UDID 未包含在证书」；
- 换证书覆盖安装失败时先卸载旧版（设置会重置，Wi‑Fi 预设可从 Keychain 恢复）。
