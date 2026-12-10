# HaiEasy AI Note / R1 Note 硬件通信协议全解

本文档基于对官方 Android 客户端的反编译分析与真实 R1 硬件的 BLE 实机抓包/响应验证整理而成，面向所有因厂商服务器关停而无法正常使用设备的用户与开发者。

> ⚠️ **安全原则**：在确认卡内确实没有需要保留的旧录音之前，**切勿盲目发送 `UNBIND (01 05 00 01)`、`FILE_CLEAR (01 68 00)` 或 `FACTORY_RESET (01 66 00)`**。

---

## 1. 为什么 USB 数据线连电脑只出串口，且卡在 `START`？

插上全功能 Type-C 数据线后，Windows/Linux 会识别出一个厂商为 `Jieli Technology`（杰理科技）的复合设备：

- `VID_3654&PID_5155`（Configuration Descriptor `0x4B` 字节），仅暴露 **1 组 CDC ACM 串口接口**（Control EP `0x86`，Data Bulk OUT `0x02` / IN `0x82`），默认**不暴露 USB Mass Storage（U 盘）**；
- 该串口是一个运行在 64 字节固定接收缓冲区上的文本解析器（要求长度 `< 64` 字节且在 `\0` 前带 `\r`），对所有命令统一回复：`...,ERROR,Firstly, you must execute START command`；
- 对官方 Android 客户端全包分析已确认：**官方 App 不包含任何 USB 主机权限，也没有任何串口 `START` 协议**。该串口是芯片固件内置的工厂产线/ATE 测试接口，**不是用户数据通道**。

---

## 2. BLE 广播识别与 GATT 服务定义

### 2.1 蓝牙广播匹配条件
- **设备名称允许前缀**：
  - `Haieasy`（例如 `Haieasy AI Note XXXX`，末尾为序列号后 4 位）
  - 同方案/OEM 兼容前缀：`REC-NOTE`、`Nami AI Note`、`录音笔`、`360-AINOTE`、`Haibot AI`、`BOTSLAB-AINOTE`
- **V2 广播 Manufacturer Specific Data**（Company ID `0xF360` / 字节 `60 F3`，总长通常 `>= 26~30` 字节）：
  - `byte[0..1]`：`60 F3`（厂商 ID，BLE 广播小端序）
  - `byte[2]`：`flags` 标志字节（`flags & 0x07` 为广播携带的绑定状态、`& 0x08` 支持 OTA、`& 0x10` 支持加密、`& 0x20` `deviceSecret` 类型）
  - 随后 12 字节：UTF-8 `productKey`（国内版常见 `c198b09eb259`，海外版 `b69bc59a4655`）
  - 随后 6 字节：设备 MAC 地址（小端/反序存储）
  - 随后 1 字节：`protocolVersionV2`（例如 `0x01`）
  - 随后 2 字节：`projectCode2`

> **实机差异注意**：实机测试中发现广播 `flags & 0x07` 报 `0`（未绑定），而实际 `SSN` 字节 60 的 `isBind` 却为 `1`（已绑定）。**必须以握手 Step 1 返回的 `SSN.isBind` 为准。**

### 2.2 GATT Service & Characteristics
- **Service UUID**：`00001910-0000-1000-8000-00805f9b34fb`
- **Write Characteristic**：`00002bb1-0000-1000-8000-00805f9b34fb`
  - **硬件强制要求：必须使用 Write Without Response（`response=False`）！** 带响应写入会被设备协议栈直接以 `Write Not Permitted` 拒绝。
- **Notify Characteristic**：`00002bb0-0000-1000-8000-00805f9b34fb`

---

## 3. 数据帧结构与指令全表

