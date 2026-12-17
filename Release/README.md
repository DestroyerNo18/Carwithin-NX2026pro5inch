# Release · 1.5.441

## 两个包

### 1. GitHub Release 附件（推荐直接安装）

```text
CarWithin-1.5.441-niu-unsigned.ipa
SHA-256: e6c39a26a9a11ecf6ee83ad3f1a7fd89a45ee852df4a16dd868401fb6d002401
```

- 版本：1.5.441（441）
- Bundle ID：`com.hanlinzhou.SameDeviceCarPlayPoC`
- **未签名**
- **已内置 MFi 身份三件套**（`certificate.p7b` / `leaf.cer` / `private.x963`，来自 xmz 公开 CarWithin 1.1.1 发布包）
- 可直接用 Sideloadly 或自己的签名服务重签安装，不需要再手动注入身份

### 2. 仓库内 sanitized 包

```text
Release/CarWithin-1.5.441-niu-unsigned-sanitized.ipa
SHA-256: 8eb10087d3ea1d1d8366ba7bd638c4936d2842deb5df43cea6463ef46d877789
```

- 已移除 MFi 身份，不能直接完成 CarPlay 认证
- 适合自行从合法 CarWithin 发布包注入身份后重签

## 身份文件说明

源码仓库不收录 MFi 身份私钥（`App/BundledIdentity/` 仅保留 `.gitkeep`）。GitHub Release 的完整 IPA 按维护者要求内置 xmz 公开 CarWithin 1.1.1 发布包中已有的 MFi 身份三件套，方便车友直接重签；如权利人要求可移除该附件。

如需自行注入：

1. 解压 sanitized IPA；
2. 把 `certificate.p7b`、`leaf.cer`、`private.x963` 放到 `Payload/TDSCarKit.app/`；
3. 重新压缩为 IPA；
4. 用 Sideloadly / 自己的证书重签安装。

或把三件套放进源码 `App/BundledIdentity/`，重新运行 `python3 Tools/generate_project.py` 构建。

## 兼容性声明

**本 IPA 虽可用于小牛 NX / NXT 赛道版 / U3 Pro，但仅针对「小牛 NX 风速 Pro 5 寸」进行最大程度优化。** 其他车型仅保持协议层兼容，未作针对性适配，体验可能不同。

## 签名提示

- 免费 Apple ID（Sideloadly）：7 天有效、最多 3 个 App；
- 付费 Apple 开发者账号：1 年、无 3 个 App 限制；
- 企业证书必须包含本机 UDID，否则会出现「本机 UDID 未包含在证书」并安装失败；
- 换证书覆盖安装失败时，先卸载旧版（设置会重置；Wi-Fi 预设/密码可从 Keychain 恢复，视签名权限）。
