# HaiEasy AI Note / R1 录音卡开源救援仓库（脱离官方服务器完全自救指南）

> **致遇到同样问题的朋友：**
> 由于厂商服务器（`ainote.zt357.com` / `agent.zt357.com`）已关停，官方 App 在进入设备时会因为拿不到云端授权码而彻底“假死”。其实录音卡硬件本体完全正常——**所有蓝牙（BLE）通讯、U 盘切换、远程录音与音频导出协议全部保存在设备固件与本地协议中，完全不需要任何厂商服务器即可继续长期使用！**

本仓库提供完整的 **硬件协议逆向文档**、**Windows / macOS / Linux 桌面图形界面与命令行工具（Python）** 以及 **纯原生自用 iOS App 源码（SwiftUI）**，拿到即可直接救活设备。

---

## ⚠️ 救砖前必读（保护旧录音！）

**在操作任何“解绑”按钮之前，请先花 10 秒看这条警告：**

1. **先做只读探测（`probe`）**：先查清楚设备当前的绑定状态（`isBind`）。如果 `isBind == 0`，**直接用任意本地 Token 绑定即可，完全不需要解绑！**
2. **如果卡里还有未备份的重要旧录音，且设备 `isBind != 0`**：
   - 官方固件在收到强制解绑指令 **`UNBIND (01 05 00 01)`** 后，**可能会出于隐私保护自动清空闪存里的原有录音**！
   - 若旧录音非常重要，请先从你**以前绑定过该卡的旧手机**本地提取原绑定 `token`：
     - **旧安卓手机**（如可访问 App 私有目录）：查找 `SharedPreferences` 中 `BleUtils` 存储的 `'ssn_device112'` 与 `'token'` 键；
     - **旧 iPhone**（若未卸载 App）：连电脑通过 Apple Devices / iTunes 做**加密本地备份**，再用备份查看工具翻找对应 App 沙盒下的 `Library/Preferences/*.plist`；
   - 拿到原 `token` 后直接通过 `--token` 传入即可无损导出旧录音。
3. **如果旧手机已丢、卡已彻底变砖、或确定卡内无重要旧录音**：再使用本仓库的 **解绑接管功能（`takeover --yes-i-understand-unbind` 或 GUI 里的「解绑并接管」）**，一次解除对旧服务器的死锁，重新绑定到你自己的本地 Token！之后卡片就永久归你本地控制了。

> 另外注意：**插 Type-C 数据线出现的 `USB\VID_3654&PID_5155`（串口 COMx）报错 `Firstly, you must execute START command` 是芯片厂产线测试口，并非 App 数据通道**，请勿在串口盲猜，直接用蓝牙（BLE）连接即可！

---

## 支持设备范围

凡是使用同方案（杰理蓝牙协议 `0x1910` 服务 / `0xF360` 厂商广播）的型号理论上均兼容（实机已完整验证 **恒智易 `Haieasy AI Note / R1 Note`**）：
- `Haieasy`（`Haieasy AI Note XXXX`）
- `REC-NOTE` / `Nami AI Note` / `录音笔` / `360-AINOTE` / `Haibot AI` / `BOTSLAB-AINOTE`

---

## 快速上手 A：电脑版桌面端 & 命令行（Windows / macOS / Linux）

### 1. 环境准备（需 Python 3.10+ 与电脑蓝牙）
```bash
cd python
pip install -r requirements.txt
```
*(Windows 用户可直接双击 `python/start_gui.bat`，会自动检查安装 `bleak` 并启动图形界面。)*

### 2. 启动图形界面（推荐新手）
```bash
python python/r1_gui.py
```
界面支持：
- **只读探测**（零写入，先看 `isBind` 与当前 Token 能否通过）；
- **连接设备 / 解绑并接管**（解绑前有弹窗二次警告，接管后自动生成 `python/token.json`）；
- **导出 MP3 录音**（支持 **BLE** 约 `20 KB/s` 与 **Wi-Fi 热点高速传输 TCP `8081`** 双通道；实机验证导出的 `.avo` 本质为标准 **MPEG2 Layer III MP3, 16 kHz, 64 kbps**，自动保存为 `.mp3` 直接可听）；
- **Wi-Fi 热点一键开启/监听/关闭**：自动根据 `productKey` 与 `deviceName` 推算热点 SSID 与密码，一键复制密码、启动本地 WebSocket Server 并在认证后自动切换高速导出与删除；
- **远程开始/结束录音**、**开启/关闭 U 盘模式**（注：U 盘模式开启期间设备无法录音，日常请关闭）、**删除设备文件**。

