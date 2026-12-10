"""HaiEasy AI Note / R1 Note 通用低功耗蓝牙协议核心库。

基于对官方客户端的逆向分析及真实 R1 硬件的 BLE 实机验证编写。
全部写入均严格采用 Write Without Response（2bb1 特征硬件强制要求）。
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import struct
import time
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Callable, Optional

if TYPE_CHECKING:
    from bleak import BleakClient as BleakClientType
else:
    BleakClientType = object


def _require_bleak():
    try:
        from bleak import BleakClient, BleakScanner
        return BleakClient, BleakScanner
    except ImportError as exc:
        raise RuntimeError("缺少蓝牙依赖 bleak，请先执行: pip install -r requirements.txt") from exc

SERVICE_UUID = "00001910-0000-1000-8000-00805f9b34fb"
WRITE_UUID   = "00002bb1-0000-1000-8000-00805f9b34fb"
NOTIFY_UUID  = "00002bb0-0000-1000-8000-00805f9b34fb"

VALID_PREFIXES = (
    "Haieasy",
    "REC-NOTE",
    "Nami AI Note",
    "录音笔",
    "360-AINOTE",
    "Haibot AI",
    "BOTSLAB-AINOTE",
)

COMPANY_CODE = "59"
DEFAULT_RAW_TOKEN = "haieasy_local_token_2026"
CHUNK_SIZE = 9000

CMD_NAMES = {
    1: "HANDSHAKE",
    2: "SSN",
    3: "STATUS",
    4: "TIME",
    5: "UNBIND",
    6: "SYSTEM_SPACE",
    7: "RESET_PASSWORD",
    8: "GENERAL_SETTINGS",
    9: "BATTERY",
    10: "WIFI_OPEN",
    11: "SCENE_CHANGE_NOTICE",
    12: "ENABLE_USB",
    13: "READ_INFORMATION",
    20: "RECORDING_START_APP",
    21: "RECORDING_PAUSE",
    22: "RECORDING_RESUME",
    23: "RECORDING_END",
    24: "RECORDING_START_DEV",
    26: "SESSION_LIST",
    28: "FILE_HEADER",
    29: "SEND_STOP_TRANSFER",
    30: "FILE_DELETE_OR_STOP",
    31: "RECEIVE_FILE_DELETE",
    102: "FACTORY_RESET",
    104: "FILE_CLEAR",
    110: "HEARTBEAT",
}


@dataclass
class SSNInfo:
    raw_ssn: str
    device_name: str
    device_secret: str
    ver_flag: str
    fw_version: str
    is_bind: int


@dataclass
class HandshakeResult:
    status: int
    timezone: int
    trailing: Optional[int] = None

    @property
    def ok(self) -> bool:
        return self.status == 0


@dataclass
class DeviceStatus:
    """实机 STATUS (cmd=3) 9 字节状态块：空闲 [01 00 ...]，录音中 [03 10 00 00 00 00 01 00 00]。"""
    state_code: int
    flags: int
    scene: int
    raw: bytes

    @property
    def is_recording(self) -> bool:
        return self.state_code in (0x02, 0x03)


@dataclass
class RemoteFile:
    session_id: int
    file_size: int
    attr: int

    @property
    def display_time(self) -> str:
        if 1_000_000_000 < self.session_id < 2_100_000_000:
            # 实机收到 TIME (unix_utc, tz_hours) 后以本地挂钟秒数 (unix_utc + tz_hours * 3600) 作为 session_id
            return time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(self.session_id))
        return "—"


@dataclass
class DiscoveredDevice:
    device: object
    address: str
    name: str
    rssi: int
    matched: bool


def map_to_char(b: int) -> str:
    v = (b & 0xFF) % 62
    if v < 10:
        return chr(48 + v)
    if v < 36:
        return chr(65 + v - 10)
    return chr(97 + v - 36)


def calc_product_code(device_name: str, company_code: str = COMPANY_CODE) -> str:
    """计算握手 2 字节 productCode：(deviceName[-1] ^ company[0]) * 17 + (deviceName[-2] ^ company[1]) * 7。"""
    if len(device_name) < 2 or len(company_code) < 2:
        return ""
    sn2 = device_name[-2:]
    b0 = (ord(sn2[1]) ^ ord(company_code[0])) & 0xFF
    b1 = (ord(sn2[0]) ^ ord(company_code[1])) & 0xFF
    val = ((b0 * 17 + b1 * 7) % 0xFFFF) & 0xFFFF
    return map_to_char((val >> 8) & 0xFF) + map_to_char(val & 0xFF)


def make_token16(raw_token: str, direct_token: bool = False) -> bytes:
    """构造 16 字节 token：V2 默认取 md5(raw_token)[8:24]；direct_token=True 时右侧补 '0' 至 16 位。"""
    if not raw_token:
        s16 = "0" * 16
    elif direct_token and len(raw_token) <= 16:
        s16 = raw_token.ljust(16, "0")
    else:
        s16 = hashlib.md5(raw_token.encode("utf-8")).hexdigest().lower()[8:24]
    return s16.encode("utf-8")[:16].ljust(16, b"\x00")


def build_handshake_step1() -> bytes:
    return bytes.fromhex("01 01 00 02 01 00")


def build_handshake_step2(raw_token: str, device_name: str, direct_token: bool = False) -> bytes:
    pkt = bytearray(b"\x01\x01\x00\x02\x01\x01")
    pkt += make_token16(raw_token, direct_token=direct_token)
    pc = calc_product_code(device_name)
    if pc:
        pkt += pc.encode("utf-8")[:2].ljust(2, b"\x00")
    else:
        pkt += b"\x00" * 9
    pkt += b"\x04note"
    return bytes(pkt)


def build_unbind() -> bytes:
    return bytes.fromhex("01 05 00 01")


def build_battery_query() -> bytes:
    return bytes.fromhex("01 09 00")


def build_status_query() -> bytes:
    return bytes.fromhex("01 03 00")


def build_space_query() -> bytes:
    return bytes.fromhex("01 06 00")


def build_time_sync(unix_ts: Optional[int] = None, tz_hours: Optional[int] = None) -> bytes:
    now = int(time.time()) if unix_ts is None else int(unix_ts)
    if tz_hours is None:
        is_dst = time.daylight and time.localtime().tm_isdst > 0
        offset_sec = -(time.altzone if is_dst else time.timezone)
        tz_hours = int(round(offset_sec / 3600))
    return b"\x01\x04\x00" + struct.pack("<Ib", now, max(-12, min(14, tz_hours)))


def build_enable_usb(enable: bool) -> bytes:
    return bytes.fromhex("01 0c 00 01" if enable else "01 0c 00 00")


def build_wifi_open() -> bytes:
    return bytes.fromhex("01 0a 00")


def derive_wifi_credentials(ssn: Optional[SSNInfo], device_name: str = "", ble_name: str = "") -> tuple[str, str]:
    """根据官方 WifiHelper.getWifiSSID 与 DeviceSettingsManager 规则推算热点名与密码。

    - 国内 V2 (productKey=c198b09eb259): SSID='Haieasy AI Note ' + 末4位, 密码=deviceName[-8:]
    - 海外 V2 (productKey=b69bc59a4655): SSID='BOTSLAB-AINOTE-' + 末4位, 密码=deviceName[-8:]
    """
    dn = (ssn.device_name if ssn else "") or device_name
    secret = ssn.device_secret if ssn else ""
    last4 = dn[-4:] if len(dn) >= 4 else dn
    pw = dn[-8:] if len(dn) >= 8 else dn

    if "b69bc59a4655" in secret:
        ssid = f"BOTSLAB-AINOTE-{last4}" if last4 else (ble_name or "BOTSLAB-AINOTE")
    elif "c198b09eb259" in secret or "+" in (ssn.raw_ssn if ssn else "") or dn:
        ssid = f"Haieasy AI Note {last4}".strip()
    else:
        ssid = f"{ble_name}-{last4}" if (ble_name and last4) else (ble_name or "Haieasy AI Note")
    return ssid, pw


def pack_wifi_frame(cmder: int, json_obj: Optional[dict | str] = None, bin_data: bytes = b"") -> bytes:
    """按 WifiDataVo.toWriteData() 格式编码 Wi-Fi WebSocket 二进制帧。"""
    body = bytearray()
    body.append(0x01)
    body += struct.pack("<H", cmder & 0xFFFF)

    if json_obj is not None:
        if isinstance(json_obj, str):
            j_str = json_obj
        else:
            j_str = json.dumps(json_obj, separators=(",", ":"), ensure_ascii=False)
        if j_str:
            jb = j_str.encode("utf-8")
            body += struct.pack("<H", len(jb))
            body += jb

    if bin_data:
        body += bin_data

    total_len = len(body) + 3
    hdr = bytes((total_len & 0xFF, (total_len >> 8) & 0xFF, (total_len >> 16) & 0xFF))
    return hdr + bytes(body)


def unpack_wifi_frame(raw: bytes) -> Optional[tuple[int, int, Optional[dict], bytes]]:
    """按 WifiDataVo.init([B) 格式解析 Wi-Fi WebSocket 帧 -> (version, cmder, json_dict, bin_data)。"""
    if len(raw) < 6:
        return None
    total_len = raw[0] | (raw[1] << 8) | (raw[2] << 16)
    version = raw[3]
    cmder = struct.unpack_from("<H", raw, 4)[0]
    if len(raw) < 8 or total_len <= 6:
        return version, cmder, None, b""

    json_len = struct.unpack_from("<H", raw, 6)[0]
    json_obj: Optional[dict] = None
    pos = 8
    if json_len > 0 and pos + json_len <= len(raw):
        j_raw = raw[pos:pos + json_len].decode("utf-8", "replace")
        pos += json_len
        try:
            json_obj = json.loads(j_raw)
        except Exception:
            json_obj = {"_raw": j_raw}

    end_bound = min(total_len, len(raw)) if total_len >= pos else len(raw)
    bin_data = raw[pos:end_bound] if end_bound > pos else b""
    return version, cmder, json_obj, bin_data


def build_session_list(start: int = 0, single: int = 0) -> bytes:
    return b"\x01\x1a\x00" + struct.pack("<ii", start, single) + b"\x00"


def build_file_header(session_id: int, start_offset: int, end_offset: int) -> bytes:
    return b"\x01\x1c\x00" + struct.pack("<iii", session_id, start_offset, end_offset) + b"\x00"


def build_stop_transfer() -> bytes:
    return bytes.fromhex("01 1d 00")


def build_recording_start() -> bytes:
    return bytes.fromhex("01 14 00")


def build_recording_end() -> bytes:
    return bytes.fromhex("01 17 00")


def build_delete_recording(session_id: int) -> bytes:
    return b"\x01\x1e\x00" + struct.pack("<i", session_id)


def parse_ssn(payload: bytes) -> Optional[SSNInfo]:
    if len(payload) < 56:
        return None
    raw_ssn = payload[:56].split(b"\x00", 1)[0].decode("utf-8", "replace")
    parts = raw_ssn.split("+", 1)
    dev_name = parts[0]
    dev_secret = parts[1] if len(parts) > 1 else ""
    ver_flag = chr(payload[56]) if len(payload) > 56 else "?"
    fw_ver = ".".join(str(x) for x in payload[57:60]) if len(payload) >= 60 else "0.0.0"
    is_bind = payload[60] if len(payload) > 60 else -1
    return SSNInfo(raw_ssn, dev_name, dev_secret, ver_flag, fw_ver, is_bind)


def parse_handshake(payload: bytes) -> Optional[HandshakeResult]:
    if not payload:
        return None
    status = payload[0]
    tz = struct.unpack_from("<h", payload, 1)[0] if len(payload) >= 3 else 0
    trailing = payload[-1] if len(payload) >= 4 else None
    return HandshakeResult(status=status, timezone=tz, trailing=trailing)


def parse_device_status(payload: bytes) -> Optional[DeviceStatus]:
    if not payload:
        return None
    state = payload[0]
    flags = payload[1] if len(payload) > 1 else 0
    scene = payload[6] if len(payload) > 6 else 0
    return DeviceStatus(state_code=state, flags=flags, scene=scene, raw=payload)


def parse_session_list(payload: bytes):
    if len(payload) < 8:
        return None
    uid, totals, start = struct.unpack_from("<iHH", payload, 0)
    items = []
    off = 8
    while off + 10 <= len(payload):
        sid, size, attr = struct.unpack_from("<iIH", payload, off)
        items.append(RemoteFile(session_id=sid, file_size=size, attr=attr))
        off += 10
    return uid, totals, start, items


def is_likely_mp3(data: bytes) -> bool:
    return len(data) >= 2 and data[0] == 0xFF and (data[1] & 0xE0) == 0xE0


def format_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    if n < 1024 * 1024 * 1024:
        return f"{n / (1024 * 1024):.2f} MB"
    return f"{n / (1024 * 1024 * 1024):.2f} GB"


def load_token_config(token_path: Path) -> dict:
    if token_path.exists():
        try:
            return json.loads(token_path.read_text(encoding="utf-8"))
        except Exception:
            pass
    return {"raw_token": DEFAULT_RAW_TOKEN, "direct_token": False}


def save_token_config(token_path: Path, raw_token: str, direct_token: bool, address: str, device_name: str):
    data = {
        "raw_token": raw_token,
        "direct_token": direct_token,
        "device": address,
        "name": device_name,
        "bound_at": time.strftime("%Y-%m-%d %H:%M:%S"),
    }
    token_path.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")


async def discover_r1_devices(timeout: float = 8.0, show_all: bool = False) -> list[DiscoveredDevice]:
    _BleakClient, BleakScanner = _require_bleak()
    raw_map = await BleakScanner.discover(timeout=timeout, return_adv=True)
    found: list[DiscoveredDevice] = []
    for addr, (dev, adv) in raw_map.items():
        name = dev.name or adv.local_name or ""
        uuids = [u.lower() for u in (adv.service_uuids or [])]
        mfg = adv.manufacturer_data or {}
        is_match = (
            name.startswith(VALID_PREFIXES)
            or SERVICE_UUID in uuids
            or 0xF360 in mfg
            or 0x60F3 in mfg
        )
        if show_all or is_match:
            found.append(DiscoveredDevice(
                device=dev,
                address=addr,
                name=name or "(unnamed)",
                rssi=adv.rssi if adv.rssi is not None else -127,
                matched=is_match,
            ))
    found.sort(key=lambda d: (not d.matched, -d.rssi))
    return found


class R1Session:
    """围绕单次 BLE 连接的异步会话封装。"""

    def __init__(self, target, log_cb: Optional[Callable[[str], None]] = None):
        self.target = target
        self.client: Optional[BleakClientType] = None
        self.log_cb = log_cb or (lambda _m: None)
        self.rx_ctrl: list[tuple[int, bytes]] = []
        self.rx_audio: dict[int, bytes] = {}
        self.rx_audio_sid: Optional[int] = None
        self.rx_last_audio: float = 0.0

    def _on_notify(self, _sender, data: bytearray):
        b = bytes(data)
        if not b:
            return
        if b[0] == 0x02 and len(b) >= 11:
            sid, off, ln = struct.unpack_from("<iiH", b, 1)
            if self.rx_audio_sid is None or sid == self.rx_audio_sid:
                self.rx_audio[off] = b[11:11 + ln]
                self.rx_last_audio = time.monotonic()
        elif b[0] == 0x01 and len(b) >= 3:
            cmd = struct.unpack_from("<H", b, 1)[0]
            self.rx_ctrl.append((cmd, b))

    async def __aenter__(self) -> "R1Session":
        BleakClient, _BleakScanner = _require_bleak()
        self.client = BleakClient(self.target, timeout=25.0)
        await self.client.connect()
        await self.client.start_notify(NOTIFY_UUID, self._on_notify)
        return self

    async def __aexit__(self, exc_type, exc, tb):
        if self.client and self.client.is_connected:
            try:
                await self.client.stop_notify(NOTIFY_UUID)
            except Exception:
                pass
            try:
                await self.client.disconnect()
            except Exception:
                pass
        self.client = None

    @property
    def mtu_size(self) -> int:
        return getattr(self.client, "mtu_size", 0) or 0

    async def send(self, payload: bytes, want_cmd: Optional[int] = None, timeout: float = 3.0) -> list[tuple[int, bytes]]:
        assert self.client is not None
        self.rx_ctrl.clear()
        await self.client.write_gatt_char(WRITE_UUID, payload, response=False)
        t0 = time.monotonic()
        while time.monotonic() - t0 < timeout:
            await asyncio.sleep(0.06)
            if want_cmd is not None:
                if any(c == want_cmd for c, _ in self.rx_ctrl):
                    break
            elif self.rx_ctrl:
                break
        return list(self.rx_ctrl)

    async def read_ssn(self) -> Optional[SSNInfo]:
        frames = await self.send(build_handshake_step1(), want_cmd=2, timeout=4.0)
        for cmd, raw in frames:
            if cmd == 2:
                return parse_ssn(raw[3:])
        return None

    async def authenticate(self, raw_token: str, device_name: str, direct_token: bool = False) -> Optional[HandshakeResult]:
        pkt = build_handshake_step2(raw_token, device_name, direct_token=direct_token)
        frames = await self.send(pkt, want_cmd=1, timeout=4.0)
        for cmd, raw in frames:
            if cmd == 1:
                return parse_handshake(raw[3:])
        return None

    async def send_unbind(self):
        """发送 UNBIND (01 05 00 01)。固件通常会立即主动断开 BLE，需重连检查 isBind=0。"""
        assert self.client is not None
        self.rx_ctrl.clear()
        await self.client.write_gatt_char(WRITE_UUID, build_unbind(), response=False)
        await asyncio.sleep(1.5)

    async def sync_time(self):
        await self.send(build_time_sync(), want_cmd=4, timeout=2.0)

    async def get_status(self) -> Optional[DeviceStatus]:
        """查询设备运行状态（空闲 / 物理按键或 App 录音中）。"""
        for cmd, raw in await self.send(build_status_query(), want_cmd=3, timeout=2.5):
            if cmd == 3 and len(raw) >= 4:
                return parse_device_status(raw[3:])
        return None

    async def get_battery(self) -> Optional[int]:
        for cmd, raw in await self.send(build_battery_query(), want_cmd=9, timeout=2.5):
            if cmd == 9 and len(raw) >= 5 and raw[3] == 0:
                return raw[4]
        return None

    async def get_space(self) -> Optional[tuple[int, int]]:
        """查询设备存储容量，返回 (total_bytes, free_bytes)。

        实机验证：固件 SYSTEM_SPACE 返回的两个 uint32_le 单位为 KB（64GB 设备约 61,079,552 KB ≈ 58.25 GB）。
        """
        for cmd, raw in await self.send(build_space_query(), want_cmd=6, timeout=2.5):
            if cmd == 6 and len(raw) >= 11:
                total_kb, free_kb = struct.unpack_from("<II", raw, 3)
                return total_kb * 1024, free_kb * 1024
        return None

    async def set_usb_mode(self, enable: bool) -> Optional[tuple[int, int, int]]:
        for cmd, raw in await self.send(build_enable_usb(enable), want_cmd=12, timeout=3.5):
            if cmd == 12 and len(raw) >= 6:
                return raw[3], raw[4], raw[5]
        return None

    async def open_wifi(self) -> Optional[int]:
        """发送 BLE WIFI_OPEN (01 0A 00) 开启设备热点；返回 0 表示开启成功。"""
        for cmd, raw in await self.send(build_wifi_open(), want_cmd=10, timeout=5.0):
            if cmd == 10 and len(raw) >= 4:
                return raw[3]
        return None

    async def list_sessions(self) -> list[RemoteFile]:
        by_sid: dict[int, RemoteFile] = {}
        expected_total: Optional[int] = None
        next_start = 0

        for _ in range(16):
            frames = await self.send(build_session_list(start=next_start, single=0), want_cmd=26, timeout=3.5)
            pages = [parse_session_list(raw[3:]) for cmd, raw in frames if cmd == 26]
            pages = [p for p in pages if p is not None]
            if not pages:
                break

            added = 0
            for _uid, totals, _start, items in pages:
                expected_total = totals
                for it in items:
                    if it.session_id not in by_sid:
                        added += 1
                    by_sid[it.session_id] = it

            if expected_total is None or len(by_sid) >= expected_total or expected_total == 0:
                break

            # 短暂等待固件继续下发后续列表通知帧
            await asyncio.sleep(0.8)
            for cmd, raw in list(self.rx_ctrl):
                if cmd == 26:
                    parsed = parse_session_list(raw[3:])
                    if parsed:
                        for it in parsed[3]:
                            by_sid[it.session_id] = it
            if len(by_sid) >= expected_total:
                break
            if added == 0:
                break
            next_start = len(by_sid)

        return sorted(by_sid.values(), key=lambda x: x.session_id, reverse=True)

    async def download_file(
        self,
        rf: RemoteFile,
        out_dir: Path,
        progress_cb: Optional[Callable[[int, int, float], None]] = None,
        cancel_check: Optional[Callable[[], bool]] = None,
    ) -> tuple[Optional[Path], int]:
        assert self.client is not None
        out_dir.mkdir(parents=True, exist_ok=True)
        size = rf.file_size
        buf = bytearray(size)
        mask = bytearray(size)
        self.rx_audio_sid = rf.session_id
        t_start = time.monotonic()

        def is_covered(a: int, b: int) -> bool:
            return all(mask[i] == 1 for i in range(a, min(b, size)))

        pos = 0
        try:
            while pos < size:
                if cancel_check and cancel_check():
                    await self.client.write_gatt_char(WRITE_UUID, build_stop_transfer(), response=False)
                    return None, size - sum(mask)

                end = min(pos + CHUNK_SIZE, size)
                attempt = 0
                while attempt < 2 and not is_covered(pos, end):
                    if cancel_check and cancel_check():
                        await self.client.write_gatt_char(WRITE_UUID, build_stop_transfer(), response=False)
                        return None, size - sum(mask)
                    attempt += 1
                    self.rx_audio.clear()
                    self.rx_last_audio = time.monotonic()
                    req = build_file_header(rf.session_id, pos, end)
                    await self.client.write_gatt_char(WRITE_UUID, req, response=False)

                    deadline = time.monotonic() + 10.0
                    while time.monotonic() < deadline:
                        if cancel_check and cancel_check():
                            break
                        await asyncio.sleep(0.08)
                        for off, chunk in list(self.rx_audio.items()):
                            if 0 <= off < size:
                                n = min(len(chunk), size - off)
                                buf[off:off + n] = chunk[:n]
                                mask[off:off + n] = b"\x01" * n
                        filled = sum(mask)
                        dt = max(0.05, time.monotonic() - t_start)
                        if progress_cb:
                            progress_cb(filled, size, filled / dt / 1024.0)
                        if is_covered(pos, end):
                            break
                        if time.monotonic() - self.rx_last_audio > 2.5:
                            break
                pos = end
        finally:
            self.rx_audio_sid = None
            self.rx_audio.clear()

        missing = size - sum(mask)
        ts = time.strftime("%Y%m%d_%H%M%S", time.gmtime(rf.session_id)) if 1_000_000_000 < rf.session_id < 2_100_000_000 else time.strftime("%Y%m%d_%H%M%S")
        ext = ".mp3" if is_likely_mp3(buf) else ".avo"
        target = out_dir / f"R1_{ts}_{rf.session_id}{ext}"
        target.write_bytes(buf)
        return target, missing

    async def start_recording(self) -> bool:
        frames = await self.send(build_recording_start(), want_cmd=24, timeout=3.0)
        return any(cmd == 24 for cmd, _ in frames)

    async def stop_recording(self) -> bool:
        frames = await self.send(build_recording_end(), want_cmd=23, timeout=3.5)
        return any(cmd == 23 for cmd, _ in frames)

    async def delete_file(self, session_id: int) -> bool:
        frames = await self.send(build_delete_recording(session_id), want_cmd=31, timeout=3.5)
        return any(cmd == 31 for cmd, _ in frames)
