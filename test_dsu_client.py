#!/usr/bin/env python3
"""Unit tests and live Cemuhook DSU client E2E verification for macbook_dsu.py."""

from __future__ import annotations

import argparse
import os
import random
import socket
import struct
import subprocess
import sys
import time
import unittest
import zlib

from macbook_dsu import (
    DSU_MAGIC_CLIENT,
    DSU_MAGIC_SERVER,
    DSU_VERSION,
    MSG_TYPE_DATA,
    MSG_TYPE_PORTS,
    MSG_TYPE_VERSION,
    AxisMapper,
    apply_gyro_deadzone,
    build_data_packet,
    build_port_info_packet,
    build_version_packet,
    validate_dsuc_packet,
)


class TimestampPacingChecker:
    """Verifies monotonic microsecond timestamps without duplicates or >5ms lead jitter."""

    def __init__(self):
        self.prev_remote_us: int | None = None
        self.prev_local_ns: int | None = None
        self.duplicates: int = 0
        self.jitter_anomalies: int = 0

    def check(self, remote_us: int, now_ns: int) -> None:
        if self.prev_remote_us is None or self.prev_local_ns is None:
            self.prev_remote_us = remote_us
            self.prev_local_ns = now_ns
            return
        dt_us = remote_us - self.prev_remote_us
        if dt_us <= 0:
            self.duplicates += 1
        elif dt_us >= 250_000:
            self.jitter_anomalies += 1
        else:
            remote_elapsed_ns = dt_us * 1000
            local_elapsed_ns = now_ns - self.prev_local_ns
            if remote_elapsed_ns - local_elapsed_ns > 5_000_000:
                self.jitter_anomalies += 1
        self.prev_remote_us = remote_us
        self.prev_local_ns = now_ns


def decode_gcmotion_frame(pkt: bytes) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    """Unpack DSU accel (ax, ay, az) and right-handed gyro (pitch, -roll, yaw)."""
    ax, ay, az, pitch, yaw, roll = struct.unpack_from("<6f", pkt, 76)
    return (ax, ay, az), (pitch, -roll, yaw)


def build_dsuc_packet(client_id: int, event_type: int, payload: bytes = b"") -> bytes:
    length = 4 + len(payload)
    header = struct.pack("<4sHHII", DSU_MAGIC_CLIENT, DSU_VERSION, length, 0, client_id)
    body = struct.pack("<I", event_type) + payload
    pkt = bytearray(header + body)
    crc = zlib.crc32(pkt) & 0xFFFFFFFF
    struct.pack_into("<I", pkt, 8, crc)
    return bytes(pkt)


def verify_dsus_packet(data: bytes) -> tuple[int, int, bytes]:
    assert len(data) >= 20, f"Packet too short: {len(data)}"
    magic, version, length, recv_crc, server_id = struct.unpack_from("<4sHHII", data, 0)
    assert magic == DSU_MAGIC_SERVER, f"Bad magic: {magic!r}"
    assert version == DSU_VERSION, f"Bad version: {version}"
    assert len(data) == 16 + length, f"Length mismatch: len={len(data)} vs 16+{length}"
    buf = bytearray(data)
    buf[8:12] = b"\x00\x00\x00\x00"
    calc_crc = zlib.crc32(buf) & 0xFFFFFFFF
    assert calc_crc == recv_crc, f"CRC32 mismatch: calc=0x{calc_crc:08x} recv=0x{recv_crc:08x}"
    (event_type,) = struct.unpack_from("<I", data, 16)
    return server_id, event_type, data[20:]