### 3.1 字节序与总帧头
- 协议中所有多字节整数均为 **Little-Endian（小端序）**；
- 常规 BLE 业务包**无额外外层加密，也无 CRC 校验**（CRC 仅用于固件 OTA 传输）；
- **通道字节（首字节）**：
  - `0x01`：控制命令 / 响应 / 状态通知
    ```text
    [0x01] [cmd_id: uint16_le (2 bytes)] [payload ...]
    ```
  - `0x02`：录音音频数据切片（下载文件时设备下发）
    ```text
    [0x02] [sessionId: int32_le (4B)] [fileOffset: int32_le (4B)] [payloadLen: uint16_le (2B)] [audioPayload ...]
    ```

### 3.2 `CommandType` 指令一览

| 指令名 | 十进制 | 十六进制 (`uint16_le`) | 说明 |
|---|---:|---|---|
| `HANDSHAKE` | `1` | `01 00` | 两段式握手（读 SSN / Token 鉴权） |
| `SSN` | `2` | `02 00` | 返回序列号、固件版本与实际 `isBind` |
| `STATUS` | `3` | `03 00` | 查询设备状态（9 字节状态块：`payload[0]=0x01` 空闲，`0x03` 录音中） |
| `TIME` | `4` | `04 00` | 同步时间：`uint32_le unix_utc` + `int8 tz_hours`（固件内部加时区生成本地挂钟 `sessionId`） |
| `UNBIND` | `5` | `05 00` | 强制解绑（载荷 `0x01`，慎用） |
| `SYSTEM_SPACE` | `6` | `06 00` | 查询磁盘容量：`uint32_le total_kb` + `uint32_le free_kb` + `uint32_le reserved`（**实机单位为 KB**，64GB 设备约 `58.25 GB`） |
| `RESET_PASSWORD` | `7` | `07 00` | 重置密码 |
| `GENERAL_SETTINGS` | `8` | `08 00` | 通用设置读写 |
| `BATTERY` | `9` | `09 00` | 电量查询（回包 `[0x00][percent]`） |
| `WIFI_OPEN` | `10` | `0A 00` | 开启设备端 Wi-Fi 热点 |
| `SCENE_CHANGE_NOTICE` | `11` | `0B 00` | 硬件按键/场景切换上报 |
| `ENABLE_USB` | `12` | `0C 00` | 切换 U 盘模式（`0x01`=开启 / `0x00`=关闭） |
| `READ_INFORMATION` | `13` | `0D 00` | 读取常规设备信息（80 字节） |
| `WIFI_ROUTER_CONFIG` | `14` | `0E 00` | Wi-Fi 路由配置 |
| `WIFI_ROUTER_QUERY` | `15` | `0F 00` | Wi-Fi 路由查询 |
| `RECORDING_START_FROM_APP` | `20` | `14 00` | App 发起录音（实机发 `01 14 00` 即可触发 `cmd=24` 响应） |
| `RECORDING_PAUSE` | `21` | `15 00` | 暂停录音 |
| `RECORDING_RESUME` | `22` | `16 00` | 恢复录音 |
| `RECORDING_END` | `23` | `17 00` | 停止录音（回包内含会话时间戳与文件字节数） |
| `RECORDING_START_FROM_DEVICE` | `24` | `18 00` | 录音启动确认/设备侧按键开始录音上报 |
| `SESSION_LIST` | `26` | `1A 00` | 读取录音文件列表 |
| `FILE_HEADER` | `28` | `1C 00` | 按偏移请求 BLE 音频分片传输 |
| `SEND_STOP_TRANSFORM_FILE` | `29` | `1D 00` | 停止文件传输 / 结束标志 |
| `SEND_FILE_DELETE_OR_RECEIVE_STOP_REC` | `30` | `1E 00` | 发送 `int32_le sessionId` 删除指定录音 / 设备停录事件 |
| `RECEIVE_FILE_DELETE` | `31` | `1F 00` | 删除文件结果回调（`int32_le sessionId` + `int16_le status`） |
| `RECORDING_LIGHT_1/2/MARK` | `33/34/35` | `21/22/23 00` | 指示灯与打点标记 |
| `OTA_NOTIFICATION/COMPLETE/REQUEST` | `50/51/52` | `32/33/34 00` | OTA 固件升级控制 |
| `TRACKING_DATA` | `61` | `3D 00` | 埋点/追踪 |
| `FACTORY_RESET` | `102` | `66 00` | 恢复出厂设置（高危） |
| `PRIVACY_SETTINGS` | `103` | `67 00` | 隐私设置 |
| `FILE_CLEAR` | `104` | `68 00` | 清空全部录音文件（高危） |
| `HEARTBEAT` | `110` | `6E 00` | 心跳保活 |

