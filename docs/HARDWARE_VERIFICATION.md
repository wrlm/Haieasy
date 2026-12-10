# HaiEasy R1 实机硬件验证记录（脱敏版）

本文汇总在真实 **HaiEasy AI Note (R1)** 硬件上完成的 BLE 端到端实测结论与踩坑修正，所有设备标识符均已匿名化处理。

---

## 一、核心验证结论对照

| 验证项目 | 实机结论 | 关键注意点 |
|---|---|---|
| USB `VID_3654&PID_5155` 串口 | ❌ 非用户协议 | 对 `~18,400+` 载荷统一拒答 `Firstly, you must execute START command`，属杰理产线 ATE Shell |
| BLE 特征 `2bb1` 写入方式 | ✅ 已打通 | **必须使用 Write Without Response**；带响应写报 `GATT Protocol Error: Write Not Permitted` |
| 广播 `bindState` vs `SSN.isBind` | ⚠️ 存在不一致 | 实测广播 `flags` 报 `0`，但 `SSN` 字节 60 报 `1`，以 `SSN` 为准 |
| `UNBIND (01 05 00 01)` | ✅ 不受鉴权保护 | 无回包且设备会主动断连；**必须重连后**才能读到 `isBind=0`；固件可能在解绑时清空旧录音 |
| Token 接管与本地持久化 | ✅ 完全脱离服务器 | 用固定本地 Token 重绑后 `status=0`，后续所有状态/列表/下载/控制不再联网 |
| `ENABLE_USB (01 0C 00 01)` | ✅ 返回 `usbmsCtl=1` | 开启后插线可用于 U 盘模式，但**会阻塞录音**（开启态下新录音不占空间） |
| 远程录音 → BLE 分片下载 | ✅ 端到端通过 | `9000B` 分片 + 496B 通知帧，约 `20 KB/s`，实测 0 字节缺失 |
| `.avo` 音频真实编码 | ✅ 标准 MP3 | 文件头为 `FF F3 88 84`（MPEG2 Layer III, 16 kHz, 64 kbps, 288B/帧），直接改后缀 `.mp3` 可播 |
| `SYSTEM_SPACE (cmd=6)` 单位 | ⚠️ 单位为 KB | 返回的两个 `uint32_le` 单位是 **KB** 而非字节（64GB 实机格式化总空间约 `58.25 GB`，不能直接按 Byte 解析） |
| `TIME (cmd=4)` 与 `sessionId` 时区 | ⚠️ 本地挂钟秒数 | 固件在 `unix_utc` 基础上叠加 `tz_hours * 3600` 作为 `sessionId`；客户端需按 `gmtime` 或扣除本地时区偏移解析，避免出现 +8h 偏差 |
| 物理按键录音 & `STATUS (cmd=3)` | ✅ 已打通 | 空闲态 `payload[0]=0x01`，录音态 `payload[0]=0x03`；录音期间固件暂停响应 `SYSTEM_SPACE` 和 `SESSION_LIST`，停录时推送 `cmd=23` |
| Wi-Fi 热点高速传输 (`TCP 8081`) | ✅ 实机端到端通过 | 设备先发 `cmder=2 {"token":""}`，主机回发 Token 后**实机回复 `cmder=2 {"Status":1}`**（大写 `S`，非 `cmder=1`），空闲发纯文本 `"client ping"` 心跳 |

---

## 二、实战中极易踩中的 5 个坑

1. **只靠“带响应写入”连接会导致第一步就失败**
   - 不少 BLE 库默认 `response=True`，在 R1 上会直接被拒写；本仓库 Python (`bleak`) 与 iOS (`CoreBluetooth`) 代码均已固定为无应答写（`response=False` / `.withoutResponse`）。
2. **同一连接里连续读 `isBind` 会被旧缓存误导**
   - 发送 `UNBIND (01 05 00 01)` 后若不彻底断开重连，在同一连接内立即回读可能会继续看到 `isBind=1` 或直接断链报错。正确姿势是发送后等待断连、重新扫描建立新连接再读 `SSN`。
3. **开着 U 盘模式录不上音**
   - 实测当 `usbmsCtl=1` 时，`RECORDING_START_FROM_APP` 会返回正常应答，但录制结束后的 `SESSION_LIST` 始终为空且剩余空间不减少；发送 `01 0c 00 00` 关闭 U 盘模式后立即恢复正常。
4. **Wi-Fi 鉴权回包复用 `cmder=2` 且字段首字母大写**
   - 实机连入 `8081` 后先发 `cmder=2 {"token":""}`；主机发完 `{"token":"...","stamp":...}` 后，设备直接回发 `cmder=2 {"Status":1}`（而非 `cmder=1`）。若服务端未区分带 `Status` 的回包而继续回发 `cmder=2`，会陷入死循环刷屏直到断连；同时需单独识别并回复纯文本 `"client ping"` 心跳，避免被误解析为二进制帧。
5. **`sessionId` 时间偏差与物理按键录音期间拉取列表超时**
   - 校时指令 `TIME (cmd=4)` 写入 `(unix_utc, tz_hours)` 后，固件会把 `sessionId` 存为本地挂钟时间戳（`unix_utc + tz_hours * 3600`），解析时直接当 UTC epoch 转本地时间会多加一个时区；
   - 若用户先按录音卡实体键开始录音再打开 App，此时固件会静默忽略 `SESSION_LIST` 与 `SYSTEM_SPACE`。客户端需在握手后先查 `STATUS (cmd=3)`，当 `payload[0] == 0x03` 时显示“录音中”并保留已有缓存列表，监听到 `cmd=23` 停录推送后再自动刷新。

---

## 三、握手包状态码定位表

当你在调试自己设备出现握手失败时，可根据 `cmd=1` 回包的第 1 个载荷字节（`status`）快速定位原因：

| 返回 `status` | 含义 | 排查方向 |
|---|---|---|
| `0` | 鉴权通过 | 握手成功（后续字节携带设备当前时区参数） |
| `1` | Token 校验失败 | 帧格式与 `productCode` 正确，但本地 Token 与设备内部已绑定的 16 字节凭证不匹配 |
| `5` | 参数格式错误 | `productCode` 缺失、长度不对，或 `deviceName` 末 2 位未按小端异或公式正确计算 |
| 无回包 | 包结构错误 | 检查是否使用了 `response=False` 以及第 3 字节固定标志位 `0x01` 是否完整 |
