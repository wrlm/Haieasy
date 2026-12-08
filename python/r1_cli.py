"""HaiEasy AI Note / R1 Note 跨平台 BLE 抢救与恢复命令行工具。

安全原则：
1. 默认只做只读探测（probe），绝不自动发送 UNBIND / FILE_CLEAR / FACTORY_RESET；
2. 只有在用户明确传入 --yes-i-understand-unbind 且确认可能清空旧录音风险后，才执行 UNBIND 接管。
"""
from __future__ import annotations

import argparse
import asyncio
import sys
from pathlib import Path

from r1_core import (
    DEFAULT_RAW_TOKEN,
    R1Session,
    calc_product_code,
    derive_wifi_credentials,
    discover_r1_devices,
    format_size,
    load_token_config,
    save_token_config,
)
from r1_wifi import R1WifiServer, get_local_ipv4s

HERE = Path(__file__).resolve().parent
TOKEN_FILE = HERE / "token.json"
DEFAULT_OUT = HERE / "downloads"


async def pick_device(address: str | None, timeout: float = 8.0, show_all: bool = False):
    devs = await discover_r1_devices(timeout=timeout, show_all=show_all)
    if address:
        target = address.strip().upper()
        for d in devs:
            if d.address.upper() == target:
                return d
    for d in devs:
        if d.matched:
            return d
    return devs[0] if (show_all and devs) else None


def resolve_token(args) -> tuple[str, bool]:
    cfg = load_token_config(TOKEN_FILE)
    raw = getattr(args, "token", None) or cfg.get("raw_token") or DEFAULT_RAW_TOKEN
    direct = bool(getattr(args, "direct_token", False) or (not getattr(args, "token", None) and cfg.get("direct_token", False)))
    return raw, direct


async def cmd_scan(args) -> int:
    print(f"[*] 正在扫描蓝牙设备（{args.timeout}s）...")
    devs = await discover_r1_devices(timeout=args.timeout, show_all=args.all)
    if not devs:
        print("[!] 未发现匹配设备。请确认录音卡已开机且未同时被手机连接。")
        return 1
    for i, d in enumerate(devs, 1):
        tag = "匹配 R1" if d.matched else "其他"
        print(f"  [{i}] {d.address:<20} {d.name:<26} RSSI={d.rssi:<4} ({tag})")
    return 0


async def cmd_probe(args) -> int:
    dev = await pick_device(args.address, timeout=args.timeout)
    if not dev:
        print("[!] 未发现 R1 设备。")
        return 1
    raw_token, direct = resolve_token(args)
    print(f"[+] 找到设备: {dev.address} ({dev.name})")

    async with R1Session(dev.device) as r1:
        print(f"[+] 已连接, MTU={r1.mtu_size}")
        ssn = await r1.read_ssn()
        if not ssn:
            print("[!] 未收到 SSN 回包（step1 失败）。")
            return 2
        pc = calc_product_code(ssn.device_name)
        print(f"[+] SSN={ssn.raw_ssn!r}")
        print(f"    deviceName={ssn.device_name}  fw={ssn.ver_flag}{ssn.fw_version}  isBind={ssn.is_bind}  productCode={pc}")

        hs = await r1.authenticate(raw_token, ssn.device_name, direct_token=direct)
        if not hs:
            print("[!] 未收到第 2 步握手回包。")
            return 3
        print(f"[+] HANDSHAKE status={hs.status}  tz={hs.timezone}")
        if hs.ok:
            print("[OK] 当前 Token 鉴权通过！无需 UNBIND，可直接使用 list / download / usb / gui。")
            batt = await r1.get_battery()
            space = await r1.get_space()
            files = await r1.list_sessions()
            print(f"    电量={batt}%  存储={format_size(space[0]-space[1])}/{format_size(space[0]) if space else '?'}  文件数={len(files)}")
        else:
            print("[!] 鉴权未通过（设备当前绑定在其他 Token 上）。")
            print("    - 若卡内还有重要旧录音：请先从曾经绑定过此卡的旧手机提取 token，用 --token 重试；")
            print("    - 若设备彻底变砖或确认可以清空重绑：运行 python r1_cli.py takeover --yes-i-understand-unbind")
    return 0