---

## 4. 核心交互协议详情

### 4.1 两段式握手与 `productCode` / `token` 算法

1. **Step 1 — 读取 `SSN`（无需 Token）**
   - 发送：`01 01 00 02 01 00`
   - 设备回复 `cmd = 2`（61 字节载荷，含 3 字节头共 64 字节）：
     - `payload[0..55]`：`SSN` ASCII 字符串（V2 下以 `'+'` 分隔为 `deviceName+deviceSecret`）
     - `payload[56]`：`version_flag` 单字节字符（如 `'V'`）
     - `payload[57..59]`：固件版本（如 `1.0.1`）
     - `payload[60]`：`isBind`（`0` = 未绑定，非 `0` = 已绑定）

2. **Step 2 — Token 鉴权**
   - 发送：`01 01 00 02 01 01` + `token (16B)` + `productCode (2B)` + `04` + `"note" (6E 6F 74 65)`
   - **`token` 计算规则**：
     - V2 设备（或 `len(raw_token) > 16`）：取 `md5(raw_token.utf8).hexdigest().lower()[8:24]`（16 个十六进制 ASCII 字符）；
     - 非 V2 且 `len <= 16`：右侧补 `'0'` 至 16 位。
   - **`productCode` 计算规则**（`companyCode = "59"`，取 `deviceName` 末 2 位字符）：
     ```python
     def map_to_char(b: int) -> str:
         v = (b & 0xFF) % 62
         if v < 10: return chr(48 + v)
         if v < 36: return chr(65 + v - 10)
         return chr(97 + v - 36)

     def calc_product_code(device_name: str, company_code: str = "59") -> str:
         sn2 = device_name[-2:]
         b0 = (ord(sn2[1]) ^ ord(company_code[0])) & 0xFF
         b1 = (ord(sn2[0]) ^ ord(company_code[1])) & 0xFF
         val = ((b0 * 17 + b1 * 7) % 0xFFFF) & 0xFFFF
         return map_to_char((val >> 8) & 0xFF) + map_to_char(val & 0xFF)
     ```
     例如：`deviceName = "86ANAIL16212000012"`，取 `"12"` 计算即可得到对应 2 位 `productCode`。
   - 设备回复 `cmd = 1`：
     - 实机常见 4 字节载荷：`status (1B)` + `timezone (int16_le)` + `trailing (1B)`（`status == 0` 成功；`status == 1` 为 Token 校验失败；`status == 5` 为 `productCode`/参数格式错误）。
     - 若 `status != 0`，固件会**静默忽略后续所有业务指令**（`STATUS`/`SESSION_LIST`/`ENABLE_USB`/`WIFI_OPEN` 均无回包）。

### 4.2 强制解绑 `UNBIND`（慎用）
- 发送：`01 05 00 01`
- 实机行为：
  1. 该指令**不受鉴权保护**，在 `status == 1` 时也可被设备受理；
  2. 发送后**无回包**，设备会**主动断开 BLE 连接**；
  3. **必须断开后重新连接**，再次读取 `SSN` 时 `isBind` 才会刷新为 `0`；
  4. **重要风险提醒**：部分录音笔固件会在强制解绑时出于隐私安全清理闪存内的旧录音数据。若卡内有未导出的重要录音，请优先从曾绑定过该设备的旧手机本地缓存中提取原 `token`（安卓版位于 `BleUtils` 写入 `SharedPreferences` 的 `'ssn_device112'` 与 `'token'` 键；iPhone 可在电脑上做加密本地备份后查看 `Library/Preferences/*.plist`），万不得已再执行 `UNBIND`。