class TestDSUProtocolAndMapper(unittest.TestCase):
    def test_axis_mapper(self):
        m = AxisMapper("x,z,-y")
        self.assertEqual(m.map((1.0, 2.0, -3.0)), (1.0, -3.0, -2.0))
        m2 = AxisMapper("-z,+x,y")
        self.assertEqual(m2.map((1.0, 2.0, 3.0)), (-3.0, 1.0, 2.0))
        with self.assertRaises(ValueError):
            AxisMapper("x,y")
        with self.assertRaises(ValueError):
            AxisMapper("x,y,w")

    def test_version_packet(self):
        pkt = build_version_packet(0x12345678)
        self.assertEqual(len(pkt), 22)
        sid, etype, payload = verify_dsus_packet(pkt)
        self.assertEqual(sid, 0x12345678)
        self.assertEqual(etype, MSG_TYPE_VERSION)
        (ver,) = struct.unpack_from("<H", payload, 0)
        self.assertEqual(ver, 1001)

    def test_port_info_packet(self):
        pkt_conn = build_port_info_packet(1, slot=0, active_slot=0)
        self.assertEqual(len(pkt_conn), 32)
        _, etype, payload = verify_dsus_packet(pkt_conn)
        self.assertEqual(etype, MSG_TYPE_PORTS)
        self.assertEqual(payload[0], 0)  # slot 0
        self.assertEqual(payload[1], 2)  # state connected
        self.assertEqual(payload[2], 2)  # model full gyro
        self.assertEqual(payload[3], 1)  # conn USB

        pkt_disc = build_port_info_packet(1, slot=2, active_slot=0)
        self.assertEqual(len(pkt_disc), 32)
        _, _, payload2 = verify_dsus_packet(pkt_disc)
        self.assertEqual(payload2[0], 2)
        self.assertEqual(payload2[1], 0)  # disconnected

    def test_data_packet_100_bytes(self):
        pkt = build_data_packet(
            server_id=42,
            slot=0,
            packet_num=7,
            motion_ts_us=123456789,
            accel=(0.01, -1.0, 0.02),
            gyro=(1.5, -2.5, 3.5),
        )
        self.assertEqual(len(pkt), 100)
        _, etype, _ = verify_dsus_packet(pkt)
        self.assertEqual(etype, MSG_TYPE_DATA)
        # Check exact offsets per Cemuhook DSU spec
        self.assertEqual(pkt[31], 1)  # connected
        self.assertEqual(struct.unpack_from("<I", pkt, 32)[0], 7)
        self.assertEqual(tuple(pkt[40:44]), (128, 128, 128, 128))  # neutral sticks
        self.assertEqual(struct.unpack_from("<Q", pkt, 68)[0], 123456789)
        ax, ay, az, pitch, yaw, roll = struct.unpack_from("<6f", pkt, 76)
        self.assertAlmostEqual(ax, 0.01, places=5)
        self.assertAlmostEqual(ay, -1.0, places=5)
        self.assertAlmostEqual(az, 0.02, places=5)
        self.assertAlmostEqual(pitch, 1.5, places=5)
        self.assertAlmostEqual(yaw, -2.5, places=5)
        self.assertAlmostEqual(roll, 3.5, places=5)

    def test_validate_dsuc_packet(self):
        req = build_dsuc_packet(99, MSG_TYPE_PORTS, struct.pack("<i4B", 4, 0, 1, 2, 3))
        parsed = validate_dsuc_packet(req)
        self.assertIsNotNone(parsed)
        cid, etype, payload = parsed
        self.assertEqual(cid, 99)
        self.assertEqual(etype, MSG_TYPE_PORTS)
        self.assertEqual(len(payload), 8)

        # Corrupt CRC
        bad = bytearray(req)
        bad[8] ^= 0xFF
        self.assertIsNone(validate_dsuc_packet(bytes(bad)))

    def test_default_gcmotion_frame_and_deadzone(self):
        accel_mapper = AxisMapper("x,y,z")
        gyro_mapper = AxisMapper("x,z,-y")
        # Flat MacBook: accel=(0, 0, -1), gyro=(1.0, 2.0, 3.0)
        pkt = build_data_packet(
            server_id=1,
            slot=0,
            packet_num=0,
            motion_ts_us=1000,
            accel=accel_mapper.map((0.0, 0.0, -1.0)),
            gyro=gyro_mapper.map((1.0, 2.0, 3.0)),
        )
        acc, gyro = decode_gcmotion_frame(pkt)
        self.assertEqual(acc, (0.0, 0.0, -1.0))
        self.assertEqual(gyro, (1.0, 2.0, 3.0))

        self.assertEqual(apply_gyro_deadzone((0.1, -0.1, 0.1), 0.4), (0.0, 0.0, 0.0))
        gx, gy, gz = apply_gyro_deadzone((3.0, 4.0, 0.0), 1.0)  # norm=5 -> keep=(5-1)/5=0.8
        self.assertAlmostEqual(gx, 2.4, places=5)
        self.assertAlmostEqual(gy, 3.2, places=5)
        self.assertAlmostEqual(gz, 0.0, places=5)