async def cmd_takeover(args) -> int:
    dev = await pick_device(args.address, timeout=args.timeout)
    if not dev:
        print("[!] 未发现 R1 设备。")
        return 1
    raw_token, direct = resolve_token(args)

    # 先检查当前状态
    async with R1Session(dev.device) as r1:
        ssn = await r1.read_ssn()
        if not ssn:
            print("[!] 读取 SSN 失败。")
            return 2
        print(f"[+] deviceName={ssn.device_name}  isBind={ssn.is_bind}")
        hs = await r1.authenticate(raw_token, ssn.device_name, direct_token=direct)
        if hs and hs.ok:
            save_token_config(TOKEN_FILE, raw_token, direct, dev.address, ssn.device_name)
            print(f"[OK] 设备已接受当前 Token，已写入 {TOKEN_FILE}")
            return 0

        if not args.yes_i_understand_unbind:
            print("[!] 拒绝自动发送 UNBIND：强制解绑会断开蓝牙，且固件可能会清空设备内未备份的历史录音！")
            print("    请先确认卡内无重要未导出录音（或已尝试提取旧手机 Token），如确定执行请加参数：")
            print("    python r1_cli.py takeover --yes-i-understand-unbind")
            return 4

        print("[*] 正在发送 UNBIND (01 05 00 01) ...")
        await r1.send_unbind()

    # 必须断开重连，等待固件刷新 isBind=0
    print("[*] 等待设备重启广播并重新连接...")
    await asyncio.sleep(2.5)
    dev2 = await pick_device(dev.address, timeout=10.0)
    if not dev2:
        print("[!] 解绑后暂未重新扫描到设备，请确认设备未关机并重新执行 probe。")
        return 5

    async with R1Session(dev2.device) as r1:
        ssn2 = await r1.read_ssn()
        if not ssn2:
            print("[!] 重连读取 SSN 失败。")
            return 6
        print(f"[+] 重连后 isBind={ssn2.is_bind}")
        hs2 = await r1.authenticate(raw_token, ssn2.device_name, direct_token=direct)
        if hs2 and hs2.ok:
            await r1.sync_time()
            save_token_config(TOKEN_FILE, raw_token, direct, dev2.address, ssn2.device_name)
            print(f"[OK] 接管绑定成功！凭证已保存至 {TOKEN_FILE}")
            return 0
        print(f"[!] 重绑失败：status={hs2.status if hs2 else '?'}")
        return 7


async def _connect_ready(args):
    dev = await pick_device(args.address, timeout=args.timeout)
    if not dev:
        raise RuntimeError("未发现 R1 设备")
    raw_token, direct = resolve_token(args)
    r1 = R1Session(dev.device)
    await r1.__aenter__()
    try:
        ssn = await r1.read_ssn()
        if not ssn:
            raise RuntimeError("读取 SSN 失败")
        hs = await r1.authenticate(raw_token, ssn.device_name, direct_token=direct)
        if not hs or not hs.ok:
            raise RuntimeError(f"鉴权失败 status={hs.status if hs else '?'}（请检查 token.json 或运行 probe/takeover）")
        return r1, ssn
    except Exception:
        await r1.__aexit__(None, None, None)
        raise


async def cmd_list(args) -> int:
    r1, _ssn = await _connect_ready(args)
    async with r1:
        batt = await r1.get_battery()
        space = await r1.get_space()
        files = await r1.list_sessions()
        if space:
            print(f"[+] 电量: {batt}%  空间: {format_size(space[0]-space[1])} / {format_size(space[0])}")
        print(f"[+] 共 {len(files)} 个录音文件：")
        for idx, f in enumerate(files, 1):
            print(f"  [{idx}] sessionId={f.session_id}  时间={f.display_time}  大小={format_size(f.file_size)} ({f.file_size} B)")
    return 0


