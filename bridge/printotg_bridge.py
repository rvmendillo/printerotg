#!/usr/bin/env python3
"""PrinterOTG Bridge: share a USB-only printer with iPhones and iPads.

Runs on Windows, macOS, Linux or a Raspberry Pi that has the printer plugged
in by USB. It listens on TCP port 9100 (the JetDirect "raw" protocol) and
forwards each job byte-for-byte to the printer. The iOS app already renders
pages and encodes them as Epson ESC/P2 or PCL, so no printer driver is
needed on this computer.

It advertises itself over Bonjour as `_pdl-datastream._tcp` (so the app and
other raw-printing apps find it) when the optional `zeroconf` package is
installed:  pip install zeroconf

Usage:
    python3 printotg_bridge.py --list
    python3 printotg_bridge.py                       # first printer found
    python3 printotg_bridge.py --printer /dev/usb/lp0
    python3 printotg_bridge.py --printer "EPSON LX-310" --language escp2
"""
from __future__ import annotations

import argparse
import glob
import logging
import os
import platform
import socket
import socketserver
import subprocess
import sys
import threading
from typing import Callable, Optional

log = logging.getLogger("printotg")
DEFAULT_PORT = 9100
CHUNK = 64 * 1024
# A raw job ends when the client closes the connection. This idle limit stops
# a stalled client from holding the printer forever.
IDLE_TIMEOUT = 120


# --------------------------------------------------------------------------
# Printer back ends. Each takes a whole job as bytes.
# --------------------------------------------------------------------------

class Sink:
    name = "sink"

    def write_job(self, data: bytes) -> None:
        raise NotImplementedError


class DeviceFileSink(Sink):
    """Linux/Raspberry Pi kernel printer device, e.g. /dev/usb/lp0."""

    def __init__(self, path: str):
        self.path = path
        self.name = path

    def write_job(self, data: bytes) -> None:
        with open(self.path, "wb", buffering=0) as f:
            view = memoryview(data)
            while view:
                n = f.write(view[:CHUNK])
                if not n:
                    raise OSError("printer accepted no data")
                view = view[n:]


class CupsRawSink(Sink):
    """macOS and Linux CUPS queue, printed with no filtering (-o raw)."""

    def __init__(self, queue: str):
        self.queue = queue
        self.name = queue

    def write_job(self, data: bytes) -> None:
        subprocess.run(["lp", "-d", self.queue, "-o", "raw", "-t", "PrinterOTG"],
                       input=data, check=True, capture_output=True)


class WindowsRawSink(Sink):
    """Windows printer queue in RAW mode. Needs: pip install pywin32"""

    def __init__(self, queue: str):
        self.queue = queue
        self.name = queue

    def write_job(self, data: bytes) -> None:
        import win32print  # type: ignore

        h = win32print.OpenPrinter(self.queue)
        try:
            win32print.StartDocPrinter(h, 1, ("PrinterOTG", None, "RAW"))
            try:
                win32print.StartPagePrinter(h)
                win32print.WritePrinter(h, data)
                win32print.EndPagePrinter(h)
            finally:
                win32print.EndDocPrinter(h)
        finally:
            win32print.ClosePrinter(h)


class PyUsbSink(Sink):
    """Direct USB printer-class (class 7) bulk-out, for systems with no
    printer driver at all. Needs: pip install pyusb (and libusb)."""

    def __init__(self, vendor: int, product: int):
        self.vendor, self.product = vendor, product
        self.name = f"usb:{vendor:04x}:{product:04x}"

    def write_job(self, data: bytes) -> None:
        import usb.core  # type: ignore
        import usb.util  # type: ignore

        dev = usb.core.find(idVendor=self.vendor, idProduct=self.product)
        if dev is None:
            raise OSError(f"{self.name} not connected")
        cfg = dev.get_active_configuration()
        intf = usb.util.find_descriptor(cfg, bInterfaceClass=7)
        if intf is None:
            raise OSError(f"{self.name} has no printer interface")
        try:
            if dev.is_kernel_driver_active(intf.bInterfaceNumber):
                dev.detach_kernel_driver(intf.bInterfaceNumber)
        except (NotImplementedError, usb.core.USBError):
            pass
        ep = usb.util.find_descriptor(
            intf, custom_match=lambda e: usb.util.endpoint_direction(e.bEndpointAddress) == usb.util.ENDPOINT_OUT)
        if ep is None:
            raise OSError(f"{self.name} has no bulk OUT endpoint")
        for i in range(0, len(data), CHUNK):
            ep.write(data[i:i + CHUNK], timeout=60000)
        usb.util.dispose_resources(dev)


# --------------------------------------------------------------------------
# Printer discovery
# --------------------------------------------------------------------------

