#!/usr/bin/env python3
"""MacBook Built-in IMU -> Cemuhook DSU (UDP 1001) Bridge for MacNativeGames.

Reads the Apple Silicon SPU 6-axis IMU (Bosch BMI286/282 via AppleSPUHIDDevice)
as a normal non-root user (no sudo required) and serves standard Cemuhook DSU
packets over UDP (default 127.0.0.1:26760).
"""

from __future__ import annotations

import argparse
import ctypes
from ctypes import (
    CDLL,
    CFUNCTYPE,
    POINTER,
    byref,
    c_bool,
    c_char_p,
    c_double,
    c_int32,
    c_int64,
    c_long,
    c_uint8,
    c_uint32,
    c_ulong,
    c_void_p,
)
import math
import os
import random
import select
import signal
import socket
import struct
import sys
import threading
import time
import zlib

# ---------------------------------------------------------------------------
# Protocol Constants
# ---------------------------------------------------------------------------

DSU_MAGIC_SERVER = b"DSUS"
DSU_MAGIC_CLIENT = b"DSUC"
DSU_VERSION = 1001

MSG_TYPE_VERSION = 0x100000
MSG_TYPE_PORTS = 0x100001
MSG_TYPE_DATA = 0x100002

MAC_BYTES = b"\x02\x00\x00\x4d\x41\x43"  # 02:00:00:4D:41:43 ("MAC")


# ---------------------------------------------------------------------------
# Axis Mapper
# ---------------------------------------------------------------------------

class AxisMapper:
    """Maps a 3-tuple (x, y, z) using a spec like 'x,z,-y'."""

    _INDEX = {"x": 0, "y": 1, "z": 2}

    def __init__(self, spec: str):
        parts = [p.strip().lower() for p in spec.split(",")]
        if len(parts) != 3:
            raise ValueError(f"Axis spec must have 3 components, got: {spec!r}")
        mapping: list[tuple[int, float]] = []
        for p in parts:
            if not p:
                raise ValueError(f"Empty axis component in: {spec!r}")
            sign = 1.0
            if p[0] == "+":
                p = p[1:]
            elif p[0] == "-":
                sign = -1.0
                p = p[1:]
            if p not in self._INDEX:
                raise ValueError(f"Invalid axis {p!r} in spec {spec!r} (use x, y, z)")
            mapping.append((self._INDEX[p], sign))
        self.spec = spec
        self._mapping = tuple(mapping)

    def map(self, vec: tuple[float, float, float]) -> tuple[float, float, float]:
        (i0, s0), (i1, s1), (i2, s2) = self._mapping
        return (vec[i0] * s0, vec[i1] * s1, vec[i2] * s2)


def apply_gyro_deadzone(
    gyro: tuple[float, float, float], deadzone_deg: float
) -> tuple[float, float, float]:
    """Smooth magnitude deadzone without step jump at edge."""
    if deadzone_deg <= 0.0:
        return gyro
    gx, gy, gz = gyro
    rate = math.sqrt(gx * gx + gy * gy + gz * gz)
    if rate <= deadzone_deg:
        return (0.0, 0.0, 0.0)
    keep = (rate - deadzone_deg) / rate
    return (gx * keep, gy * keep, gz * keep)


# ---------------------------------------------------------------------------
# Cemuhook DSU Packet Helpers
# ---------------------------------------------------------------------------

def build_dsu_packet(server_id: int, event_type: int, payload: bytes) -> bytes:
    """Build a valid DSUS packet with IEEE CRC32."""
    length = 4 + len(payload)
    header = struct.pack("<4sHHII", DSU_MAGIC_SERVER, DSU_VERSION, length, 0, server_id)
    body = struct.pack("<I", event_type) + payload
    pkt = bytearray(header + body)
    crc = zlib.crc32(pkt) & 0xFFFFFFFF
    struct.pack_into("<I", pkt, 8, crc)
    return bytes(pkt)


