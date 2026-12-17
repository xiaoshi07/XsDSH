# XsDSH

**XsDSH** 是 DeepSeek Harness（DSH）移动客户端的 **iOS 16+** 构建版本：引擎跑在 iPhone 本机（NodeMobile + 内置运行时），原生 Flutter 界面，也可以连接电脑 / 服务器上的 DSH 主机。产物为**未签名 IPA**，面向 **TrollStore（巨魔）** 与各类自签工具。

> 非 DeepSeek 官方产物。XsDSH 基于开源项目 [ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go)（AGPL-3.0）改造，并参考了 [imsai-sh/fish-pocket](https://github.com/imsai-sh/fish-pocket) 的 iOS 嵌入引擎设计。原项目版权归其作者所有。

---

## 与上游 dsh-Go 的差异

| 项目 | 上游 dsh-Go | XsDSH |
|---|---|---|
| App 显示名 | DSH Go | **XsDSH** |
| Bundle ID | `io.github.ccch1mneyyy.dshgo` | **`com.xspro.xsdsh`** |
| App Group / Keychain 组 | `group.io.github.ccch1mneyyy.dshgo` | **`group.com.xspro.xsdsh`** |
| 最低系统 | iOS 15.0 | **iOS 16.0** |
| App 图标 / 启动图标 | 上游图标 | **XsDSH 图标（4 套配色）** |
| 界面文案 | “DSH Go” | **“XsDSH”**（中 / 英） |
| 版本号 | 2.0.0+1 | **1.0.0+1**（后续可自行调整） |
| 构建流水线 | 上游完整的 CI 矩阵 | **精简 iOS 未签名 IPA 流水线 `.github/workflows/ios-ipa.yml`** |
| 保留目录 | Android / 鸿蒙 / 官网 / 市场 / 文档等 | 仅保留 iOS 构建与运行所需源码（`app/`、`packages/`、`runtime/`、`tooling/`） |

功能与上游一致：本机引擎对话、工具调用、审批、远程主机（SSH / DSH Remote）、内置网页版切换、手机操控（CoreDevice / 浏览器 / 系统工具）、小组件 / 实时活动、Siri 快捷指令等。

---

## 安装（TrollStore / 巨魔）

1. 打开本仓库的 **Actions → Build XsDSH IPA**，等待构建完成，在该次运行底部下载 `XsDSH-unsigned-ipa` 产物（`XsDSH-unsigned.ipa`）。
   也可以在 **Releases** 中下载带标签的构建（推送 `v*` 标签时自动发布）。
2. 把 IPA 传到 iPhone（AirDrop / 文件 App / 局域网），用 **TrollStore** 打开并选择 *Install*。
   - TrollStore 会对 IPA 做伪签名（ldid）并安装，无需 Apple 开发者证书。
   - 若用其他自签工具（AltStore、Sideloadly、GBox 等），用你自己的证书重签未签名 IPA 即可。
3. 首次启动后，在 App 内填写 DeepSeek API Key 或登录，即可使用本机引擎；也可在“远程主机”中添加已安装 DSH 的电脑 / 服务器。

> 未签名 IPA 内包含 `NodeMobile.framework`、`DshNodeHost.framework`、`DshGuest*.framework` 等 App 内动态库，TrollStore 安装时会一并完成伪签名。首次启动需要解压约 160 MB 的本机引擎运行时，请保持前台等待几秒。

---

## 自行构建（GitHub Actions）

仓库内置工作流 [`.github/workflows/ios-ipa.yml`](.github/workflows/ios-ipa.yml)，在 GitHub 托管的 **macOS 26（Xcode 26.6 / arm64）** runner 上完成：

1. 准备本机引擎（`tooling/ios/prepare-engine.sh`：下载 NodeMobile、npm 组合 `@deepseek-ai/dsh` 运行时、生成 `runtime.zip`）
2. 安装 Flutter 3.47.7，执行 `l10n_merge.py`、`flutter pub get`、`flutter gen-l10n`
3. 编译 iSH 客体框架、Rust 原生库（PhoneSelfRunner）、Node 宿主框架
4. `xcodebuild archive`（`CODE_SIGNING_ALLOWED=NO`）并打包为 `XsDSH-unsigned.ipa`
5. 上传 artifact；推送 `v*` 标签时自动创建 Release 并附带 IPA

触发方式：推送 `main` 分支、推送 `v*` 标签，或在 Actions 页面手动 `workflow_dispatch`。

> 首次构建因需编译 iSH 与 Rust 依赖，约需 20–40 分钟；之后有缓存会明显加快。

---

## 目录结构（iOS 构建相关）

```
app/                      Flutter 应用（lib/、assets/、ios/、pubspec.*）
  ios/Runner.xcodeproj/   Xcode 工程（最低 iOS 16.0，Bundle ID com.xspro.xsdsh）
  ios/Runner/             App 图标、Info.plist、entitlements、原生 Swift 通道
packages/                 Dart 内部包（dsh_client / dsh_remote / dsh_tavern 等）
runtime/                  本机引擎与桥接（ohos 合成层、ios 宿主、Node 运行时）
tooling/ios/              iOS 构建脚本（prepare-engine / build-engine-native / check-archive 等）
.github/workflows/        ios-ipa.yml（XsDSH 未签名 IPA 流水线）
LICENSE                   AGPL-3.0（继承自上游 dsh-Go）
```

---

## 已知说明

- 应用内“关于 / GitHub 仓库 / 社区”等链接仍指向**上游 DSH Go** 仓库与社区（未改动上游 `updateRepo` 常量），属预期行为。
- XsDSH 不是官方版本，也没有应用内购买 / 官方云服务；模型调用直接使用你自己的 API Key 或 DeepSeek 账号。
- iOS 上应用无法自更新；更新 XsDSH 时重新下载新的未签名 IPA，用 TrollStore 覆盖安装即可（数据保留在同 Bundle ID 容器内）。

## 许可

本项目遵循 **AGPL-3.0**（见 [LICENSE](LICENSE)），继承自上游 `ccch1mneyyy/dsh-Go`。再分发或修改后公开提供服务时，请遵守 AGPL-3.0 的源码开放要求，并保留上游版权与许可声明。

## 更新说明（2026-12-17）

- v1.0.14：新增 `com.apple.private.security.container-required = false`，与既有 `no-sandbox` 等 entitlements 一起签名；配合 v1.0.13 的 `sudo-setup` 一键 root，适用于 RootHide + TrollStore 设备。

<!-- iOS CI build retry 2026-12-17 21:30 -->