def list_printers() -> list[str]:
    system = platform.system()
    found: list[str] = []
    if system == "Linux":
        found += sorted(glob.glob("/dev/usb/lp*"))
    if system in ("Linux", "Darwin"):
        try:
            out = subprocess.run(["lpstat", "-e"], capture_output=True, text=True, timeout=10).stdout
            found += [line.strip() for line in out.splitlines() if line.strip()]
        except (OSError, subprocess.SubprocessError):
            pass
    if system == "Windows":
        try:
            import win32print  # type: ignore
            flags = win32print.PRINTER_ENUM_LOCAL | win32print.PRINTER_ENUM_CONNECTIONS
            found += [p[2] for p in win32print.EnumPrinters(flags)]
        except ImportError:
            log.warning("install pywin32 to list Windows printers")
    try:
        import usb.core  # type: ignore
        for d in usb.core.find(find_all=True):
            try:
                if any(i.bInterfaceClass == 7 for c in d for i in c):
                    found.append(f"usb:{d.idVendor:04x}:{d.idProduct:04x}")
            except Exception:  # noqa: BLE001 - some devices refuse descriptor reads
                continue
    except ImportError:
        pass
    return found


def make_sink(spec: str) -> Sink:
    if spec.startswith("usb:"):
        _, v, p = spec.split(":")
        return PyUsbSink(int(v, 16), int(p, 16))
    if spec.startswith("/dev/") or os.path.exists(spec):
        return DeviceFileSink(spec)
    if platform.system() == "Windows":
        return WindowsRawSink(spec)
    return CupsRawSink(spec)


# --------------------------------------------------------------------------
# Server
# --------------------------------------------------------------------------

class JobServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr, sink: Sink, on_job: Optional[Callable[[int], None]] = None):
        super().__init__(addr, JobHandler)
        self.sink = sink
        self.on_job = on_job
        # One job at a time reaches the printer; others wait their turn.
        self.printer_lock = threading.Lock()


class JobHandler(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        server: JobServer = self.server  # type: ignore[assignment]
        self.request.settimeout(IDLE_TIMEOUT)
        parts = []
        try:
            while True:
                chunk = self.request.recv(CHUNK)
                if not chunk:
                    break
                parts.append(chunk)
        except socket.timeout:
            log.warning("job from %s timed out; discarded", self.client_address[0])
            return
        data = b"".join(parts)
        if not data:
            return
        log.info("job from %s: %d bytes", self.client_address[0], len(data))
        with server.printer_lock:
            try:
                server.sink.write_job(data)
            except Exception as e:  # noqa: BLE001 - report and keep serving
                log.error("printing failed: %s", e)
                return
        if server.on_job:
            server.on_job(len(data))


def advertise(name: str, port: int, language: str):
    """Registers the Bonjour service. Returns a closer, or None without zeroconf."""
    try:
        from zeroconf import ServiceInfo, Zeroconf  # type: ignore
    except ImportError:
        log.warning("zeroconf not installed: the app will not find this bridge "
                    "automatically. Enter this computer's IP address in the app instead.")
        return None
    host = socket.gethostname()
    ip = _local_ip()
    pdl = "application/vnd.epson.escp2" if language == "escp2" else "application/vnd.hp-PCL"
    info = ServiceInfo(
        "_pdl-datastream._tcp.local.",
        f"{name} (PrinterOTG)._pdl-datastream._tcp.local.",
        addresses=[socket.inet_aton(ip)],
        port=port,
        properties={"txtvers": "1", "ty": name, "pdl": pdl, "printotg": language},
        server=f"{host}.local.",
    )
    zc = Zeroconf()
    zc.register_service(info)
    log.info("advertised on %s:%d as %r", ip, port, name)

    def close():
        zc.unregister_service(info)
        zc.close()
    return close


def _local_ip() -> str:
    # Route lookup only; no packet is sent.
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def main(argv: Optional[list[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Share a USB printer with the PrinterOTG iOS app.")
    ap.add_argument("--printer", help="device path, queue name or usb:VVVV:PPPP (default: first found)")
    ap.add_argument("--language", choices=["escp2", "pcl"], default="escp2",
                    help="what the printer understands; tells the app how to encode pages")
    ap.add_argument("--name", default=None, help="name shown on the iPhone")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--list", action="store_true", help="list printers and exit")
    args = ap.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")

    if args.list:
        for p in list_printers():
            print(p)
        return 0
    spec = args.printer or next(iter(list_printers()), None)
    if not spec:
        log.error("no printer found; plug it in or pass --printer")
        return 1
    sink = make_sink(spec)
    server = JobServer((args.bind, args.port), sink)
    closer = advertise(args.name or sink.name, args.port, args.language)
    log.info("forwarding port %d to %s", args.port, sink.name)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if closer:
            closer()
    return 0


if __name__ == "__main__":
    sys.exit(main())