def validate_dsuc_packet(data: bytes) -> tuple[int, int, bytes] | None:
    """Validate an incoming DSUC packet. Returns (client_id, event_type, payload) or None."""
    if len(data) < 20:
        return None
    magic, version, length, recv_crc, client_id = struct.unpack_from("<4sHHII", data, 0)
    if magic != DSU_MAGIC_CLIENT or version != DSU_VERSION:
        return None
    if len(data) < 16 + length or length < 4:
        return None
    check_buf = bytearray(data[: 16 + length])
    check_buf[8:12] = b"\x00\x00\x00\x00"
    calc_crc = zlib.crc32(check_buf) & 0xFFFFFFFF
    if calc_crc != recv_crc:
        return None
    (event_type,) = struct.unpack_from("<I", data, 16)
    payload = data[20 : 16 + length]
    return client_id, event_type, payload


def build_shared_slot_info(slot: int, active_slot: int) -> bytes:
    """Build the 11-byte shared controller info block."""
    if slot == active_slot:
        # state=2 (Connected), model=2 (Full Gyro), conn=1 (USB), battery=0x05 (Full)
        return struct.pack("<BBBB6sB", slot, 2, 2, 1, MAC_BYTES, 0x05)
    return struct.pack("<BBBB6sB", slot, 0, 0, 0, b"\x00" * 6, 0x00)


def build_version_packet(server_id: int) -> bytes:
    return build_dsu_packet(server_id, MSG_TYPE_VERSION, struct.pack("<H", DSU_VERSION))


def build_port_info_packet(server_id: int, slot: int, active_slot: int) -> bytes:
    shared = build_shared_slot_info(slot, active_slot)
    return build_dsu_packet(server_id, MSG_TYPE_PORTS, shared + b"\x00")


def build_data_packet(
    server_id: int,
    slot: int,
    packet_num: int,
    motion_ts_us: int,
    accel: tuple[float, float, float],
    gyro: tuple[float, float, float],
) -> bytes:
    """Build a 100-byte 0x100002 controller data packet with neutral sticks (128)."""
    shared = build_shared_slot_info(slot, slot)
    ax, ay, az = accel
    pitch, yaw, roll = gyro
    payload = (
        shared  # 11 bytes (offsets 20..30)
        + struct.pack(
            "<BIBBBBBBBB12s12sQ6f",
            1,  # connected = 1 (offset 31)
            packet_num & 0xFFFFFFFF,  # packet_num (32..35)
            0,  # buttons1 (36)
            0,  # buttons2 (37)
            0,  # home (38)
            0,  # touch_btn (39)
            128,  # lx neutral (40)
            128,  # ly neutral (41)
            128,  # rx neutral (42)
            128,  # ry neutral (43)
            b"\x00" * 12,  # 12 analog button bytes (44..55)
            b"\x00" * 12,  # touch1 (6B) + touch2 (6B) (56..67)
            motion_ts_us,  # uint64 microseconds (68..75)
            ax,
            ay,
            az,
            pitch,
            yaw,
            roll,  # 6 floats (76..99)
        )
    )
    return build_dsu_packet(server_id, MSG_TYPE_DATA, payload)


# ---------------------------------------------------------------------------
# Apple Silicon SPU IMU Reader (IOKit / CoreFoundation via ctypes)
# ---------------------------------------------------------------------------

class SPUIMUError(RuntimeError):
    """Raised when the MacBook SPU IMU cannot be opened or read."""