### 4.3 `SESSION_LIST` 文件列表与 `FILE_HEADER` 下载
- **请求列表**：`01 1A 00` + `int32_le(start)` + `int32_le(single)` + `00`（通常传 `start=0, single=0`）。
- **列表回包**（`cmd = 26`）：
  `int32_le(uid)` + `uint16_le(totals)` + `uint16_le(start)` + `N × FileInfo(int32_le sessionId, uint32_le fileSize, uint16_le attr)`（每条 10 字节，单包最多 7 条；`totals > 7` 时需继续接收后续包或按累计条数翻页）。
  - **实机时间戳规则**：发送 `TIME (cmd=4)` 传入 `(unix_utc, tz_hours)` 后，固件会将 `tz_hours * 3600` 叠加到内部时钟中，导致 `sessionId` 实际为**本地挂钟秒数（`unix_utc + tz_hours * 3600`）**；客户端还原日期时应按 UTC/GMT 解析（或减去本地时区偏移），否则显示时间会偏移一个时区（例如东八区偏晚 8 小时）。
  - **物理按键录音期间行为**：通过 `STATUS (cmd=3)` 可在连接时即时识别设备是否正在录音（空闲返回 `01 00 00 00 00 00 00 00 00`，录音中返回 `03 10 00 00 00 00 01 00 00`）；录音进行时固件仍响应 `BATTERY (cmd=9)`，但会暂停响应 `SYSTEM_SPACE (cmd=6)` 与 `SESSION_LIST (cmd=26)`，待物理按键或 App 结束录音后主动推送 `cmd=23`（`RECORDING_END`），此时即可刷新容量与最新文件列表。
- **分片下载请求**：
  `01 1C 00` + `int32_le(sessionId)` + `int32_le(startOffset)` + `int32_le(endOffset)` + `00`（每次通常拉取 `9000` 字节）。
- **音频数据通道**：
  设备通过通道 `0x02` 连续通知，每帧载荷约 `496` 字节（总帧 `507` 字节），包内带绝对文件偏移 `fileOffset`，客户端直接按偏移写入缓冲区并用覆盖位图校验完整性即可，实测速度约 `20 KB/s`。

### 4.4 U 盘模式与录音控制冲突
- 开启 U 盘模式：`01 0C 00 01`；关闭：`01 0C 00 00`。
- 回包 `cmd = 12`（3 字节）：`result`, `usbConfig`, `usbmsCtl`（`usbmsCtl == 1` 表示已开启）。
- **实机约束**：当 `usbmsCtl == 1` 时，发起录音虽有回包但**不会实际写入存储（文件数与空间不变）**；关闭 U 盘模式（`01 0C 00 00`）后立刻恢复正常。

### 4.5 音频封装格式（实机纠正）
- 虽然官方 APK 客户端代码中含有 `Opus2Ogg` 工具类（针对 `16000 Hz / 1 ch / 160B packet / 20 ms` 裸 Opus 流封装 `.ogg`），但 **HaiEasy R1 实机通过 BLE 下载得到的 `.avo` 数据流实际上是无自定义包头的标准 MP3（MPEG2 LSF Layer III, 16 kHz, 64 kbps, 每帧 288 字节 / 36 ms，首字节特征 `FF F3 ...`）**。
- 将字节流校验同步字 `0xFFE` 后直接保存为 `.mp3`，即可在 Windows / macOS / Linux / iOS `AVAudioPlayer` 中零依赖原生播放。

### 4.6 备用 Wi-Fi 高速传输通道（实机验证通过，客户端内置 WebSocket Server）
当录音文件较大时，可先通过 BLE 开启设备自带热点，再让主机或手机作为 **WebSocket Server（TCP `8081`）** 等待设备主动反连传文件：

