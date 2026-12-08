"""HaiEasy AI Note / R1 Wi-Fi 热点高速传输 WebSocket 服务端（纯 Python 标准库实现）。

工作原理（官方 APK 逆向 + 物理 R1 硬件实机验证）：
1. 蓝牙下发 WIFI_OPEN (01 0A 00) 后，录音卡开启热点：
   - SSID: Haieasy AI Note <deviceName 末4位>
   - 密码: <deviceName 末8位>
2. 电脑/手机连入该热点后，本端监听 TCP 8081 端口的 WebSocket Server；
3. 录音卡作为 WebSocket Client 主动连入本机 TCP 8081，发送 cmder=2 {"token":""}；
4. 本端回复 cmder=2 {"token":"<16位token>","stamp":<秒>}，实机回复 cmder=2 {"Status":1}（部分版本为 cmder=1）即握手成功；
5. 空闲保活期间设备会发文本心跳 "client ping"（回复 "server pong"），业务通过 cmder=11 拉列表、cmder=12/13 高速下载 MP3。
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import socket
import struct
import time
from pathlib import Path
from typing import Callable, Optional

from r1_core import (
    RemoteFile,
    is_likely_mp3,
    make_token16,
    pack_wifi_frame,
    unpack_wifi_frame,
)

WS_PORT = 8081
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def get_local_ipv4s() -> list[str]:
    ips: list[str] = []
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except Exception:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.168.4.1", 80))
        ip = s.getsockname()[0]
        if ip and ip not in ips and not ip.startswith("127."):
            ips.insert(0, ip)
        s.close()
    except Exception:
        pass
    return ips


async def _ws_read_frame(reader: asyncio.StreamReader) -> tuple[int, bool, bytes]:
    hdr = await reader.readexactly(2)
    b0, b1 = hdr[0], hdr[1]
    fin = bool(b0 & 0x80)
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", await reader.readexactly(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", await reader.readexactly(8))[0]
    mask_key = await reader.readexactly(4) if masked else b""
    payload = bytearray(await reader.readexactly(length)) if length else bytearray()
    if masked:
        for i in range(length):
            payload[i] ^= mask_key[i & 3]
    return opcode, fin, bytes(payload)


def _ws_encode_frame(opcode: int, payload: bytes) -> bytes:
    """服务端发往客户端不需要 Mask。"""
    n = len(payload)
    out = bytearray([0x80 | (opcode & 0x0F)])
    if n < 126:
        out.append(n)
    elif n < 65536:
        out.append(126)
        out += struct.pack("!H", n)
    else:
        out.append(127)
        out += struct.pack("!Q", n)
    out += payload
    return bytes(out)


class R1WifiServer:
    """TCP 8081 WebSocket 服务端，对接连入的 R1 录音卡客户端。"""

    def __init__(
        self,
        raw_token: str,
        direct_token: bool = False,
        port: int = WS_PORT,
        log_cb: Optional[Callable[[str], None]] = None,
        status_cb: Optional[Callable[[bool, bool, str], None]] = None,
    ):
        self.raw_token = raw_token
        self.direct_token = direct_token
        self.port = port
        self.log_cb = log_cb or (lambda _m: None)
        self.status_cb = status_cb or (lambda _running, _authed, _peer: None)

        self.server: Optional[asyncio.AbstractServer] = None
        self.writer: Optional[asyncio.StreamWriter] = None
        self.peer_addr: str = ""
        self.authenticated = False

        self._auth_event = asyncio.Event()
        self._list_waiter: Optional[asyncio.Future] = None
        self._del_waiter: Optional[asyncio.Future] = None
        self._stop_waiter: Optional[asyncio.Future] = None
        self._dl_session: Optional[dict] = None
        self._dl_done_event = asyncio.Event()
        self._last_auth_sent: float = 0.0

    def token16_str(self) -> str:
        return make_token16(self.raw_token, direct_token=self.direct_token).rstrip(b"\x00").decode("utf-8", "replace")

    async def start(self):
        if self.server is not None:
            return
        self.server = await asyncio.start_server(self._handle_client, host="0.0.0.0", port=self.port, reuse_address=True)
        ips = get_local_ipv4s()
        self.log_cb(f"[Wi-Fi] WebSocket 服务已监听端口 {self.port}（本机 IP: {', '.join(ips) or '0.0.0.0'}）")
        self.status_cb(True, False, "")

    async def stop(self):
        if self.writer:
            try:
                self.writer.write(_ws_encode_frame(0x8, b""))
                await self.writer.drain()
            except Exception:
                pass
            try:
                self.writer.close()
            except Exception:
                pass
        self.writer = None
        self.authenticated = False
        self._last_auth_sent = 0.0
        self._auth_event.clear()
        if self.server:
            self.server.close()
            try:
                await self.server.wait_closed()
            except Exception:
                pass
            self.server = None
        self.status_cb(False, False, "")
        self.log_cb("[Wi-Fi] WebSocket 服务已关闭")

    async def wait_ready(self, timeout: float = 90.0) -> bool:
        if self.authenticated:
            return True
        try:
            await asyncio.wait_for(self._auth_event.wait(), timeout=timeout)
            return self.authenticated
        except asyncio.TimeoutError:
            return False

    async def _send_vo(self, cmder: int, json_obj: Optional[dict | str] = None, bin_data: bytes = b""):
        if not self.writer:
            raise RuntimeError("设备尚未连入 Wi-Fi WebSocket")
        frame = pack_wifi_frame(cmder, json_obj=json_obj, bin_data=bin_data)
        self.writer.write(_ws_encode_frame(0x2, frame))
        await self.writer.drain()

    async def _handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        peer = writer.get_extra_info("peername")
        peer_str = f"{peer[0]}:{peer[1]}" if peer else "device"
        try:
            req_bytes = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=10.0)
        except Exception:
            writer.close()
            return

        headers: dict[str, str] = {}
        for line in req_bytes.decode("utf-8", "replace").split("\r\n")[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        ws_key = headers.get("sec-websocket-key", "")
        if not ws_key:
            writer.close()
            return

        accept = base64.b64encode(hashlib.sha1((ws_key + WS_GUID).encode("ascii")).digest()).decode("ascii")
        resp = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        ).encode("ascii")
        writer.write(resp)
        await writer.drain()

        if self.writer and self.writer is not writer:
            try:
                self.writer.close()
            except Exception:
                pass
        self.writer = writer
        self.peer_addr = peer_str
        self.authenticated = False
        self._last_auth_sent = 0.0
        self._auth_event.clear()
        self.log_cb(f"[Wi-Fi] 设备已连入 WebSocket: {peer_str}，等待设备发起 cmder=2 握手...")
        self.status_cb(True, False, peer_str)

        frag_opcode = 0
        frag_buf = bytearray()
        try:
            while True:
                opcode, fin, payload = await _ws_read_frame(reader)
                if opcode == 0x8:  # Close
                    break
                if opcode == 0x9:  # Ping -> Pong
                    writer.write(_ws_encode_frame(0xA, payload))
                    await writer.drain()
                    continue
                if opcode == 0xA:  # Pong
                    continue
                if opcode in (0x1, 0x2):
                    if fin:
                        await self._on_message(opcode, payload)
                    else:
                        frag_opcode = opcode
                        frag_buf = bytearray(payload)
                elif opcode == 0x0 and frag_opcode:
                    frag_buf += payload
                    if fin:
                        full = bytes(frag_buf)
                        op = frag_opcode
                        frag_opcode = 0
                        frag_buf.clear()
                        await self._on_message(op, full)
        except (asyncio.IncompleteReadError, ConnectionError, OSError):
            pass
        finally:
            if self.writer is writer:
                self.writer = None
                self.authenticated = False
                self._auth_event.clear()
                self.status_cb(self.server is not None, False, "")
                self.log_cb(f"[Wi-Fi] 设备 WebSocket 连接已断开: {peer_str}")
            try:
                writer.close()
            except Exception:
                pass

    @staticmethod
    def _json_int(js: Optional[dict], key: str, default: Optional[int] = None) -> Optional[int]:
        if not isinstance(js, dict):
            return default
        if key in js and js[key] is not None:
            try:
                return int(js[key])
            except (TypeError, ValueError):
                return default
        lower = key.lower()
        for k, v in js.items():
            if isinstance(k, str) and k.lower() == lower and v is not None:
                try:
                    return int(v)
                except (TypeError, ValueError):
                    return default
        return default

    async def _on_message(self, opcode: int, raw: bytes):
        # 实机固件会发送纯文本心跳 "client ping"
        if opcode == 0x1 or raw == b"client ping":
            text = raw.decode("utf-8", "replace")
            if "ping" in text.lower() and self.writer:
                self.writer.write(_ws_encode_frame(0x1, b"server pong"))
                await self.writer.drain()
            return

        parsed = unpack_wifi_frame(raw)
        if not parsed:
            return
        _ver, cmder, js, bin_data = parsed

        if cmder == 2:
            auth_status = self._json_int(js, "status")
            if auth_status is not None:
                if not self.authenticated:
                    self.authenticated = True
                    self._auth_event.set()
                    self.status_cb(self.server is not None, True, self.peer_addr)
                    self.log_cb(f"[Wi-Fi] <- 收到 cmder=2 鉴权结果 Status={auth_status}，握手成功！")
                return

            now = time.monotonic()
            if now - self._last_auth_sent < 1.5:
                return
            self._last_auth_sent = now
            tok = self.token16_str()
            self.log_cb("[Wi-Fi] <- 收到 cmder=2，回复本地 Token 完成认证...")
            await self._send_vo(2, {"token": tok, "stamp": int(time.time())})

        elif cmder == 1:
            self.authenticated = True
            self._auth_event.set()
            self.status_cb(self.server is not None, True, self.peer_addr)
            self.log_cb(f"[Wi-Fi] <- 收到 cmder=1 握手成功！({js})")

        elif cmder == 3:
            await self._send_vo(3)

        elif cmder == 4:
            if self._stop_waiter and not self._stop_waiter.done():
                self._stop_waiter.set_result(js)

        elif cmder == 11:
            items: list[RemoteFile] = []
            off = 0
            while off + 10 <= len(bin_data):
                sid, size, attr = struct.unpack_from("<iIH", bin_data, off)
                items.append(RemoteFile(session_id=sid, file_size=size, attr=attr))
                off += 10
            count = self._json_int(js, "count", len(items)) or len(items)
            offset = self._json_int(js, "offset", 0) or 0
            if self._list_waiter and not self._list_waiter.done():
                self._list_waiter.set_result((count, offset, items))

        elif cmder == 12:
            st = self._json_int(js, "status", 0) or 0
            if st != 0 and self._dl_session:
                self._dl_session["error"] = f"设备返回异常状态 status={st}"
                self._dl_done_event.set()

        elif cmder == 13:
            dl = self._dl_session
            if not dl or not js:
                return
            sid = self._json_int(js, "session", -1)
            off = self._json_int(js, "offset", -1)
            ln = self._json_int(js, "length", len(bin_data)) or len(bin_data)
            if sid != dl["session_id"] or off is None or off < 0:
                return
            total = dl["size"]
            chunk = bin_data[:ln] if ln <= len(bin_data) else bin_data
            end = min(off + len(chunk), total)
            if off < end:
                n = end - off
                newly = n - dl["mask"][off:end].count(1)
                dl["buf"][off:end] = chunk[:n]
                dl["mask"][off:end] = b"\x01" * n
                dl["filled"] += newly
                dl["last_rx"] = time.monotonic()
                cb = dl.get("progress_cb")
                if cb:
                    dt = max(0.05, time.monotonic() - dl["t0"])
                    cb(dl["filled"], total, dl["filled"] / dt / 1024.0)
                if dl["filled"] >= total:
                    self._dl_done_event.set()

        elif cmder == 14:
            st = self._json_int(js, "status", -1)
            if self._del_waiter and not self._del_waiter.done():
                self._del_waiter.set_result(st == 0)

    async def list_files(self, timeout: float = 6.0) -> list[RemoteFile]:
        if not self.authenticated:
            raise RuntimeError("Wi-Fi 尚未握手成功")
        by_sid: dict[int, RemoteFile] = {}
        start = 0
        for _ in range(32):
            loop = asyncio.get_running_loop()
            self._list_waiter = loop.create_future()
            await self._send_vo(11, {"uid": 0, "start": start, "single": 0})
            count, _off, items = await asyncio.wait_for(self._list_waiter, timeout=timeout)
            for it in items:
                by_sid[it.session_id] = it
            if len(by_sid) >= count or not items:
                break
            start = len(by_sid)
        return sorted(by_sid.values(), key=lambda x: x.session_id, reverse=True)

    async def download_file(
        self,
        rf: RemoteFile,
        out_dir: Path,
        progress_cb: Optional[Callable[[int, int, float], None]] = None,
        cancel_check: Optional[Callable[[], bool]] = None,
    ) -> tuple[Optional[Path], int]:
        if not self.authenticated:
            raise RuntimeError("Wi-Fi 尚未握手成功")
        out_dir.mkdir(parents=True, exist_ok=True)
        size = rf.file_size
        dl = {
            "session_id": rf.session_id,
            "size": size,
            "buf": bytearray(size),
            "mask": bytearray(size),
            "filled": 0,
            "t0": time.monotonic(),
            "last_rx": time.monotonic(),
            "progress_cb": progress_cb,
            "error": None,
        }
        self._dl_session = dl
        self._dl_done_event.clear()

        try:
            start_off = 0
            retries = 0
            while dl["filled"] < size and retries < 3:
                if cancel_check and cancel_check():
                    await self._send_vo(9, {"session": rf.session_id, "scene": 0})
                    return None, size - dl["filled"]

                await self._send_vo(12, {"session": rf.session_id, "scene": 0, "start": start_off, "end": size})
                while not self._dl_done_event.is_set():
                    if cancel_check and cancel_check():
                        await self._send_vo(9, {"session": rf.session_id, "scene": 0})
                        return None, size - dl["filled"]
                    await asyncio.sleep(0.1)
                    if dl["error"]:
                        raise RuntimeError(dl["error"])
                    if time.monotonic() - dl["last_rx"] > 4.0 and dl["filled"] < size:
                        first_gap = dl["mask"].find(0)
                        if first_gap < 0:
                            break
                        retries += 1
                        start_off = first_gap
                        self.log_cb(f"[Wi-Fi] 接收停顿，发送 cmder=9 从偏移 {start_off} 续传（重试 {retries}/3）...")
                        await self._send_vo(9, {"session": rf.session_id, "scene": 0})
                        await asyncio.sleep(0.2)
                        dl["last_rx"] = time.monotonic()
                        break

                if dl["filled"] >= size:
                    break
        finally:
            self._dl_session = None

        missing = size - dl["filled"]
        ts = time.strftime("%Y%m%d_%H%M%S", time.localtime(rf.session_id)) if 1_000_000_000 < rf.session_id < 2_100_000_000 else time.strftime("%Y%m%d_%H%M%S")
        ext = ".mp3" if is_likely_mp3(dl["buf"]) else ".avo"
        target = out_dir / f"R1_{ts}_{rf.session_id}{ext}"
        target.write_bytes(dl["buf"])
        return target, missing

    async def delete_file(self, session_id: int, timeout: float = 5.0) -> bool:
        if not self.authenticated:
            raise RuntimeError("Wi-Fi 尚未握手成功")
        loop = asyncio.get_running_loop()
        self._del_waiter = loop.create_future()
        await self._send_vo(14, {"session": session_id, "scene": 0})
        return await asyncio.wait_for(self._del_waiter, timeout=timeout)

    async def stop_device_wifi(self, timeout: float = 3.0):
        if self.writer:
            loop = asyncio.get_running_loop()
            self._stop_waiter = loop.create_future()
            await self._send_vo(4, {"status": 1})
            try:
                await asyncio.wait_for(self._stop_waiter, timeout=timeout)
            except asyncio.TimeoutError:
                pass