class _IOKitBindings:
    """Lazy-loaded arm64-safe CoreFoundation + IOKit ctypes bindings."""

    kCFStringEncodingUTF8 = 0x08000100
    kCFNumberSInt32Type = 3
    kCFNumberSInt64Type = 4

    REPORT_CALLBACK = CFUNCTYPE(
        None, c_void_p, c_int32, c_void_p, c_uint32, c_uint32, POINTER(c_uint8), c_long
    )

    def __init__(self):
        cf = CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        iokit = CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")

        cf.CFStringCreateWithCString.argtypes = [c_void_p, c_char_p, c_uint32]
        cf.CFStringCreateWithCString.restype = c_void_p
        cf.CFStringGetCString.argtypes = [c_void_p, c_char_p, c_long, c_uint32]
        cf.CFStringGetCString.restype = c_bool
        cf.CFGetTypeID.argtypes = [c_void_p]
        cf.CFGetTypeID.restype = c_ulong
        cf.CFStringGetTypeID.argtypes = []
        cf.CFStringGetTypeID.restype = c_ulong
        cf.CFNumberGetTypeID.argtypes = []
        cf.CFNumberGetTypeID.restype = c_ulong
        cf.CFNumberCreate.argtypes = [c_void_p, c_long, c_void_p]
        cf.CFNumberCreate.restype = c_void_p
        cf.CFNumberGetValue.argtypes = [c_void_p, c_long, c_void_p]
        cf.CFNumberGetValue.restype = c_bool
        cf.CFRelease.argtypes = [c_void_p]
        cf.CFRelease.restype = None
        cf.CFRunLoopGetCurrent.argtypes = []
        cf.CFRunLoopGetCurrent.restype = c_void_p
        cf.CFRunLoopRunInMode.argtypes = [c_void_p, c_double, c_uint8]
        cf.CFRunLoopRunInMode.restype = c_int32
        cf.CFRunLoopStop.argtypes = [c_void_p]
        cf.CFRunLoopStop.restype = None

        self.kCFRunLoopDefaultMode = c_void_p.in_dll(cf, "kCFRunLoopDefaultMode")

        iokit.IOServiceMatching.argtypes = [c_char_p]
        iokit.IOServiceMatching.restype = c_void_p
        iokit.IOServiceGetMatchingServices.argtypes = [c_uint32, c_void_p, POINTER(c_uint32)]
        iokit.IOServiceGetMatchingServices.restype = c_int32
        iokit.IOIteratorNext.argtypes = [c_uint32]
        iokit.IOIteratorNext.restype = c_uint32
        iokit.IOObjectRelease.argtypes = [c_uint32]
        iokit.IOObjectRelease.restype = c_int32
        iokit.IORegistryEntryCreateCFProperty.argtypes = [c_uint32, c_void_p, c_void_p, c_uint32]
        iokit.IORegistryEntryCreateCFProperty.restype = c_void_p
        iokit.IORegistryEntrySetCFProperty.argtypes = [c_uint32, c_void_p, c_void_p]
        iokit.IORegistryEntrySetCFProperty.restype = c_int32
        iokit.IORegistryEntryGetParentEntry.argtypes = [c_uint32, c_char_p, POINTER(c_uint32)]
        iokit.IORegistryEntryGetParentEntry.restype = c_int32
        iokit.IOHIDDeviceCreate.argtypes = [c_void_p, c_uint32]
        iokit.IOHIDDeviceCreate.restype = c_void_p
        iokit.IOHIDDeviceOpen.argtypes = [c_void_p, c_uint32]
        iokit.IOHIDDeviceOpen.restype = c_int32
        iokit.IOHIDDeviceClose.argtypes = [c_void_p, c_uint32]
        iokit.IOHIDDeviceClose.restype = c_int32
        iokit.IOHIDDeviceScheduleWithRunLoop.argtypes = [c_void_p, c_void_p, c_void_p]
        iokit.IOHIDDeviceScheduleWithRunLoop.restype = None
        iokit.IOHIDDeviceUnscheduleFromRunLoop.argtypes = [c_void_p, c_void_p, c_void_p]
        iokit.IOHIDDeviceUnscheduleFromRunLoop.restype = None
        iokit.IOHIDDeviceRegisterInputReportCallback.argtypes = [
            c_void_p,
            c_void_p,
            c_long,
            c_void_p,
            c_void_p,
        ]
        iokit.IOHIDDeviceRegisterInputReportCallback.restype = None

        self.cf = cf
        self.iokit = iokit

    def cfstr(self, s: str) -> c_void_p:
        return self.cf.CFStringCreateWithCString(
            None, s.encode("utf-8"), self.kCFStringEncodingUTF8
        )

    def cfnum_s32(self, val: int) -> c_void_p:
        v = c_int32(val)
        return self.cf.CFNumberCreate(None, self.kCFNumberSInt32Type, byref(v))

    def get_int_prop(self, entry: int, key: str) -> int | None:
        k = self.cfstr(key)
        ref = self.iokit.IORegistryEntryCreateCFProperty(entry, k, None, 0)
        self.cf.CFRelease(k)
        if not ref:
            return None
        try:
            if self.cf.CFGetTypeID(ref) == self.cf.CFNumberGetTypeID():
                v = c_int64(0)
                if self.cf.CFNumberGetValue(ref, self.kCFNumberSInt64Type, byref(v)):
                    return int(v.value)
            return None
        finally:
            self.cf.CFRelease(ref)

    def set_int_prop(self, entry: int, key: str, val: int) -> int:
        k = self.cfstr(key)
        n = self.cfnum_s32(val)
        kr = self.iokit.IORegistryEntrySetCFProperty(entry, k, n)
        self.cf.CFRelease(k)
        self.cf.CFRelease(n)
        return kr & 0xFFFFFFFF


