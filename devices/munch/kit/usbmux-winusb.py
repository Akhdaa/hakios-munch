#!/usr/bin/env python3
"""Read the paired munch RAM console through the Windows Apple USB driver."""
# Based on printlndarling/hakios-thyme c7511a7 (devices/thyme/tools/usbmux-winusb.py)
# Based on printlndarling/hakios-thyme 0ced500 (devices/thyme/tools/lockdown-usb.c)
import argparse
from contextlib import contextmanager, ExitStack
import ctypes as c
from ctypes.util import find_library
from datetime import datetime
import ipaddress
import os
from pathlib import Path
import re
import shutil
import sys
import time

HERE = Path(__file__).resolve().parent
GREETING = b"HakiOS munch USB syslog/1 "
MAX_RECORD = 4097  # One 4096-byte kernel line and its newline, before NUL.


class RelayError(Exception):
    pass


def load_library():
    if os.name == "nt":
        for name in ("libimobiledevice-1.0-6.dll", "libimobiledevice-1.0.dll", "imobiledevice.dll"):
            path = HERE / "bin" / name
            if not path.is_file():
                found = shutil.which(name)
                if not found:
                    continue
                path = Path(found).resolve()
            with os.add_dll_directory(str(path.parent)):
                return c.CDLL(str(path))
    else:
        name = find_library("imobiledevice-1.0")
        if name:
            return c.CDLL(name)
    raise RelayError("Install the libimobiledevice runtime and its dependencies in bin or on PATH.")


def bind_library(lib):
    handle = c.c_void_p
    strings = c.POINTER(c.c_char_p)
    signatures = {
        "idevice_get_device_list": [c.POINTER(strings), c.POINTER(c.c_int)],
        "idevice_device_list_free": [strings],
        "idevice_new": [c.POINTER(handle), c.c_char_p],
        "idevice_free": [handle],
        "idevice_connect": [handle, c.c_uint16, c.POINTER(handle)],
        "idevice_disconnect": [handle],
        "idevice_connection_send": [handle, c.c_void_p, c.c_uint32, c.POINTER(c.c_uint32)],
        "idevice_connection_receive_timeout": [handle, c.c_void_p, c.c_uint32, c.POINTER(c.c_uint32), c.c_uint],
        "syslog_relay_client_start_service": [handle, c.POINTER(handle), c.c_char_p],
        "syslog_relay_client_free": [handle],
        "syslog_relay_receive_with_timeout": [handle, c.c_void_p, c.c_uint32, c.POINTER(c.c_uint32), c.c_uint],
    }
    for name, signature in signatures.items():
        if hasattr(lib, name):
            getattr(lib, name).argtypes = signature


@contextmanager
def usb_stream(lib):
    with ExitStack() as cleanup:
        devices = c.POINTER(c.c_char_p)()
        count = c.c_int()
        if lib.idevice_get_device_list(c.byref(devices), c.byref(count)):
            raise RelayError("Cannot reach the local USB device service.")
        cleanup.callback(lib.idevice_device_list_free, devices)
        if count.value != 1:
            raise RelayError("Connect one munch USB device and check the Apple USB driver.")
        device, client = c.c_void_p(), c.c_void_p()
        if lib.idevice_new(c.byref(device), devices[0]):
            raise RelayError("The USB device disconnected.")
        cleanup.callback(lib.idevice_free, device)
        if lib.syslog_relay_client_start_service(device, c.byref(client), b"HakiOS get-log"):
            raise RelayError("Cannot start USB syslog. Check the RAM boot options and the Trust prompt.")
        cleanup.callback(lib.syslog_relay_client_free, client)
        buffer = c.create_string_buffer(8192)

        def receive():
            size = c.c_uint32()
            code = lib.syslog_relay_receive_with_timeout(client, buffer, len(buffer), c.byref(size), 250)
            if code not in (0, -4, -5):
                raise RelayError("USB log stream disconnected.")
            return buffer.raw[:size.value]
        yield receive


def records(receive, seconds):
    deadline = time.monotonic() + seconds
    pending = bytearray()
    while time.monotonic() < deadline:
        pending.extend(receive())
        while (end := pending.find(0)) >= 0:
            if end > MAX_RECORD or not pending[:end].endswith(b"\n"):
                raise RelayError("Invalid USB log record.")
            yield bytes(pending[:end - 1])
            del pending[:end + 1]
        if len(pending) > MAX_RECORD:
            raise RelayError("USB log record exceeds the limit.")


def wifi_address(record):
    if not record.startswith(GREETING):
        raise RelayError("The USB device did not announce the munch debug relay.")
    value = record[len(GREETING):]
    if value == b"-":
        return None
    try:
        return str(ipaddress.IPv4Address(value.decode("ascii")))
    except (ValueError, UnicodeError):
        raise RelayError("Invalid Wi-Fi address in the USB greeting.") from None


PRIVATE_LINE = re.compile(
    r"serial|ssid|\b(?:imei|imsi|iccid|msisdn|psk|password|passphrase|udid)\d*\b", re.I)
MAC = re.compile(r"(?<![\da-f])(?:[\da-f]{2}[:-]){5}[\da-f]{2}(?![\da-f])", re.I)
TOKEN = re.compile(
    r"""((?:apps_token|wifi_mac)\s*=\s*)(?:"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|\S*)""", re.I)


def hide_private(record):
    line = record.decode("utf-8", errors="replace").replace("\r", "")
    if PRIVATE_LINE.search(line):
        return "[private line omitted]"
    line = TOKEN.sub(r"\1<hidden>", line)
    line = MAC.sub("<hidden>", line)
    return re.sub(r"(?<!\d)(?:\d{15}|\d{19,20})(?!\d)", "<hidden>", line)


