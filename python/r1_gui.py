"""HaiEasy AI Note / R1 通用桌面控制台（Windows / macOS / Linux）。

特性：
- 支持 BLE 日常控制与下载 + Wi-Fi 热点 (TCP 8081) 高速批量导出；
- 全自动扫描识别全部已知品牌前缀 / 0x1910 服务 / 0xF360 厂商广播，无硬编码设备序列号；
- Wi-Fi 已握手连入时，列文件/下载/删除操作自动优先走高速 Wi-Fi 通道。
"""
from __future__ import annotations

import asyncio
import os
import platform
import queue
import subprocess
import threading
import tkinter as tk
from pathlib import Path
from tkinter import messagebox, ttk

from r1_core import (
    DEFAULT_RAW_TOKEN,
    R1Session,
    RemoteFile,
    derive_wifi_credentials,
    discover_r1_devices,
    format_size,
    load_token_config,
    save_token_config,
)
from r1_wifi import R1WifiServer

HERE = Path(__file__).resolve().parent
TOKEN_FILE = HERE / "token.json"
DOWNLOAD_DIR = HERE / "downloads"

STATE = {
    "connected": False,
    "name": "",
    "address": "",
    "mtu": 0,
    "ssn": "",
    "bind": None,
    "battery": None,
    "space_total": 0,
    "space_used": 0,
    "usb": None,
    "recording": False,
    "wifi_listening": False,
    "wifi_authed": False,
    "wifi_peer": "",
    "wifi_ssid": "",
    "wifi_pw": "",
    "busy": False,
    "task": "",
    "progress": None,
    "files": [],
}
_LOCK = threading.RLock()
LOGQ: queue.Queue[str] = queue.Queue()


def log(msg: str):
    LOGQ.put(str(msg))


def set_state(**kw):
    with _LOCK:
        STATE.update(kw)


def snap() -> dict:
    with _LOCK:
        return dict(STATE)