class SPUIMUReader:
    """Streams live 6-axis accel (g) and gyro (deg/s) from AppleSPUHIDDevice without sudo."""

    def __init__(self, rate_hz: int = 200, accel_alpha: float = 0.25):
        self.rate_hz = max(20, min(800, rate_hz))
        self.report_interval_us = max(1250, min(50000, int(1_000_000 / self.rate_hz)))
        if not (0.0 < accel_alpha <= 1.0):
            raise ValueError(f"accel_alpha must be in (0, 1], got {accel_alpha}")
        self.accel_alpha = accel_alpha

        self._b = _IOKitBindings()
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._ready_event = threading.Event()
        self._start_error: Exception | None = None

        self._runloop: c_void_p | None = None
        self._thread: threading.Thread | None = None
        self._callbacks: list[object] = []
        self._buffers: list[object] = []

        self._accel: tuple[float, float, float] = (0.0, 0.0, 0.0)
        self._gyro_raw: tuple[float, float, float] = (0.0, 0.0, 0.0)
        self._gyro_bias: tuple[float, float, float] = (0.0, 0.0, 0.0)
        self._timestamp_us: int = 0
        self.accel_count: int = 0
        self.gyro_count: int = 0

    def start(self) -> None:
        self._thread = threading.Thread(target=self._run, name="SPUIMUReader", daemon=True)
        self._thread.start()
        if not self._ready_event.wait(timeout=5.0):
            raise SPUIMUError("Timed out waiting for SPUIMUReader initialization")
        if self._start_error is not None:
            raise self._start_error

    def stop(self) -> None:
        self._stop_event.set()
        if self._runloop:
            self._b.cf.CFRunLoopStop(self._runloop)
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=2.0)

    def calibrate(self, duration: float = 0.5) -> tuple[float, float, float]:
        """Estimate stationary gyroscope bias over `duration` seconds."""
        samples: list[tuple[float, float, float]] = []
        last_cnt = -1
        deadline = time.monotonic() + duration
        while time.monotonic() < deadline:
            with self._lock:
                cnt = self.gyro_count
                g = self._gyro_raw
            if cnt != last_cnt and cnt > 0:
                samples.append(g)
                last_cnt = cnt
            time.sleep(0.005)
        if samples:
            n = len(samples)
            bx = sum(s[0] for s in samples) / n
            by = sum(s[1] for s in samples) / n
            bz = sum(s[2] for s in samples) / n
            with self._lock:
                self._gyro_bias = (bx, by, bz)
        return self._gyro_bias

    def snapshot(self) -> tuple[tuple[float, float, float], tuple[float, float, float], int, int, int]:
        """Return (accel_g, gyro_deg_s, timestamp_us, accel_count, gyro_count)."""
        with self._lock:
            bx, by, bz = self._gyro_bias
            gx, gy, gz = self._gyro_raw
            return (
                self._accel,
                (gx - bx, gy - by, gz - bz),
                self._timestamp_us,
                self.accel_count,
                self.gyro_count,
            )

    def _wake_spu_drivers(self) -> None:
        b = self._b
        matching = b.iokit.IOServiceMatching(b"AppleSPUHIDDriver")
        it = c_uint32(0)
        kr = b.iokit.IOServiceGetMatchingServices(0, matching, byref(it))
        if kr != 0 or not it.value:
            return
        try:
            while True:
                drv = b.iokit.IOIteratorNext(it.value)
                if not drv:
                    break
                try:
                    up = b.get_int_prop(drv, "PrimaryUsagePage")
                    u = b.get_int_prop(drv, "PrimaryUsage")
                    if up is None or u is None:
                        parent = c_uint32(0)
                        if (
                            b.iokit.IORegistryEntryGetParentEntry(drv, b"IOService", byref(parent))
                            == 0
                            and parent.value
                        ):
                            if up is None:
                                up = b.get_int_prop(parent.value, "PrimaryUsagePage")
                            if u is None:
                                u = b.get_int_prop(parent.value, "PrimaryUsage")
                            b.iokit.IOObjectRelease(parent.value)
                    if up == 0xFF00 and u in (3, 9):
                        for prop_name, val in (
                            ("SensorPropertyReportingState", 1),
                            ("SensorPropertyPowerState", 1),
                            ("ReportInterval", self.report_interval_us),
                        ):
                            ret = b.set_int_prop(drv, prop_name, val)
                            if ret in (0xE00002C1, 0xE00002CD, 0xE00002E2):
                                raise SPUIMUError(
                                    f"Permission denied setting {prop_name} on AppleSPUHIDDriver "
                                    f"(IOReturn=0x{ret:08x})."
                                )
                finally:
                    b.iokit.IOObjectRelease(drv)
        finally:
            b.iokit.IOObjectRelease(it.value)

    def _find_imu_services(self) -> list[tuple[int, int]]:
        b = self._b
        matching = b.iokit.IOServiceMatching(b"AppleSPUHIDDevice")
        it = c_uint32(0)
        kr = b.iokit.IOServiceGetMatchingServices(0, matching, byref(it))
        if kr != 0 or not it.value:
            raise SPUIMUError(f"Failed to enumerate AppleSPUHIDDevice (IOReturn=0x{kr & 0xFFFFFFFF:08x})")
        found: list[tuple[int, int]] = []
        try:
            while True:
                svc = b.iokit.IOIteratorNext(it.value)
                if not svc:
                    break
                up = b.get_int_prop(svc, "PrimaryUsagePage")
                u = b.get_int_prop(svc, "PrimaryUsage")
                if up == 0xFF00 and u in (3, 9):
                    found.append((svc, u))
                else:
                    b.iokit.IOObjectRelease(svc)
        finally:
            b.iokit.IOObjectRelease(it.value)
        return found

    def _run(self) -> None:
        b = self._b
        opened_devs: list[c_void_p] = []
        services: list[tuple[int, int]] = []
        try:
            self._wake_spu_drivers()
            services = self._find_imu_services()
            usages_found = {u for _, u in services}
            if 3 not in usages_found or 9 not in usages_found:
                raise SPUIMUError(
                    f"Missing MacBook SPU IMU sensors (found usages={sorted(usages_found)}; need 3 and 9)."
                )

            self._runloop = b.cf.CFRunLoopGetCurrent()

            for svc, usage in services:
                dev = b.iokit.IOHIDDeviceCreate(None, svc)
                if not dev:
                    raise SPUIMUError(f"IOHIDDeviceCreate failed for usage {usage}")
                kr = b.iokit.IOHIDDeviceOpen(dev, 0) & 0xFFFFFFFF
                if kr != 0:
                    b.cf.CFRelease(dev)
                    if kr in (0xE00002C1, 0xE00002CD, 0xE00002E2):
                        raise SPUIMUError(
                            f"Permission denied opening HID device usage {usage} (IOReturn=0x{kr:08x})."
                        )
                    raise SPUIMUError(f"IOHIDDeviceOpen failed for usage {usage} (IOReturn=0x{kr:08x})")

                buf = (c_uint8 * 4096)()

                def make_cb(u_val: int):
                    def cb(ctx, res, sender, rtype, rid, report, rlen):
                        if rlen != 22:
                            return
                        raw = bytes(report[:22])
                        x, y, z = struct.unpack_from("<iii", raw, 6)
                        vec = (x / 65536.0, y / 65536.0, z / 65536.0)
                        ts_us = time.monotonic_ns() // 1000
                        with self._lock:
                            self._timestamp_us = ts_us
                            if u_val == 3:
                                if self.accel_count > 0 and self.accel_alpha < 1.0:
                                    a = self.accel_alpha
                                    ax0, ay0, az0 = self._accel
                                    self._accel = (
                                        ax0 + a * (vec[0] - ax0),
                                        ay0 + a * (vec[1] - ay0),
                                        az0 + a * (vec[2] - az0),
                                    )
                                else:
                                    self._accel = vec
                                self.accel_count += 1
                            elif u_val == 9:
                                self._gyro_raw = vec
                                self.gyro_count += 1

                    return b.REPORT_CALLBACK(cb)

                cb_obj = make_cb(usage)
                self._callbacks.append(cb_obj)
                self._buffers.append(buf)
                b.iokit.IOHIDDeviceRegisterInputReportCallback(dev, buf, 4096, cb_obj, None)
                b.iokit.IOHIDDeviceScheduleWithRunLoop(dev, self._runloop, b.kCFRunLoopDefaultMode)
                opened_devs.append(dev)

            self._ready_event.set()

            while not self._stop_event.is_set():
                b.cf.CFRunLoopRunInMode(b.kCFRunLoopDefaultMode, 0.1, 0)
        except Exception as exc:
            self._start_error = exc
            self._ready_event.set()
        finally:
            for dev in opened_devs:
                if self._runloop:
                    b.iokit.IOHIDDeviceUnscheduleFromRunLoop(dev, self._runloop, b.kCFRunLoopDefaultMode)
                b.iokit.IOHIDDeviceClose(dev, 0)
                b.cf.CFRelease(dev)
            for svc, _ in services:
                b.iokit.IOObjectRelease(svc)