def capture(receive, seconds, directory, address_only=False):
    # Keep the same generator for the greeting and data coalesced with it.
    stream = records(receive, seconds)
    first = next(stream, None)
    if first is None:
        raise RelayError("No USB greeting. Check usb=3 usb_syslog=1 and the image profile.")
    address = wifi_address(first)
    if address_only:
        if not address:
            raise RelayError("The phone has no active Wi-Fi IPv4 address.")
        print(address)
        return
    if address:
        print("ADDRESS " + address, flush=True)
    output = None
    try:
        for record in stream:
            if output is None:
                directory.mkdir(exist_ok=True, parents=True)
                name = datetime.now().strftime("phone-usb-%Y%m%d-%H%M%S-%f.log")
                output = (directory / name).open("x", encoding="utf-8", newline="\n")
            output.write(hide_private(record) + "\n")
    finally:
        if output is not None:
            output.close()
            print("FILE " + name, flush=True)
    if output is None:
        raise RelayError("USB relay connected, but no complete kernel line arrived during capture.")


def push_ipas_usb(lib, token, paths, port=48620):
    if not hasattr(lib, "idevice_connect"):
        raise RelayError("The loaded libimobiledevice runtime lacks idevice_connect.")
    if not re.fullmatch(r"[0-9a-f]{32}", token):
        raise RelayError("Invalid session token format.")
    for p in paths:
        if not Path(p).is_file():
            raise RelayError(f"IPA not found: {p}")

    with ExitStack() as cleanup:
        devices = c.POINTER(c.c_char_p)()
        count = c.c_int()
        if lib.idevice_get_device_list(c.byref(devices), c.byref(count)):
            raise RelayError("Cannot reach the local USB device service.")
        cleanup.callback(lib.idevice_device_list_free, devices)
        if count.value != 1:
            raise RelayError("Connect one munch USB device with the Apple USB driver.")
        device, conn = c.c_void_p(), c.c_void_p()
        if lib.idevice_new(c.byref(device), devices[0]):
            raise RelayError("The USB device disconnected.")
        cleanup.callback(lib.idevice_free, device)
        if lib.idevice_connect(device, port, c.byref(conn)):
            raise RelayError(f"Cannot connect to phone port {port} over USB.")
        cleanup.callback(lib.idevice_disconnect, conn)

        buf = bytearray()

        def send_all(data):
            view = memoryview(data)
            sent = 0
            while sent < len(view):
                chunk = view[sent:sent + 65536].tobytes()
                wrote = c.c_uint32()
                rc = lib.idevice_connection_send(conn, chunk, len(chunk), c.byref(wrote))
                if rc != 0 or wrote.value == 0:
                    raise RelayError("USB transfer interrupted while sending data.")
                sent += wrote.value

        def read_line(timeout_ms=15000):
            deadline = time.monotonic() + timeout_ms / 1000.0
            rx = c.create_string_buffer(4096)
            while True:
                nl = buf.find(b"\n")
                if nl >= 0:
                    line = bytes(buf[:nl]).decode("utf-8", errors="replace").rstrip("\r")
                    del buf[:nl + 1]
                    return line
                if time.monotonic() >= deadline:
                    raise RelayError("Timed out waiting for response from phone over USB.")
                got = c.c_uint32()
                rc = lib.idevice_connection_receive_timeout(conn, rx, len(rx), c.byref(got), 500)
                if rc == 0 and got.value > 0:
                    buf.extend(rx.raw[:got.value])
                elif rc not in (0, -4, -5):
                    raise RelayError("USB connection closed by phone.")

        greeting = read_line(10000)
        if greeting != "hakios-apps 1":
            raise RelayError(f"Unexpected phone greeting over USB: {greeting}")
        send_all(f"TOKEN {token}\n".encode("ascii"))
        if read_line(10000) != "OK":
            raise RelayError("Phone rejected session token (rebooted since start.bat?).")

        installed = 0
        for item in paths:
            p = Path(item)
            size = p.stat().st_size
            print(f"USB: installing {p.name} ({size / 1048576:.1f} MiB)...", flush=True)
            send_all(f"FILE {size} {p.name}\n".encode("utf-8"))
            with p.open("rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    send_all(chunk)
            while True:
                line = read_line(300000)
                if line.startswith("| "):
                    print("  " + line[2:], flush=True)
                elif line == "DONE 1":
                    print("  Installed.", flush=True)
                    installed += 1
                    break
                elif line == "DONE 0":
                    print("  Installation failed on phone.", flush=True)
                    break
        send_all(b"END\n")
        print(f"USB: installed {installed} of {len(paths)} IPA files.", flush=True)
        return installed == len(paths)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--address", action="store_true", help="read only the current Wi-Fi address over USB")
    parser.add_argument("--seconds", type=int, default=10, choices=range(1, 301), metavar="1..300")
    parser.add_argument("--push-ipa", nargs="+", metavar=("TOKEN", "IPA"),
                        help="install one or more IPA files over USB (requires session token and libimobiledevice)")
    parser.add_argument("--port", type=int, default=48620, help="phone port for --push-ipa (default 48620)")
    args = parser.parse_args()
    try:
        lib = load_library()
        bind_library(lib)
        if args.push_ipa:
            if len(args.push_ipa) < 2:
                raise RelayError("--push-ipa requires TOKEN and at least one IPA path.")
            ok = push_ipas_usb(lib, args.push_ipa[0], args.push_ipa[1:], args.port)
            return 0 if ok else 1
        with usb_stream(lib) as receive:
            capture(receive, args.seconds, HERE / "logs", args.address)
    except RelayError as error:
        print("ERROR " + str(error), file=sys.stderr)
        return 1
    except (OSError, AttributeError):
        print("ERROR Cannot load the USB runtime or save the log. Check bin, Python architecture and logs permissions.",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
