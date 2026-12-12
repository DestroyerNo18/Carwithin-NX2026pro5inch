# Security

## 不要提交的材料

- MFi 身份三件套：`certificate.p7b`、`leaf.cer`、`private.x963`
- 任何 `*.p12`、`*.p8`、`*.mobileprovision`、`*.provisionprofile`
- Apple ID、开发者账号密码、双重认证码
- 设备 UDID、仪表热点密码、完整抓包/日志（可能含个人信息）
- `carplay-5-wifi.json` 之类的会话导出文件

仓库的 `.gitignore` 已忽略上述大部分文件；`App/BundledIdentity/` 只保留 `.gitkeep`。

## 发布 IPA 说明

`Release/` 中的 IPA 已移除 MFi 身份文件，不能直接用于 CarPlay。请从你合法持有的 CarWithin 发布包中提取身份文件，自行注入并重签，不要将身份文件上传到公开仓库。

## 报告问题

如果发现敏感信息被误提交，请立即删除对应 Release/历史记录，并更换相关证书或密码。