1. **开启设备热点（BLE `cmd=10` `WIFI_OPEN`）**
   - 发送：`01 0A 00`
   - 设备应答 `cmd=10`：1 字节 `status`（`0` 表示热点开启成功）
   - 凭据推导（来源 `WifiHelper.getWifiSSID` & `DeviceSettingsManager.handleV2DeviceInfo`）：
     - 若 `SSN` 中的 `productKey == "c198b09eb259"`（国内版）：SSID = `Haieasy AI Note ` + `deviceName[-4:]`
     - 若 `productKey == "b69bc59a4655"`（海外版）：SSID = `BOTSLAB-AINOTE-` + `deviceName[-4:]`
     - 密码：`deviceName[-8:]`

2. **WebSocket 与 `WifiDataVo` 二进制分帧**
   - 电脑 / 手机连上设备热点后，在本地监听 **TCP `8081`** 的 RFC 6455 WebSocket Server；录音卡作为 WebSocket Client 主动接入，使用 Binary 帧收发 `WifiDataVo` 数据包：
     - `[0..2]`：`uint24_le` 整帧总字节数（包含这 3 字节头自身）
     - `[3]`：`0x01`（固定版本号）
     - `[4..5]`：`uint16_le` `cmder`
     - 当无 JSON 负载（如纯心跳响应 `cmder=3`）时：`toWriteData()` 直接止步于第 6 字节（总长 6B）
     - 当存在 JSON 负载时：`[6..7]` `uint16_le json_len` + UTF-8 JSON 字符串 + 紧随其后的 `binData`（长度 = `total_len - 8 - json_len`）

3. **核心 `cmder` 指令表**

| `cmder` | 方向 | JSON 负载 / 二进制体说明 |
| :--- | :--- | :--- |
| `2` | 设备 → 主机 → 设备 | 设备接入后先发 `cmder=2` `{"token":""}`；主机回发 `cmder=2` `{"token":"<16B token>","stamp":<unix_sec>}`；**实机固件直接回发 `cmder=2` `{"Status":1}`（注意 `S` 大写）表示鉴权通过** |
| `1` | 设备 → 主机 | `HandShakeResponseVo`（部分旧版/APK 代码路径中作为握手成功帧，建议与 `cmder=2 {"Status":1}` 兼容处理） |
| `3` / 文本帧 | 设备 ↔ 主机 | 二进制心跳回发 `cmder=3`（6 字节空包）；**实机空闲时还会发送纯文本帧 `"client ping"`**，回复 `"server pong"` 保持长连接 |
| `11` | 主机 → 设备 → 主机 | 请求文件列表：`{"uid":0,"start":<int>,"single":0}`；设备回 `jsonStr` `{"uid":..,"count":..,"offset":..}` + `binData`（每条 10B：`sessionId:int32_le, fileSize:uint32_le, attr:uint16_le`） |
| `12` | 主机 → 设备 | 拉取指定字节区间音频流：`{"session":<sid>,"scene":0,"start":<int>,"end":<int>}`（异常时设备回 `cmder=12` 带非 0 `status`） |
| `13` | 设备 → 主机 | 流式文件分片数据：`jsonStr` `{"offset":<i64>,"length":<i32>,"session":<i64>}` + 对应 `binData` MP3 分片 |
| `9` | 主机 → 设备 | 中止/重置当前文件下载流：`{"session":<sid>,"scene":0}`（用于断片续传前重置通道） |
| `14` | 主机 → 设备 → 主机 | 删除设备文件：`{"session":<sid>,"scene":0}` → `{"status":0}` |
| `4` | 主机 → 设备 | 关闭设备热点并恢复常规 BLE 服务：`{"status":1}` |

> 本仓库的 `python/r1_wifi.py`、`python/r1_cli.py wifi`、`python/r1_gui.py` 与 `ios/R1Note` 均已实现上述服务端与实机修正后的协议状态机，并在物理 R1 硬件 + iOS 真机上完成端到端 Wi-Fi 高速传输验证。