class Engine:
    def __init__(self):
        self.loop = asyncio.new_event_loop()
        self.ready = threading.Event()
        self.r1: R1Session | None = None
        self.wifi_srv: R1WifiServer | None = None
        self.active: asyncio.Task | None = None
        self.alock: asyncio.Lock | None = None
        self.cancel_dl = False
        threading.Thread(target=self._thread_main, daemon=True).start()
        self.ready.wait(6.0)

    def _thread_main(self):
        asyncio.set_event_loop(self.loop)
        self.alock = asyncio.Lock()
        self.ready.set()
        self.loop.run_forever()

    def submit(self, factory, task_name: str, cancel_prev: bool = False):
        if cancel_prev and self.active and not self.active.done():
            self.cancel_dl = True
            self.loop.call_soon_threadsafe(self.active.cancel)
        asyncio.run_coroutine_threadsafe(self._runner(factory, task_name), self.loop)

    def shutdown(self):
        try:
            self.loop.call_soon_threadsafe(self.loop.stop)
        except Exception:
            pass

    async def _runner(self, factory, task_name: str):
        assert self.alock is not None
        async with self.alock:
            set_state(busy=True, task=task_name)
            log(f"▶ {task_name}")
            t = asyncio.ensure_future(factory())
            self.active = t
            try:
                await t
            except asyncio.CancelledError:
                log("■ 操作已取消")
            except Exception as e:
                log(f"✖ {type(e).__name__}: {e}")
            finally:
                self.active = None
                set_state(busy=False, task="", progress=None)

    def _require_ble(self) -> R1Session:
        if not self.r1 or not self.r1.client or not self.r1.client.is_connected:
            raise RuntimeError("蓝牙未连接，请先点击「连接设备」")
        return self.r1

    def _wifi_ready(self) -> bool:
        return self.wifi_srv is not None and self.wifi_srv.authenticated

    async def _scan_one(self, prefer_addr: str = ""):
        log("扫描 BLE 设备（8 秒）...")
        devs = await discover_r1_devices(timeout=8.0, show_all=False)
        if prefer_addr:
            for d in devs:
                if d.address.upper() == prefer_addr.upper():
                    return d
        if devs:
            d = devs[0]
            log(f"命中 {d.address}  {d.name}  RSSI={d.rssi}")
            return d
        log("未发现匹配 R1 设备，请确认卡片已开机且未同时被手机连着")
        return None

    async def op_probe(self, raw_token: str, direct_token: bool):
        dev = await self._scan_one()
        if not dev:
            raise RuntimeError("未找到设备")
        async with R1Session(dev.device, log_cb=log) as s:
            ssn = await s.read_ssn()
            if not ssn:
                raise RuntimeError("未收到 SSN 回包")
            log(f"只读探测结果: name={ssn.device_name} fw={ssn.ver_flag}{ssn.fw_version} isBind={ssn.is_bind}")
            hs = await s.authenticate(raw_token, ssn.device_name, direct_token=direct_token)
            if hs and hs.ok:
                log("只读测试：当前 Token 鉴权通过！(可直接点「连接设备」)")
            else:
                st = hs.status if hs else "?"
                log(f"只读测试：当前 Token 被拒 status={st}（若卡内无重要旧录音可点「解绑并接管」）")

    async def op_connect(self, raw_token: str, direct_token: bool, allow_unbind: bool = False):
        if self.r1 and self.r1.client and self.r1.client.is_connected:
            log("当前已处于连接状态")
            return
        dev = await self._scan_one()
        if not dev:
            raise RuntimeError("未发现 R1 设备")

        r1 = R1Session(dev.device, log_cb=log)
        await r1.__aenter__()
        try:
            mtu = r1.mtu_size
            set_state(connected=True, name=dev.name, address=dev.address, mtu=mtu)
            log(f"已建立链路 {dev.address}, MTU={mtu}")

            ssn = await r1.read_ssn()
            if not ssn:
                raise RuntimeError("未收到 SSN 回包，握手终止")
            ssid, pw = derive_wifi_credentials(ssn, ble_name=dev.name)
            set_state(name=ssn.device_name or dev.name, ssn=ssn.raw_ssn, bind=ssn.is_bind, wifi_ssid=ssid, wifi_pw=pw)
            log(f"SSN: deviceName={ssn.device_name}  fw={ssn.ver_flag}{ssn.fw_version}  isBind={ssn.is_bind}")

            hs = await r1.authenticate(raw_token, ssn.device_name, direct_token=direct_token)
            if not hs:
                raise RuntimeError("未收到握手回包")

            if not hs.ok:
                if not allow_unbind:
                    raise RuntimeError(f"握手被拒 status={hs.status}：设备绑定在其他 Token 上（如需解绑请用「解绑并接管」）")
                log("开始发送 UNBIND (01 05 00 01) 并等待设备重启连接...")
                await r1.send_unbind()
                await r1.__aexit__(None, None, None)
                await asyncio.sleep(2.5)

                dev2 = await self._scan_one(prefer_addr=dev.address)
                if not dev2:
                    raise RuntimeError("UNBIND 后暂未重扫到设备，请再点一次连接")
                r1 = R1Session(dev2.device, log_cb=log)
                await r1.__aenter__()
                ssn = await r1.read_ssn()
                if not ssn:
                    raise RuntimeError("重连后读取 SSN 失败")
                ssid, pw = derive_wifi_credentials(ssn, ble_name=dev2.name)
                set_state(name=ssn.device_name or dev2.name, address=dev2.address, mtu=r1.mtu_size,
                          ssn=ssn.raw_ssn, bind=ssn.is_bind, wifi_ssid=ssid, wifi_pw=pw)
                hs = await r1.authenticate(raw_token, ssn.device_name, direct_token=direct_token)
                if not hs or not hs.ok:
                    raise RuntimeError(f"重新握手仍失败 status={hs.status if hs else '?'}")

            self.r1 = r1
            save_token_config(TOKEN_FILE, raw_token, direct_token, dev.address, ssn.device_name)
            log("握手成功，鉴权通过！凭证已写入 token.json")
            await r1.sync_time()
            await self.op_refresh()
            await self.op_list()
        except Exception:
            try:
                await r1.__aexit__(None, None, None)
            except Exception:
                pass
            self.r1 = None
            set_state(connected=False, ssn="", bind=None, battery=None, space_total=0, space_used=0, files=[], mtu=0)
            raise

    async def op_disconnect(self):
        self.cancel_dl = True
        if self.r1:
            await self.r1.__aexit__(None, None, None)
            self.r1 = None
        set_state(connected=False, usb=None, recording=False, progress=None, battery=None,
                  space_total=0, space_used=0, mtu=0, ssn="", bind=None)
        if not self._wifi_ready():
            set_state(files=[])
        log("蓝牙已断开连接")

    async def op_refresh(self):
        r1 = self._require_ble()
        batt = await r1.get_battery()
        space = await r1.get_space()
        if batt is not None:
            set_state(battery=batt)
        if space is not None:
            set_state(space_total=space[0], space_used=space[0] - space[1])
        s = snap()
        b_str = f"{s['battery']}%" if s["battery"] is not None else "未知"
        sp_str = f"{format_size(s['space_used'])} / {format_size(s['space_total'])}" if s["space_total"] else "未知"
        log(f"状态：电量={b_str}  存储={sp_str}")

    async def op_list(self):
        if self._wifi_ready():
            assert self.wifi_srv is not None
            files = await self.wifi_srv.list_files()
            set_state(files=files)
            log(f"[Wi-Fi] 读取到 {len(files)} 个录音文件")
            return
        r1 = self._require_ble()
        files = await r1.list_sessions()
        set_state(files=files)
        log(f"[BLE] 读取到 {len(files)} 个录音文件" + ("" if files else "（设备上暂无录音）"))

    async def op_usb(self, on: bool):
        r1 = self._require_ble()
        res = await r1.set_usb_mode(on)
        if not res:
            log("无 ENABLE_USB 回包，固件可能未响应")
            return
        result, usb_cfg, usbms = res
        set_state(usb=usbms)
        log(f"ENABLE_USB={1 if on else 0} result={result} usbConfig={usb_cfg} usbmsCtl={usbms}")
        if usbms == 1:
            log("U 盘模式已开启（注意：该模式下设备无法新录音）")
        else:
            log("U 盘模式已关闭，正常录音功能恢复")

    async def op_record(self, start: bool):
        r1 = self._require_ble()
        if start:
            if snap().get("usb") == 1:
                log("当前处于 U 盘模式，先自动关闭 U 盘模式...")
                await self.op_usb(False)
            await r1.sync_time()
            ok = await r1.start_recording()
            set_state(recording=ok)
            log("已开始录音" if ok else "未收到开始录音确认")
        else:
            await r1.stop_recording()
            set_state(recording=False)
            log("已结束录音，刷新文件列表...")
            await asyncio.sleep(0.7)
            await self.op_refresh()
            await self.op_list()

    async def _ensure_wifi_server(self, raw_token: str, direct_token: bool):
        if self.wifi_srv is None:
            def on_status(running: bool, authed: bool, peer: str):
                set_state(wifi_listening=running, wifi_authed=authed, wifi_peer=peer)
            self.wifi_srv = R1WifiServer(
                raw_token=raw_token,
                direct_token=direct_token,
                log_cb=log,
                status_cb=on_status,
            )
        else:
            self.wifi_srv.raw_token = raw_token
            self.wifi_srv.direct_token = direct_token
        await self.wifi_srv.start()

    async def op_wifi_open_and_listen(self, raw_token: str, direct_token: bool, with_ble: bool):
        if with_ble:
            r1 = self._require_ble()
            st = await r1.open_wifi()
            if st is None:
                raise RuntimeError("未收到 WIFI_OPEN 回包")
            if st != 0:
                raise RuntimeError(f"设备拒绝开启 Wi-Fi 热点 status={st}")
            s = snap()
            log(f"热点已开启！SSID={s['wifi_ssid']}  密码={s['wifi_pw']}")
        await self._ensure_wifi_server(raw_token, direct_token)
        log("请在电脑 Wi-Fi 列表连入设备热点，录音卡连入本机 8081 后将自动切换到高速下载通道！")

    async def op_wifi_stop(self):
        if self.wifi_srv:
            if self.wifi_srv.authenticated:
                log("发送关闭热点指令 (cmder=4)...")
                await self.wifi_srv.stop_device_wifi()
            await self.wifi_srv.stop()
            self.wifi_srv = None

    async def op_download(self, rf: RemoteFile):
        self.cancel_dl = False
        via_wifi = self._wifi_ready()
        mode = "Wi-Fi" if via_wifi else "BLE"
        log(f"[{mode}] 开始下载 session={rf.session_id} ({format_size(rf.file_size)})")
        last_pct = -10

        def on_prog(got, tot, kbps):
            nonlocal last_pct
            set_state(progress=(got, tot))
            pct = (got * 100 // tot) if tot else 100
            if pct >= last_pct + 20 or got == tot:
                last_pct = pct
                log(f"  [{mode}] {got}/{tot} ({pct}%)  {kbps:.1f} KB/s")

        if via_wifi:
            assert self.wifi_srv is not None
            saved, missing = await self.wifi_srv.download_file(
                rf, DOWNLOAD_DIR, progress_cb=on_prog, cancel_check=lambda: self.cancel_dl
            )
        else:
            r1 = self._require_ble()
            saved, missing = await r1.download_file(
                rf, DOWNLOAD_DIR, progress_cb=on_prog, cancel_check=lambda: self.cancel_dl
            )
        if saved:
            log(f"已保存 {saved}（缺失 {missing} B）")

    async def op_delete(self, rf: RemoteFile):
        if self._wifi_ready():
            assert self.wifi_srv is not None
            ok = await self.wifi_srv.delete_file(rf.session_id)
        else:
            r1 = self._require_ble()
            ok = await r1.delete_file(rf.session_id)
        log("删除指令已确认" if ok else "未收到删除回包，刷新核实")
        await self.op_list()


class App:
    def __init__(self, root: tk.Tk):
        self.root = root
        self.eng = Engine()
        self.last_files_sig = None
        cfg = load_token_config(TOKEN_FILE)
        self.v_token = tk.StringVar(value=cfg.get("raw_token") or DEFAULT_RAW_TOKEN)
        self.v_direct = tk.BooleanVar(value=bool(cfg.get("direct_token", False)))

        root.title("HaiEasy R1 抢救与恢复控制台（BLE + Wi-Fi 高速版）")
        root.geometry("980x820")
        root.minsize(860, 680)
        root.protocol("WM_DELETE_WINDOW", self.on_close)
        self._build()
        self.root.after(150, self._sync)

    def _build(self):
        pad = {"padx": 12, "pady": 6}

        # Token 栏
        tb = ttk.LabelFrame(self.root, text=" 凭证（首次只读探测不改写设备；接管后自动写入 token.json） ")
        tb.pack(fill="x", **pad)
        trow = ttk.Frame(tb)
        trow.pack(fill="x", padx=10, pady=6)
        ttk.Label(trow, text="Token:").pack(side="left")
        ttk.Entry(trow, textvariable=self.v_token, width=32).pack(side="left", padx=(6, 12))
        ttk.Checkbutton(trow, text="直接 16 字节（不做 MD5）", variable=self.v_direct).pack(side="left", padx=(0, 12))
        self.b_probe = ttk.Button(trow, text="只读探测", command=self.on_probe)
        self.b_probe.pack(side="right")

        # 设备信息
        box = ttk.LabelFrame(self.root, text=" 设备 ")
        box.pack(fill="x", padx=12, pady=(2, 6))
        grid = ttk.Frame(box)
        grid.pack(fill="x", padx=10, pady=6)
        self.v_name = tk.StringVar(value="—")
        self.v_addr = tk.StringVar(value="—")
        self.v_mtu = tk.StringVar(value="—")
        self.v_bind = tk.StringVar(value="—")
        self.v_batt = tk.StringVar(value="—")
        self.v_space = tk.StringVar(value="—")
        rows = [("设备名", self.v_name), ("地址", self.v_addr), ("MTU", self.v_mtu),
                ("绑定状态", self.v_bind), ("电量", self.v_batt), ("存储", self.v_space)]
        for i, (k, v) in enumerate(rows):
            r, c = divmod(i, 3)
            ttk.Label(grid, text=k, foreground="#666").grid(row=r, column=c * 2, sticky="w", padx=(0, 6), pady=3)
            ttk.Label(grid, textvariable=v, width=25).grid(row=r, column=c * 2 + 1, sticky="w", padx=(0, 18), pady=3)

        # 连接操作栏
        bar = ttk.Frame(self.root)
        bar.pack(fill="x", padx=12, pady=2)
        self.b_conn = ttk.Button(bar, text="连接设备", command=lambda: self.on_connect(False))
        self.b_unbind = ttk.Button(bar, text="解绑并接管 (慎用)", command=self.on_takeover_unbind)
        self.b_disc = ttk.Button(bar, text="断开蓝牙", command=self.on_disconnect)
        self.b_ref = ttk.Button(bar, text="刷新状态", command=self.on_refresh)
        self.b_list = ttk.Button(bar, text="刷新文件列表", command=self.on_list)
        for b in (self.b_conn, self.b_unbind, self.b_disc, self.b_ref, self.b_list):
            b.pack(side="left", padx=(0, 8))

        # Wi-Fi 高速传输面板
        wb = ttk.LabelFrame(self.root, text=" Wi-Fi 热点高速传输 (TCP 8081，适合批量/大文件导出) ")
        wb.pack(fill="x", padx=12, pady=(8, 0))
        wrow1 = ttk.Frame(wb)
        wrow1.pack(fill="x", padx=10, pady=(6, 4))
        self.b_wifi_open = ttk.Button(wrow1, text="BLE 开启热点并监听 8081", command=lambda: self.on_wifi_start(True))
        self.b_wifi_listen = ttk.Button(wrow1, text="仅监听 8081（已连热点用）", command=lambda: self.on_wifi_start(False))
        self.b_wifi_stop = ttk.Button(wrow1, text="关闭热点恢复蓝牙", command=self.on_wifi_stop)
        for b in (self.b_wifi_open, self.b_wifi_listen, self.b_wifi_stop):
            b.pack(side="left", padx=(0, 8))
        self.v_wifi_stat = tk.StringVar(value="Wi-Fi: 未启动")
        self.l_wifi_stat = ttk.Label(wrow1, textvariable=self.v_wifi_stat, foreground="#666")
        self.l_wifi_stat.pack(side="right")

        wrow2 = ttk.Frame(wb)
        wrow2.pack(fill="x", padx=10, pady=(0, 6))
        self.v_wifi_cred = tk.StringVar(value="热点名/密码会在读取设备 SSN 后自动显示")
        ttk.Label(wrow2, textvariable=self.v_wifi_cred, foreground="#444").pack(side="left")
        self.b_copy_pw = ttk.Button(wrow2, text="复制热点密码", command=self.on_copy_wifi_pw)
        self.b_copy_pw.pack(side="right")

        # U 盘与录音控制
        ctrl = ttk.LabelFrame(self.root, text=" 远程控制 & U 盘模式 ")
        ctrl.pack(fill="x", padx=12, pady=(8, 0))
        crow = ttk.Frame(ctrl)
        crow.pack(fill="x", padx=10, pady=6)
        self.b_usb_on = ttk.Button(crow, text="开启 U 盘模式", command=lambda: self.on_usb(True))
        self.b_usb_off = ttk.Button(crow, text="关闭 U 盘模式", command=lambda: self.on_usb(False))
        self.b_rec_start = ttk.Button(crow, text="开始录音", command=lambda: self.on_record(True))
        self.b_rec_stop = ttk.Button(crow, text="停止录音", command=lambda: self.on_record(False))
        for b in (self.b_usb_on, self.b_usb_off, self.b_rec_start, self.b_rec_stop):
            b.pack(side="left", padx=(0, 8))
        self.v_usb = tk.StringVar(value="U 盘状态: 未知")
        self.l_usb = ttk.Label(crow, textvariable=self.v_usb, foreground="#666")
        self.l_usb.pack(side="right")

        # 文件列表
        fb = ttk.LabelFrame(self.root, text=" 录音文件（Wi-Fi 连入后自动改走 Wi-Fi 高速通道） ")
        fb.pack(fill="both", expand=True, padx=12, pady=(8, 0))
        cols = ("idx", "ts", "size", "sid")
        self.tree = ttk.Treeview(fb, columns=cols, show="headings", height=7, selectmode="browse")
        for c, t, w, a in [("idx", "#", 45, "center"), ("ts", "录制时间", 220, "w"),
                           ("size", "大小", 110, "e"), ("sid", "sessionId", 140, "e")]:
            self.tree.heading(c, text=t)
            self.tree.column(c, width=w, anchor=a)
        sb = ttk.Scrollbar(fb, orient="vertical", command=self.tree.yview)
        self.tree.configure(yscrollcommand=sb.set)
        self.tree.pack(side="left", fill="both", expand=True, padx=(10, 0), pady=(6, 10))
        sb.pack(side="left", fill="y", pady=(6, 10), padx=(0, 10))
        self.tree.bind("<Double-1>", lambda _e: self.on_download())

        drow = ttk.Frame(fb)
        drow.pack(side="bottom", fill="x", padx=10, pady=(0, 8))
        self.b_dl = ttk.Button(drow, text="下载选中", command=self.on_download)
        self.b_dl_all = ttk.Button(drow, text="全部下载", command=self.on_download_all)
        self.b_del = ttk.Button(drow, text="删除选中", command=self.on_delete)
        self.b_open = ttk.Button(drow, text="打开下载目录", command=self.on_open_dir)
        for b in (self.b_dl, self.b_dl_all, self.b_del, self.b_open):
            b.pack(side="left", padx=(0, 8))
        self.pb = ttk.Progressbar(drow, length=180, mode="determinate", maximum=100)
        self.pb.pack(side="left", padx=(8, 8))
        self.v_prog = tk.StringVar(value="")
        ttk.Label(drow, textvariable=self.v_prog, foreground="#666").pack(side="left")

        # 日志
        lb = ttk.LabelFrame(self.root, text=" 日志 ")
        lb.pack(fill="both", expand=True, padx=12, pady=8)
        self.txt = tk.Text(lb, height=8, wrap="none", font=("Consolas", 9),
                           bg="#fbfbfc", fg="#222", relief="flat", borderwidth=0)
        lsb = ttk.Scrollbar(lb, orient="vertical", command=self.txt.yview)
        self.txt.configure(yscrollcommand=lsb.set)
        self.txt.pack(side="left", fill="both", expand=True, padx=(10, 0), pady=6)
        lsb.pack(side="left", fill="y", pady=6, padx=(0, 10))
        self.txt.tag_config("err", foreground="#c0392b")
        self.txt.tag_config("ok", foreground="#1e8449")
        self.txt.tag_config("warn", foreground="#b9770e")
        self.txt.tag_config("dim", foreground="#888")
        self.txt.configure(state="disabled")

        self.v_status = tk.StringVar(value="就绪")
        ttk.Label(self.root, textvariable=self.v_status, anchor="w", foreground="#444").pack(fill="x", padx=14, pady=(0, 8))

    def on_probe(self):
        self.eng.submit(lambda: self.eng.op_probe(self.v_token.get().strip(), self.v_direct.get()), "只读探测")

    def on_connect(self, allow_unbind: bool):
        self.eng.submit(lambda: self.eng.op_connect(self.v_token.get().strip(), self.v_direct.get(), allow_unbind=allow_unbind), "连接设备")

    def on_takeover_unbind(self):
        if messagebox.askyesno(
            "高危确认：强制解绑 (UNBIND)",
            "警告：发送 UNBIND (01 05 00 01) 解除旧账号绑定时，录音卡固件可能会出于隐私保护清空闪存内原有录音！\n\n"
            "如果卡内还有重要旧录音，请先点「取消」，尝试从原手机提取 Token。\n"
            "确定要强制解绑并用上方 Token 接管这台设备吗？",
        ):
            self.on_connect(allow_unbind=True)

    def on_disconnect(self):
        self.eng.submit(self.eng.op_disconnect, "断开蓝牙", cancel_prev=True)

    def on_refresh(self):
        self.eng.submit(self.eng.op_refresh, "刷新状态")

    def on_list(self):
        self.eng.submit(self.eng.op_list, "读取文件列表")

    def on_wifi_start(self, with_ble: bool):
        self.eng.submit(
            lambda: self.eng.op_wifi_open_and_listen(self.v_token.get().strip(), self.v_direct.get(), with_ble=with_ble),
            "开启 Wi-Fi 传输",
        )

    def on_wifi_stop(self):
        self.eng.submit(self.eng.op_wifi_stop, "关闭 Wi-Fi 热点")

    def on_copy_wifi_pw(self):
        pw = snap().get("wifi_pw") or ""
        if pw:
            self.root.clipboard_clear()
            self.root.clipboard_append(pw)
            log(f"已复制热点密码到剪贴板: {pw}")

    def on_usb(self, on: bool):
        self.eng.submit(lambda: self.eng.op_usb(on), "开启 U 盘模式" if on else "关闭 U 盘模式")

    def on_record(self, start: bool):
        self.eng.submit(lambda: self.eng.op_record(start), "开始录音" if start else "结束录音")

    def on_download(self):
        sel = self.tree.selection()
        if not sel:
            messagebox.showinfo("提示", "请先在列表里选中一个文件")
            return
        rf = snap()["files"][self.tree.index(sel[0])]
        self.eng.submit(lambda: self.eng.op_download(rf), f"下载 {rf.session_id}")

    def on_download_all(self):
        files = snap()["files"]
        if not files:
            messagebox.showinfo("提示", "列表为空，请先点「刷新文件列表」")
            return

        async def _all():
            for rf in files:
                if self.eng.cancel_dl:
                    break
                await self.eng.op_download(rf)

        self.eng.submit(_all, f"下载全部（{len(files)} 个）")

    def on_delete(self):
        sel = self.tree.selection()
        if not sel:
            messagebox.showinfo("提示", "请先选中待删除的文件")
            return
        rf = snap()["files"][self.tree.index(sel[0])]
        if messagebox.askyesno("确认删除", f"确定从 R1 设备中永久删除录音 {rf.display_time} ({format_size(rf.file_size)})？"):
            self.eng.submit(lambda: self.eng.op_delete(rf), f"删除 {rf.session_id}")

    def on_open_dir(self):
        DOWNLOAD_DIR.mkdir(parents=True, exist_ok=True)
        sys_name = platform.system()
        if sys_name == "Windows":
            os.startfile(str(DOWNLOAD_DIR))  # type: ignore[attr-defined]
        elif sys_name == "Darwin":
            subprocess.Popen(["open", str(DOWNLOAD_DIR)])
        else:
            subprocess.Popen(["xdg-open", str(DOWNLOAD_DIR)])

    def _drain_log(self):
        lines = []
        while True:
            try:
                lines.append(LOGQ.get_nowait())
            except queue.Empty:
                break
        if not lines:
            return
        self.txt.configure(state="normal")
        for m in lines:
            tag = ()
            if m.startswith("✖"):
                tag = ("err",)
            elif "握手成功" in m or "已保存" in m or "恢复" in m or "鉴权通过" in m:
                tag = ("ok",)
            elif "U 盘模式" in m or "UNBIND" in m or "停顿" in m:
                tag = ("warn",)
            elif m.startswith("■") or "超时" in m:
                tag = ("dim",)
            self.txt.insert("end", m + "\n", tag)
        self.txt.see("end")
        self.txt.configure(state="disabled")

    def _sync(self):
        s = snap()
        self._drain_log()

        self.v_name.set(s["name"] or "—")
        self.v_addr.set(s["address"] or "—")
        self.v_mtu.set(str(s["mtu"]) if s["mtu"] else "—")
        b = s["bind"]
        self.v_bind.set("—" if b is None else ("已绑定" if b != 0 else "未绑定 (0)"))
        self.v_batt.set("—" if s["battery"] is None else f"{s['battery']}%")
        self.v_space.set("—" if not s["space_total"] else f"{format_size(s['space_used'])} / {format_size(s['space_total'])}")
        u = s["usb"]
        self.v_usb.set("U 盘: 未知" if u is None else ("U 盘: 已开启（无法录音）" if u == 1 else "U 盘: 已关闭"))
        self.l_usb.configure(foreground="#b9770e" if u == 1 else "#1e8449" if u == 0 else "#666")

        if s["wifi_authed"]:
            self.v_wifi_stat.set(f"Wi-Fi: 已就绪 ({s['wifi_peer']})")
            self.l_wifi_stat.configure(foreground="#1e8449")
        elif s["wifi_listening"]:
            self.v_wifi_stat.set("Wi-Fi: 监听 8081 等待设备连入...")
            self.l_wifi_stat.configure(foreground="#b9770e")
        else:
            self.v_wifi_stat.set("Wi-Fi: 未启动")
            self.l_wifi_stat.configure(foreground="#666")

        if s["wifi_ssid"]:
            self.v_wifi_cred.set(f"热点 SSID: {s['wifi_ssid']}    密码: {s['wifi_pw']}")

        sig = tuple((f.session_id, f.file_size) for f in s["files"])
        if sig != self.last_files_sig:
            self.last_files_sig = sig
            self.tree.delete(*self.tree.get_children())
            for i, f in enumerate(s["files"], 1):
                self.tree.insert("", "end", values=(i, f.display_time, format_size(f.file_size), f.session_id))

        p = s["progress"]
        if p and p[1]:
            self.pb["value"] = p[0] * 100 / p[1]
            self.v_prog.set(f"{format_size(p[0])} / {format_size(p[1])}  {p[0] * 100 // p[1]}%")
        elif not s["busy"]:
            self.pb["value"] = 0
            self.v_prog.set("")

        conn, busy, wifi_ok = s["connected"], s["busy"], s["wifi_authed"]
        can_xfer = (conn or wifi_ok) and not busy
        for btn, en in (
            (self.b_probe, not conn and not busy),
            (self.b_conn, not conn and not busy),
            (self.b_unbind, not conn and not busy),
            (self.b_disc, conn),
            (self.b_ref, conn and not busy),
            (self.b_list, can_xfer),
            (self.b_wifi_open, conn and not busy),
            (self.b_wifi_listen, not busy),
            (self.b_wifi_stop, (s["wifi_listening"] or wifi_ok) and not busy),
            (self.b_copy_pw, bool(s["wifi_pw"])),
            (self.b_usb_on, conn and not busy),
            (self.b_usb_off, conn and not busy),
            (self.b_rec_start, conn and not busy),
            (self.b_rec_stop, conn and not busy),
            (self.b_dl, can_xfer),
            (self.b_dl_all, can_xfer and bool(s["files"])),
            (self.b_del, can_xfer),
        ):
            btn.state(["!disabled"] if en else ["disabled"])

        self.v_status.set(f"执行中: {s['task']}" if busy else (
            "Wi-Fi 高速通道已就绪" if wifi_ok else ("蓝牙已连接" if conn else "未连接")
        ))
        self.root.after(150, self._sync)

    def on_close(self):
        self.eng.shutdown()
        self.root.destroy()


def main():
    root = tk.Tk()
    try:
        style = ttk.Style()
        if "vista" in style.theme_names():
            style.theme_use("vista")
    except Exception:
        pass
    App(root)
    root.mainloop()


if __name__ == "__main__":
    main()
