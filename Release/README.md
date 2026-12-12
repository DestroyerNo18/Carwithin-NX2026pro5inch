# Release · 1.5.31

## 文件

```text
CarWithin-1.5.31-niu-unsigned-sanitized.ipa
SHA-256: cd8bc5d8ccae077a3e8dceeb6d4192ea4ba02de0ee7f556be07e2969068346f7
```

- 版本：1.5.31（35）
- Bundle ID：`com.hanlinzhou.SameDeviceCarPlayPoC`
- 最低 iOS：16.0
- **未签名**
- **已移除 MFi 身份三件套**（`certificate.p7b` / `leaf.cer` / `private.x963`）

## 为什么移除 MFi 身份

MFi 身份包含私钥/证书，属于敏感材料，不应随公开仓库分发。没有它，App 可以安装和启动，但 CarPlay 接收端无法完成身份认证。

## 如何使用

### 方式 A：从源码构建（推荐）

1. 从你合法持有的 CarWithin 发布包中提取：
   - `certificate.p7b`
   - `leaf.cer`
   - `private.x963`
2. 放到仓库的 `App/BundledIdentity/`；
3. 运行 `python3 Tools/generate_project.py`；
4. 按根目录 README 构建、打包、重签。

### 方式 B：注入现有 IPA

1. 解压 `CarWithin-1.5.31-niu-unsigned-sanitized.ipa`；
2. 把三件套复制到 `Payload/TDSCarKit.app/` 根目录；
3. 重新压缩为 IPA；
4. 用 Sideloadly / 开发者证书重签并安装。

> 身份文件请勿提交到 Git，也不要发给他人。

## 签名提示

- 免费 Apple ID：7 天有效、最多 3 个 App；
- 付费开发者账号：1 年、无 3 个限制；
- 企业证书必须包含本机 UDID，否则会安装失败；
- 换证书覆盖安装失败时，先卸载旧版。