async def cmd_download(args) -> int:
    out_dir = Path(args.out).resolve()
    r1, _ssn = await _connect_ready(args)
    async with r1:
        files = await r1.list_sessions()
        if not files:
            print("[!] 设备上没有录音文件。")
            return 0
        if args.session is not None:
            targets = [f for f in files if f.session_id == args.session]
            if not targets:
                print(f"[!] 未找到 sessionId={args.session}")
                return 2
        elif args.all:
            targets = files
        else:
            targets = [files[0]]
            print(f"[*] 未指定 --session 或 --all，默认下载最新一条: {targets[0].session_id}")

        for f in targets:
            print(f"\n[*] 开始下载 session={f.session_id} ({format_size(f.file_size)}) ...")
            last_pct = -1

            def on_prog(got, tot, kbps):
                nonlocal last_pct
                pct = (got * 100 // tot) if tot else 100
                if pct >= last_pct + 10 or got == tot:
                    last_pct = pct
                    print(f"    {got}/{tot} ({pct}%)  {kbps:.1f} KB/s", flush=True)

            path, missing = await r1.download_file(f, out_dir, progress_cb=on_prog)
            print(f"[+] 已保存: {path}（缺失 {missing} B）")
    return 0


async def cmd_usb(args) -> int:
    enable = args.mode == "on"
    r1, _ssn = await _connect_ready(args)
    async with r1:
        res = await r1.set_usb_mode(enable)
        if not res:
            print("[!] 未收到 ENABLE_USB 回包。")
            return 2
        result, usb_cfg, usbms = res
        print(f"[+] ENABLE_USB result={result} usbConfig={usb_cfg} usbmsCtl={usbms}")
        if usbms == 1:
            print("[OK] U 盘模式已开启，可插 Type-C 数据线读取存储（注意：此状态下无法新录音）。")
        else:
            print("[OK] U 盘模式已关闭，正常录音功能已恢复。")
    return 0


async def cmd_record(args) -> int:
    r1, _ssn = await _connect_ready(args)
    async with r1:
        if args.action == "start":
            await r1.sync_time()
            ok = await r1.start_recording()
            print("[+] 已触发开始录音" if ok else "[!] 未收到开始录音确认（如开着 U 盘模式请先 usb off）")
        elif args.action == "stop":
            ok = await r1.stop_recording()
            print("[+] 已停止录音" if ok else "[!] 未收到停止录音回包")
        elif args.action == "clip":
            await r1.sync_time()
            if not await r1.start_recording():
                print("[!] 开始录音失败（确认未开 U 盘模式）")
                return 2
            print(f"[*] 录音中，等待 {args.seconds} 秒...")
            await asyncio.sleep(args.seconds)
            await r1.stop_recording()
            print("[+] 已结束录音")
    return 0


async def cmd_delete(args) -> int:
    if not args.yes:
        print("[!] 删除设备文件需加 --yes 确认。")
        return 2
    r1, _ssn = await _connect_ready(args)
    async with r1:
        ok = await r1.delete_file(args.session)
        print("[+] 设备已确认删除" if ok else "[!] 未收到删除回包，请运行 list 核实")
    return 0


async def cmd_wifi(args) -> int:
    raw_token, direct = resolve_token(args)
    if not args.no_ble:
        r1, ssn = await _connect_ready(args)
        async with r1:
            st = await r1.open_wifi()
            if st is None:
                print("[!] 未收到 WIFI_OPEN 回包，设备可能不支持或当前状态受限。")
                return 2
            if st != 0:
                print(f"[!] 设备拒绝开启热点 status={st}")
                return 3
            ssid, pw = derive_wifi_credentials(ssn)
            print("\n[+] 设备 Wi-Fi 热点已开启！")
            print(f"    热点名称 (SSID): {ssid}")
            print(f"    热点密码 (Pass): {pw}")
    else:
        print("\n[*] 已跳过 BLE 开启步骤（--no-ble），直接启动本地 WebSocket 监听...")

    srv = R1WifiServer(raw_token=raw_token, direct_token=direct, log_cb=lambda m: print(m, flush=True))
    await srv.start()
    print("\n[*] 请将电脑连入上述 Wi-Fi 热点（如弹出 Windows 防火墙提示，请允许 Python 访问网络）。")
    print(f"[*] 等待录音卡主动连接本机端口 {srv.port}（最长 {int(args.wait_wifi)} 秒）...")

    try:
        if not await srv.wait_ready(timeout=args.wait_wifi):
            print("[!] 超时未收到录音卡 Wi-Fi 握手。请检查电脑是否已连入热点、或放行 TCP 8081 防火墙。")
            return 4

        files = await srv.list_files()
        print(f"\n[+] Wi-Fi 读取到 {len(files)} 个录音文件：")
        for idx, f in enumerate(files, 1):
            print(f"  [{idx}] sessionId={f.session_id}  时间={f.display_time}  大小={format_size(f.file_size)}")

        if files and not args.list_only:
            out_dir = Path(args.out).resolve()
            if args.session is not None:
                targets = [f for f in files if f.session_id == args.session]
            elif args.all:
                targets = files
            else:
                targets = [files[0]]
                print(f"\n[*] 默认高速下载最新 1 条 ({targets[0].session_id})；传 --all 可全部下载。")

            for f in targets:
                print(f"\n[*] Wi-Fi 下载 session={f.session_id} ({format_size(f.file_size)}) ...")
                last_pct = -1

                def on_prog(got, tot, kbps):
                    nonlocal last_pct
                    pct = (got * 100 // tot) if tot else 100
                    if pct >= last_pct + 10 or got == tot:
                        last_pct = pct
                        print(f"    {got}/{tot} ({pct}%)  {kbps:.1f} KB/s", flush=True)

                path, missing = await srv.download_file(f, out_dir, progress_cb=on_prog)
                print(f"[+] 已保存: {path}（缺失 {missing} B）")

        if args.close_wifi:
            print("[*] 发送退出 Wi-Fi 热点指令 (cmder=4)...")
            await srv.stop_device_wifi()
    finally:
        await srv.stop()
    return 0


def build_parser():
    p = argparse.ArgumentParser(description="HaiEasy AI Note / R1 BLE 抢救与管理工具")
    p.add_argument("--address", help="指定蓝牙设备地址 / UUID（可选）")
    p.add_argument("--timeout", type=float, default=8.0, help="扫描超时秒数（默认 8s）")
    p.add_argument("--token", help="指定绑定/鉴权 Token（不传则读 token.json）")
    p.add_argument("--direct-token", action="store_true", help="直接使用 16 字节 Token（不做 MD5 转换）")

    sub = p.add_subparsers(dest="cmd", required=True)
    s_scan = sub.add_parser("scan", help="扫描附近的 R1 设备")
    s_scan.add_argument("--all", action="store_true", help="显示全部蓝牙设备")

    sub.add_parser("probe", help="只读探测 SSN、绑定状态及 Token 兼容性（安全只读）")

    s_tk = sub.add_parser("takeover", help="使用本地 Token 绑定/接管设备")
    s_tk.add_argument("--yes-i-understand-unbind", action="store_true", help="确认若已绑定旧 Token 时允许发送 UNBIND（可能清空设备录音）")

    sub.add_parser("list", help="查看设备电量、空间与录音列表")

    s_dl = sub.add_parser("download", help="通过 BLE 下载录音文件（MP3）")
    s_dl.add_argument("--session", type=int, help="指定下载的 sessionId")
    s_dl.add_argument("--all", action="store_true", help="下载全部录音")
    s_dl.add_argument("--out", default=str(DEFAULT_OUT), help="保存目录（默认 python/downloads）")

    s_usb = sub.add_parser("usb", help="开关设备 U 盘模式")
    s_usb.add_argument("mode", choices=["on", "off"], help="on=开启 U 盘模式, off=关闭")

    s_rec = sub.add_parser("record", help="远程控制设备录音")
    s_rec.add_argument("action", choices=["start", "stop", "clip"], help="start/stop/clip")
    s_rec.add_argument("--seconds", type=float, default=5.0, help="clip 模式录音时长（默认 5 秒）")

    s_del = sub.add_parser("delete", help="删除设备内指定录音")
    s_del.add_argument("--session", type=int, required=True, help="待删除的 sessionId")
    s_del.add_argument("--yes", action="store_true", help="确认删除")

    s_wifi = sub.add_parser("wifi", help="通过 BLE 开启设备热点并用 Wi-Fi WebSocket (8081) 高速下载")
    s_wifi.add_argument("--no-ble", action="store_true", help="跳过 BLE 开启步骤（已连上热点时直接监听 8081）")
    s_wifi.add_argument("--list-only", action="store_true", help="仅列出文件不下载")
    s_wifi.add_argument("--session", type=int, help="指定下载的 sessionId")
    s_wifi.add_argument("--all", action="store_true", help="下载全部录音")
    s_wifi.add_argument("--out", default=str(DEFAULT_OUT), help="保存目录（默认 python/downloads）")
    s_wifi.add_argument("--wait-wifi", type=float, default=120.0, help="等待设备连入 8081 超时秒数（默认 120s）")
    s_wifi.add_argument("--close-wifi", action="store_true", help="完成后发送指令关闭设备热点恢复蓝牙")
    return p


def main() -> int:
    args = build_parser().parse_args()
    dispatch = {
        "scan": cmd_scan,
        "probe": cmd_probe,
        "takeover": cmd_takeover,
        "list": cmd_list,
        "download": cmd_download,
        "usb": cmd_usb,
        "record": cmd_record,
        "delete": cmd_delete,
        "wifi": cmd_wifi,
    }
    return asyncio.run(dispatch[args.cmd](args))


if __name__ == "__main__":
    sys.exit(main())
