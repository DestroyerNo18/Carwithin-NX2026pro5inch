# Release · 1.5.44

## 两个包

### 1. GitHub Release 附件（推荐直接安装）

```text
CarWithin-1.5.44-niu-unsigned.ipa
SHA-256: d5952aa0e1ec835d7acb69a2a56151be9bfc9932f2db08a7b3c574608a6c9345
```

- 版本：1.5.44（40）
- Bundle ID：`com.hanlinzhou.SameDeviceCarPlayPoC`
- **未签名**
- **已内置 MFi 身份三件套**（`certificate.p7b` / `leaf.cer` / `private.x963`，来自 xmz 公开 CarWithin 1.1.1 发布包）
- 可直接用 Sideloadly 或自己的签名服务重签安装，不需要再手动注入身份

### 2. 仓库内 sanitized 包

```text
Release/CarWithin-1.5.44-niu-unsigned-sanitized.ipa
SHA-256: 09a1b4c6605b3a7c2387473d1359f39cc3dd2412027c01714d9c5d2fbbb25309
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

## 签名提示

- 免费 Apple ID（Sideloadly）：7 天有效、最多 3 个 App；
- 付费 Apple 开发者账号：1 年、无 3 个 App 限制；
- 企业证书必须包含本机 UDID，否则会出现「本机 UDID 未包含在证书」并安装失败；
- 换证书覆盖安装失败时，先卸载旧版（设置会重置；Wi-Fi 预设/密码可从 Keychain 恢复，视签名权限）。