def run_live_e2e(host: str, port: int, duration: float) -> int:
    client_id = random.getrandbits(32)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(1.0)
    addr = (host, port)

    try:
        # 1. Version check (0x100000)
        sock.sendto(build_dsuc_packet(client_id, MSG_TYPE_VERSION), addr)
        data, _ = sock.recvfrom(2048)
        _, etype, payload = verify_dsus_packet(data)
        assert etype == MSG_TYPE_VERSION, f"Expected 0x100000, got 0x{etype:x}"
        (ver,) = struct.unpack_from("<H", payload, 0)
        assert ver == 1001, f"Expected version 1001, got {ver}"
        print(f"[PASS] 0x100000 Version reply: {ver} (len={len(data)})")

        # 2. Port info check (0x100001) for slots 0..3
        sock.sendto(
            build_dsuc_packet(client_id, MSG_TYPE_PORTS, struct.pack("<i4B", 4, 0, 1, 2, 3)),
            addr,
        )
        slot_states = {}
        for _ in range(4):
            data, _ = sock.recvfrom(2048)
            _, etype, payload = verify_dsus_packet(data)
            assert etype == MSG_TYPE_PORTS, f"Expected 0x100001, got 0x{etype:x}"
            slot_states[payload[0]] = payload[1]
        assert slot_states.get(0) == 2, f"Expected slot 0 connected (2), got {slot_states}"
        for s in (1, 2, 3):
            assert slot_states.get(s) == 0, f"Expected slot {s} disconnected (0), got {slot_states}"
        print(f"[PASS] 0x100001 Port info: {slot_states}")

        # 3. Data subscription (0x100002)
        sub_payload = struct.pack("<BB6s", 0x01, 0, b"\x00" * 6)  # flags=slot-based, slot=0
        sock.sendto(build_dsuc_packet(client_id, MSG_TYPE_DATA, sub_payload), addr)

        packets = []
        last_pkt_num = -1
        pacing = TimestampPacingChecker()
        t0 = time.monotonic()
        while time.monotonic() - t0 < duration:
            try:
                data, _ = sock.recvfrom(2048)
            except socket.timeout:
                continue
            _, etype, _ = verify_dsus_packet(data)
            if etype != MSG_TYPE_DATA:
                continue
            assert len(data) == 100, f"Expected 100-byte data packet, got {len(data)}"
            (pkt_num,) = struct.unpack_from("<I", data, 32)
            assert pkt_num > last_pkt_num, f"Non-increasing packet_num: {pkt_num} <= {last_pkt_num}"
            last_pkt_num = pkt_num
            assert tuple(data[40:44]) == (128, 128, 128, 128), f"Non-neutral sticks: {tuple(data[40:44])}"
            (ts_us,) = struct.unpack_from("<Q", data, 68)
            assert ts_us > 0, "Expected non-zero motion timestamp"
            pacing.check(ts_us, time.monotonic_ns())
            acc_gc, gyro_gc = decode_gcmotion_frame(data)
            packets.append((ts_us, acc_gc, gyro_gc))

        elapsed = time.monotonic() - t0
        hz = len(packets) / elapsed if elapsed > 0 else 0.0
        assert len(packets) > 50, f"Too few DSU packets received in {duration}s: {len(packets)}"
        assert pacing.jitter_anomalies == 0, f"Expected 0 timestamp pacing anomalies, got {pacing.jitter_anomalies}"
        assert pacing.duplicates == 0, f"Expected 0 duplicate/non-monotonic timestamps, got {pacing.duplicates}"
        sample_ts, sample_acc, sample_gyro = packets[-1]
        assert abs(sample_acc[0]) < 0.15 and abs(sample_acc[1]) < 0.15 and -1.15 < sample_acc[2] < -0.85, (
            f"Expected flat MacBook GCMotion gravity near (0, 0, -1)g, got {sample_acc}"
        )
        assert max(abs(v) for v in sample_gyro) < 2.0, f"Expected near-stationary gyro < 2 deg/s, got {sample_gyro}"
        print(
            f"[PASS] 0x100002 Live stream: {len(packets)} packets in {elapsed:.2f}s (~{hz:.1f} Hz), "
            f"jitter_anomalies={pacing.jitter_anomalies}, duplicates={pacing.duplicates}"
        )
        print(
            f"       Latest GCMotion frame: ts={sample_ts}us, "
            f"accel=({sample_acc[0]:+.4f}, {sample_acc[1]:+.4f}, {sample_acc[2]:+.4f})g, "
            f"gyro=({sample_gyro[0]:+.4f}, {sample_gyro[1]:+.4f}, {sample_gyro[2]:+.4f})deg/s"
        )
        return 0
    finally:
        sock.close()


def main() -> int:
    p = argparse.ArgumentParser(description="Test macbook_dsu.py protocol and live server.")
    p.add_argument("--live", action="store_true", help="Connect to an already-running DSU server")
    p.add_argument(
        "--spawn-server",
        action="store_true",
        help="Spawn macbook_dsu.py temporarily on --port, run E2E test, and stop it",
    )
    p.add_argument(
        "--spawn-bin",
        default="",
        help="Spawn compiled MacBookDSU binary with --headless on --port, run E2E test, and stop it",
    )
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=26761)
    p.add_argument("--duration", type=float, default=1.5)
    args, remaining = p.parse_known_args()

    if args.spawn_server or args.spawn_bin:
        if args.spawn_bin:
            cmd = [args.spawn_bin, "--headless", "--host", args.host, "--port", str(args.port)]
        else:
            script_dir = os.path.dirname(os.path.abspath(__file__))
            server_path = os.path.join(script_dir, "macbook_dsu.py")
            cmd = [sys.executable, server_path, "--host", args.host, "--port", str(args.port), "--quiet"]
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            # Wait up to 5s for server readiness (includes 0.5s calibration)
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.settimeout(0.2)
            ready = False
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    out, err = proc.communicate()
                    print(f"Server exited early (code={proc.returncode}):\n{out}\n{err}", file=sys.stderr)
                    return 1
                try:
                    sock.sendto(build_dsuc_packet(1, MSG_TYPE_VERSION), (args.host, args.port))
                    data, _ = sock.recvfrom(2048)
                    verify_dsus_packet(data)
                    ready = True
                    break
                except (socket.timeout, OSError):
                    time.sleep(0.1)
            sock.close()
            if not ready:
                print("Timed out waiting for DSU server to respond", file=sys.stderr)
                return 1
            return run_live_e2e(args.host, args.port, args.duration)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

    if args.live:
        return run_live_e2e(args.host, args.port, args.duration)

    suite = unittest.defaultTestLoader.loadTestsFromTestCase(TestDSUProtocolAndMapper)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