### 3. 命令行极速操作（适合批量或自动化）
```bash
# 1) 扫描附近设备
python python/r1_cli.py scan

# 2) 安全只读探测（查看 deviceName、isBind 与电量）
python python/r1_cli.py probe

# 3) 若 isBind=0 直接接管；若 isBind!=0 且确定可以清理旧绑定，显式确认解绑接管：
python python/r1_cli.py takeover --yes-i-understand-unbind

# 4) 查看设备上的录音列表
python python/r1_cli.py list

# 5) 导出全部录音到本地 python/downloads/（BLE 常规通道，自动保存为 .mp3）
python python/r1_cli.py download --all

# 6) 使用官方 Wi-Fi 热点高速传输通道导出（先经 BLE 开启热点，再监听 TCP 8081）
python python/r1_cli.py wifi --all --close-wifi

# 7) 若已手动连上设备热点，也可纯 Wi-Fi 模式直接等待设备接入（无需电脑蓝牙）
python python/r1_cli.py wifi --no-ble --all

# 8) 可选：开启 / 关闭 U 盘模式
python python/r1_cli.py usb on
python python/r1_cli.py usb off
```

> 请妥善保管接管后生成的 `python/token.json`！以后在手机或另一台电脑上继续连接时，只需使用里面相同的 `raw_token`，即可多端免解绑直接互通。

---

## 快速上手 B：iPhone 纯原生客户端（[ios/](ios)）

`ios/` 目录内置了一套零第三方依赖的 SwiftUI iOS 客户端（`R1Note`）：
- **无第三方库**：内置纯 Apple `Network.framework`（`NWListener` + `NWProtocolWebSocket`）Wi-Fi 热点高速传输、`AVAudioPlayer` 原生 MP3 直播（支持倍速 `1.0x~2.0x`、拖动进度条、AirDrop/微信分享）、实机实体按键录音同步与时间戳校准，以及 **多引擎语音转写**（支持 Apple 端侧 `SpeechAnalyzer` / `SFSpeechRecognizer`、阿里云百炼 `paraformer-v2` 说话人分离+可点击跳转时间轴、阿里云百炼 `qwen3-asr-flash` 自动无损 MP3 分片，以及任意 OpenAI 兼容 Whisper 端点），并开启了 `UIFileSharingEnabled`（导出的音频与文稿直接在 iPhone 自带「文件」App 内可见）；
- **免费个人 Apple ID 即可自签安装（无需购买 ¥688 开发者账号）**：
  - **有 Mac**：打开 `ios/R1Note.xcodeproj`，在 `Signing & Capabilities` 选自己的个人 Apple ID，改个专属 `Bundle Identifier` 后插上 iPhone 按 `Cmd + R` 运行（个人免费证书每 7 天续签一次，已保存的录音不会丢）；
  - **只有 Windows + iPhone（无 Mac）**：Fork 本仓库后在 GitHub Actions 运行 `.github/workflows/build-ipa.yml`，下载生成的无签名 `R1Note-unsigned.ipa`，在 Windows 上通过 **Sideloadly / AltStore** 用个人 Apple ID 自签装入 iPhone。

---

## 技术文档索引

- 完整蓝牙与 Wi-Fi 协议逆向规范：[docs/PROTOCOL.md](docs/PROTOCOL.md)
- 实机验证记录与三大固件细节纠正：[docs/HARDWARE_VERIFICATION.md](docs/HARDWARE_VERIFICATION.md)
- iOS 客户端编译与自签说明：[ios/README.md](ios/README.md)

---

## 免责声明与开源许可

- 本项目所有文档与代码均以硬件互操作性研究与个人购买设备的自救恢复为目的，基于合法公开客户端分析与个人自有设备实测整理，**不包含任何原厂专有二进制安装包或云端内容**。
- 在确认卡内数据安全前，请务必先使用只读 `probe` 模式；因使用强制解绑或删除指令造成的数据损失需由使用者自行评估与承担。
- 代码以 [MIT License](LICENSE) 开源，欢迎同型号或同方案（`REC-NOTE` / `Nami AI Note` / `360-AINOTE` / `BOTSLAB-AINOTE` 等）用户提交 PR 补充兼容细节！