# ---------------------------------------------------------------------------
# DSU UDP Server
# ---------------------------------------------------------------------------

class DSUServer:
    """Cemuhook DSU 1001 UDP server streaming IMU data to subscribed clients."""

    SUBSCRIPTION_TIMEOUT_S = 5.0

    def __init__(
        self,
        host: str,
        port: int,
        slot: int,
        rate_hz: int,
        imu: SPUIMUReader,
        accel_mapper: AxisMapper,
        gyro_mapper: AxisMapper,
        gyro_scale: float = 1.0,
        gyro_deadzone: float = 0.4,
        quiet: bool = False,
    ):
        self.host = host
        self.port = port
        self.slot = slot
        self.rate_hz = rate_hz
        self.imu = imu
        self.accel_mapper = accel_mapper
        self.gyro_mapper = gyro_mapper
        self.gyro_scale = gyro_scale
        self.gyro_deadzone = max(0.0, gyro_deadzone)
        self.quiet = quiet

        self.server_id = random.getrandbits(32)
        self._subscribers: dict[tuple[str, int], dict] = {}
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind((self.host, self.port))
        self._sock.setblocking(False)

    def close(self) -> None:
        self._sock.close()

    def _matches_active_slot(self, flags: int, req_slot: int, req_mac: bytes) -> bool:
        if flags == 0:
            return True
        if (flags & 0x01) and req_slot == self.slot:
            return True
        if (flags & 0x02) and req_mac == MAC_BYTES:
            return True
        return False

    def _handle_packet(self, data: bytes, addr: tuple[str, int], now: float) -> None:
        parsed = validate_dsuc_packet(data)
        if parsed is None:
            return
        _client_id, event_type, payload = parsed

        if event_type == MSG_TYPE_VERSION:
            self._sock.sendto(build_version_packet(self.server_id), addr)

        elif event_type == MSG_TYPE_PORTS:
            if len(payload) < 4:
                return
            (num_ports,) = struct.unpack_from("<i", payload, 0)
            num_ports = max(0, min(4, num_ports, len(payload) - 4))
            for i in range(num_ports):
                req_slot = payload[4 + i]
                if 0 <= req_slot <= 3:
                    self._sock.sendto(
                        build_port_info_packet(self.server_id, req_slot, self.slot), addr
                    )

        elif event_type == MSG_TYPE_DATA:
            if len(payload) < 8:
                return
            flags = payload[0]
            req_slot = payload[1]
            req_mac = payload[2:8]
            if not self._matches_active_slot(flags, req_slot, req_mac):
                return
            sub = self._subscribers.get(addr)
            if sub is None:
                sub = {"packet_num": 0, "last_ts_us": 0}
                self._subscribers[addr] = sub
            sub["expires"] = now + self.SUBSCRIPTION_TIMEOUT_S
            sub["flags"] = flags
            sub["req_slot"] = req_slot
            sub["req_mac"] = req_mac

            accel_raw, gyro_raw, _ts_us, a_cnt, g_cnt = self.imu.snapshot()
            if a_cnt > 0 and g_cnt > 0:
                self._send_data_to(addr, sub, accel_raw, gyro_raw)

    def _send_data_to(
        self,
        addr: tuple[str, int],
        sub: dict,
        accel_raw: tuple[float, float, float],
        gyro_raw: tuple[float, float, float],
    ) -> None:
        ax, ay, az = self.accel_mapper.map(accel_raw)
        gx, gy, gz = self.gyro_mapper.map(gyro_raw)
        if self.gyro_scale != 1.0:
            gx *= self.gyro_scale
            gy *= self.gyro_scale
            gz *= self.gyro_scale
        gx, gy, gz = apply_gyro_deadzone((gx, gy, gz), self.gyro_deadzone)
        # Stamp at send time for strictly monotonic low-jitter intervals.
        ts_us = max(time.monotonic_ns() // 1000, sub["last_ts_us"] + 1)
        sub["last_ts_us"] = ts_us
        pkt = build_data_packet(
            self.server_id,
            self.slot,
            sub["packet_num"],
            ts_us,
            (ax, ay, az),
            (gx, gy, gz),
        )
        sub["packet_num"] = (sub["packet_num"] + 1) & 0xFFFFFFFF
        self._sock.sendto(pkt, addr)

    def serve_forever(self, stop_event: threading.Event) -> None:
        interval = 1.0 / self.rate_hz
        next_send = time.monotonic()
        last_status = time.monotonic()
        last_imu_total = 0

        while not stop_event.is_set():
            now = time.monotonic()
            timeout = max(0.0, min(0.02, next_send - now))
            readable, _, _ = select.select([self._sock], [], [], timeout)
            now = time.monotonic()
            if readable:
                while True:
                    try:
                        data, addr = self._sock.recvfrom(2048)
                    except BlockingIOError:
                        break
                    self._handle_packet(data, addr, now)

            if now >= next_send:
                next_send += interval
                if now - next_send > interval * 4:
                    next_send = now + interval

                expired = [a for a, s in self._subscribers.items() if s["expires"] <= now]
                for a in expired:
                    del self._subscribers[a]

                if self._subscribers:
                    accel_raw, gyro_raw, _ts_us, a_cnt, g_cnt = self.imu.snapshot()
                    if a_cnt > 0 and g_cnt > 0:
                        for addr, sub in list(self._subscribers.items()):
                            self._send_data_to(addr, sub, accel_raw, gyro_raw)

            if not self.quiet and now - last_status >= 0.25:
                dt = now - last_status
                accel_raw, gyro_raw, _ts, a_cnt, g_cnt = self.imu.snapshot()
                imu_total = a_cnt + g_cnt
                imu_hz = (imu_total - last_imu_total) / (2.0 * dt) if dt > 0 else 0.0
                last_imu_total = imu_total
                last_status = now
                ax, ay, az = self.accel_mapper.map(accel_raw)
                gx, gy, gz = apply_gyro_deadzone(self.gyro_mapper.map(gyro_raw), self.gyro_deadzone)
                sys.stdout.write(
                    f"\r[DSU {self.host}:{self.port} slot={self.slot}] "
                    f"clients={len(self._subscribers)} imu~{imu_hz:5.1f}Hz | "
                    f"accel=({ax:+6.3f},{ay:+6.3f},{az:+6.3f})g "
                    f"gyro=({gx:+7.2f},{gy:+7.2f},{gz:+7.2f})deg/s   "
                )
                sys.stdout.flush()


# ---------------------------------------------------------------------------
# CLI Entry Point
# ---------------------------------------------------------------------------

def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Stream MacBook built-in SPU IMU as a Cemuhook DSU server (no sudo required)."
    )
    p.add_argument("--host", default="127.0.0.1", help="Bind IP (default: 127.0.0.1)")
    p.add_argument("--port", type=int, default=26760, help="Bind UDP port (default: 26760)")
    p.add_argument("--slot", type=int, default=0, choices=[0, 1, 2, 3], help="DSU slot 0..3 (default: 0)")
    p.add_argument("--rate", type=int, default=200, help="Stream & IMU target rate in Hz (default: 200)")
    p.add_argument(
        "--accel-axes",
        default="x,y,z",
        help="3-axis mapping for accel (default: x,y,z so flat MacBook -> z=-1g in GCMotion frame)",
    )
    p.add_argument(
        "--gyro-axes",
        default="x,z,-y",
        help="3-axis mapping for DSU pitch,yaw,roll (default: x,z,-y)",
    )
    p.add_argument("--gyro-scale", type=float, default=1.0, help="Gyro sensitivity multiplier (default: 1.0)")
    p.add_argument(
        "--gyro-deadzone",
        type=float,
        default=0.4,
        help="Smooth gyro deadzone in deg/s (default: 0.4, 0 to disable)",
    )
    p.add_argument(
        "--accel-smooth",
        type=float,
        default=0.25,
        help="Accelerometer EMA smoothing alpha in (0, 1] (default: 0.25, 1.0=raw)",
    )
    p.add_argument("--no-calibrate", action="store_true", help="Skip 0.5s stationary gyro bias calibration")
    p.add_argument("--quiet", action="store_true", help="Suppress live status line")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    accel_mapper = AxisMapper(args.accel_axes)
    gyro_mapper = AxisMapper(args.gyro_axes)

    imu = SPUIMUReader(rate_hz=args.rate, accel_alpha=args.accel_smooth)
    stop_event = threading.Event()

    def _on_signal(_signum, _frame):
        stop_event.set()

    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)

    try:
        imu.start()
        if not args.no_calibrate:
            if not args.quiet:
                print("Calibrating stationary gyro bias (0.5s)...", flush=True)
            bias = imu.calibrate(0.5)
            if not args.quiet:
                print(
                    f"Gyro bias: ({bias[0]:+.4f}, {bias[1]:+.4f}, {bias[2]:+.4f}) deg/s",
                    flush=True,
                )

        server = DSUServer(
            host=args.host,
            port=args.port,
            slot=args.slot,
            rate_hz=args.rate,
            imu=imu,
            accel_mapper=accel_mapper,
            gyro_mapper=gyro_mapper,
            gyro_scale=args.gyro_scale,
            gyro_deadzone=args.gyro_deadzone,
            quiet=args.quiet,
        )
    except SPUIMUError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        imu.stop()
        return 1
    except OSError as exc:
        print(f"Socket error binding {args.host}:{args.port}: {exc}", file=sys.stderr)
        imu.stop()
        return 1

    if not args.quiet:
        print(
            f"MacBook DSU server listening on {args.host}:{args.port} "
            f"(slot={args.slot}, rate={args.rate}Hz, uid={os.getuid()}, "
            f"accel={accel_mapper.spec}, gyro={gyro_mapper.spec})",
            flush=True,
        )
        print("Press Ctrl+C to stop.", flush=True)

    try:
        server.serve_forever(stop_event)
    finally:
        if not args.quiet:
            print("\nShutting down...", flush=True)
        server.close()
        imu.stop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
