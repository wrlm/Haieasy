# HaiEasy R1 自用 iOS 客户端（`R1Note`）

纯原生、零第三方依赖的 SwiftUI iOS 客户端（`SwiftUI` + `CoreBluetooth` + `Network` + `CryptoKit` + `AVFoundation`），让已停服的 **HaiEasy AI Note / R1 Note** 在 iPhone 上继续独立使用。

---

## 主要特性

1. **严格适配实机协议**：
   - 写特征 `00002bb1-...` 全程采用 `.withoutResponse`；
   - 两段式握手，动态从第 1 步 `SSN` 计算 `productCode`；
   - 默认不自动触发 `UNBIND`，避免误清设备闪存内旧录音（仅在「设置」页提供带二次警告的手动排障开关）。
2. **BLE + Wi-Fi 热点双通道同步（兼容免费 Apple ID）**：
   - **BLE 常规通道**：按 `9000B` 分片 + 字节覆盖位图稳定导出；
   - **Wi-Fi 热点高速传输**：基于系统 `Network.framework`（`NWListener` + `NWProtocolWebSocket`）在本地监听 `TCP 8081`，无需申请 `NEHotspotConfiguration` 付费权限；在「设备」页一键发送 `WIFI_OPEN` 并复制热点密码后，前往 iPhone **「设置」→「无线局域网」** 连上录音卡热点即可高速传输，传完支持一键关闭热点恢复蓝牙。
3. **原生 MP3 下载与播放**：
   - 实机验证 R1 导出流本质就是标准 MP3，`AVAudioPlayer` 原生直播、支持进度拖动与 `1.0x / 1.25x / 1.5x / 2.0x` 倍速；
   - 支持系统 `ShareLink` 分享到微信/隔空投送，并开启 `UIFileSharingEnabled`（可在 iPhone 自带 **「文件」→「我的 iPhone」→「R1Note」→「Recordings」** 中直接访问）。

---

## 编译与安装（无需付费苹果开发者账号）

### 方式 A：在 Mac 上用 Xcode 直接安装（免费个人 Apple ID 即可）
1. 打开 `ios/R1Note.xcodeproj`；
2. 选中 `R1Note` 靶标 → `Signing & Capabilities`：
   - `Team` 选择你自己的个人 Apple ID；
   - 将 `Bundle Identifier`（默认 `com.personal.r1note`）修改为含个人标识的名称（例如 `com.yourname.r1note`）；
3. USB 连接 iPhone，按 `Cmd + R` 运行安装；
4. 首次安装需在 iPhone **设置 → 通用 → VPN 与设备管理** 信任个人证书（iOS 16+ 需开启 **隐私与安全性 → 开发者模式**）。个人免费证书有效期为 7 天，到期重新插线覆盖签名即可，手机内已下载的录音文件不会丢失。

### 方式 B：只有 Windows + iPhone（通过 GitHub Actions 云端打包）
1. Fork 本仓库或在私有仓库开启 Actions；
2. 进入仓库 **Actions** 页面运行 `Build Unsigned iOS IPA`（工作流文件位于 `.github/workflows/build-ipa.yml`）；
3. 下载编译产物并解压得到 `R1Note-unsigned.ipa`；
4. 在 Windows 上用 **Sideloadly** 或 **AltStore**（使用个人免费 Apple ID）自签安装到 iPhone。

---

## 与桌面端 `python/token.json` 互通

如果你已经先用电脑端 `python/r1_gui.py` 或 `r1_cli.py` 接管过录音卡，可以在 App **「设置 → 设备鉴权」** 里填入桌面端 `token.json` 中的 `raw_token`（若原本直接采用默认 `haieasy_local_token_2026` 则无需修改）。
