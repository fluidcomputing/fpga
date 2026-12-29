#!/usr/bin/env python3
"""
Live Silicon Verification Script for the Canonical 256-Bit Reactive FLUID Fabric
on Tang Primer 20K (GW2A-LV18PG256C8/I7).

Usage:
  python3 scripts/test_reactive_silicon.py --port /dev/ttyUSB1
"""

import argparse
import struct
import time
import serial

PE_RALU0    = 0x1000
PE_RBRANCH0 = 0x2000
PE_RMEM0    = 0x3000
PE_RWAIT0   = 0x7100
PE_CAPMINT  = 0xB000
PE_SINK     = 0xFFFF

TTYPE_NULL     = 0x00
TTYPE_UINT64   = 0x02
TTYPE_PTR      = 0x04
TTYPE_CAP_RESP = 0x07
TTYPE_ERROR    = 0x08

FLAGS_DATA = 0x10
FLAGS_INV  = 0x51
FLAGS_PULL = 0x91
FLAGS_DROP = 0xD1

ERR_INVALID_CAP   = 0x01
ERR_RIGHTS_DENIED = 0x02
ERR_OUT_OF_BOUNDS = 0x03


def pack_token(dest, port, ttype, req_id, flags, epoch, val, cap_tail=b"\x00" * 16):
    assert len(cap_tail) == 16
    return struct.pack(">HBBBBHQ", dest, port, ttype, req_id, flags, epoch, val) + cap_tail


def unpack_token(raw):
    assert len(raw) == 32
    dest, port, ttype, req_id, flags, epoch, val = struct.unpack(">HBBBBHQ", raw[:16])
    return {
        "dest": dest,
        "port": port,
        "ttype": ttype,
        "req_id": req_id,
        "flags": flags,
        "epoch": epoch,
        "val": val,
        "cap_tail": raw[16:],
    }


def soft_reset(ser):
    ser.reset_input_buffer()
    ser.write(b"\xA7")
    ser.flush()
    ack = ser.read(1)
    assert ack == b"\x5C", f"Expected reset ack 0x5C, got {ack!r}"


def send_token(ser, tok_bytes):
    ser.write(b"\xA5" + tok_bytes)
    ser.flush()


def recv_token(ser, timeout=1.5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        b = ser.read(1)
        if b == b"\x5A":
            raw = ser.read(32)
            assert len(raw) == 32, f"Truncated token ({len(raw)} B)"
            return unpack_token(raw)
    raise TimeoutError("Timed out waiting for SINK token (0x5A)")


def read_telemetry(ser):
    ser.write(b"\xA6")
    ser.flush()
    hdr = ser.read(1)
    assert hdr == b"\x5B", f"Expected telemetry header 0x5B, got {hdr!r}"
    raw = ser.read(16)
    assert len(raw) == 16, f"Truncated telemetry ({len(raw)} B)"
    hops, stale, inv, cancel, commits, rollbacks, retracts = struct.unpack(">IHHHHHH", raw)
    return {
        "hops": hops,
        "stale_rej": stale,
        "inv_cnt": inv,
        "cancel_cnt": cancel,
        "sb_commits": commits,
        "sb_rollbacks": rollbacks,
        "branch_retracts": retracts,
    }


def main():
    parser = argparse.ArgumentParser(description="Live silicon verification for Reactive FLUID on Tang Primer 20K")
    parser.add_argument("--port", default="/dev/ttyUSB1", help="UART serial device path (default: /dev/ttyUSB1)")
    parser.add_argument("--baud", type=int, default=115200, help="UART baud rate (default: 115200)")
    args = parser.parse_args()

    print(f"=== Live Tang Primer 20K Silicon Verification ({args.port} @ {args.baud}) ===")
    ser = serial.Serial(args.port, args.baud, timeout=0.5)
    time.sleep(0.1)

    soft_reset(ser)
    print("[PASS] T0: Soft-reset handshake (0xA7 -> 0x5C) OK")

    # T1: Unminted / forged capability rejected with ERR_INVALID_CAP & zeroed [127:0]
    forged_tail = struct.pack(">BBIIHHH", 1, 7, 0, 0x80, 1, 1, 0xBEEF)
    send_token(ser, pack_token(PE_RALU0, 0, TTYPE_UINT64, 1, FLAGS_DATA, 1, 10, forged_tail))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_ERROR and r["val"] == ERR_INVALID_CAP and r["cap_tail"] == b"\x00" * 16, f"T1 failed: {r}"
    print("[PASS] T1: Forged unminted token blocked (ERR_INVALID_CAP, lower 128b zeroed)")

    # T2: Mint PID 1 R|W|X capability [0x0000, 0x0080) via pe_capmint (0xB000)
    send_token(ser, pack_token(PE_CAPMINT, 0, TTYPE_UINT64, 1, 0, 0, 0x0000))
    send_token(ser, pack_token(PE_CAPMINT, 1, TTYPE_UINT64, 1, 0, 0, 0x0080))
    send_token(ser, pack_token(PE_CAPMINT, 2, TTYPE_UINT64, 1, 0, 0, 0x0007))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_CAP_RESP, f"T2 failed: {r}"
    rw_cap = r["cap_tail"]
    nonce = struct.unpack(">H", rw_cap[14:16])[0]
    assert nonce != 0, "Expected non-zero hardware LFSR nonce"
    print(f"[PASS] T2: pe_capmint (0xB000) minted PID 1 R|W|X cap with LFSR nonce 0x{nonce:04X}")

    # T2b: Blind-guess with nonce=0 MUST be rejected!
    zero_nonce_cap = rw_cap[:14] + b"\x00\x00"
    send_token(ser, pack_token(PE_RALU0, 0, TTYPE_UINT64, 1, FLAGS_DATA, 1, 10, zero_nonce_cap))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_ERROR and r["val"] == ERR_INVALID_CAP and r["cap_tail"] == b"\x00" * 16, f"T2b failed: {r}"
    print("[PASS] T2b: Blind-guessed PID 1 cap (nonce=0) rejected by hardware cap table")

    # T2c: Attempt to mint PID 2's partition [0x0080, 0x0100) from hardware-pinned PID 1 UART -> BLOCKED!
    send_token(ser, pack_token(PE_CAPMINT, 0, TTYPE_UINT64, 2, 0, 0, 0x0080))
    send_token(ser, pack_token(PE_CAPMINT, 1, TTYPE_UINT64, 2, 0, 0, 0x0100))
    send_token(ser, pack_token(PE_CAPMINT, 2, TTYPE_UINT64, 2, 0, 0, 0x0007))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_ERROR and r["val"] == ERR_OUT_OF_BOUNDS and r["cap_tail"] == b"\x00" * 16, f"T2c failed: {r}"
    print("[PASS] T2c: Cross-partition PID 2 mint attempt [0x80,0x100) blocked by hardware-pinned PID 1")

    # T3: WaitAll(0x7100) -> ReactiveAlu(0x1000) atomic barrier + unconsumed invalidation + stale reject
    send_token(ser, pack_token(PE_RWAIT0, 0, TTYPE_UINT64, 3, FLAGS_DATA, 1, 10, rw_cap))
    send_token(ser, pack_token(PE_RWAIT0, 1, TTYPE_UINT64, 3, FLAGS_DATA, 1, 20, rw_cap))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_UINT64 and r["epoch"] == 1 and r["val"] == 30, f"T3a failed: {r}"
    print("[PASS] T3a: WaitAll -> ReactiveAlu computed epoch 1: 10 + 20 = 30")

    # Overwrite while held (no PULL yet) -> expects REACTIVE_INVALIDATE + recomputed 120
    send_token(ser, pack_token(PE_RWAIT0, 0, TTYPE_UINT64, 3, FLAGS_DATA, 2, 100, rw_cap))
    r_inv = recv_token(ser)
    r_dat = recv_token(ser)
    assert r_inv["flags"] == FLAGS_INV and r_inv["epoch"] == 2, f"T3b inv failed: {r_inv}"
    assert r_dat["ttype"] == TTYPE_UINT64 and r_dat["epoch"] == 2 and r_dat["val"] == 120, f"T3b dat failed: {r_dat}"
    print("[PASS] T3b: Unconsumed-output overwrite emitted REACTIVE_INVALIDATE + recomputed epoch 2 = 120")

    # Stale epoch 1 directly to ReactiveAlu -> rejected cleanly
    send_token(ser, pack_token(PE_RALU0, 0, TTYPE_UINT64, 3, FLAGS_DATA, 1, 999, rw_cap))
    time.sleep(0.05)
    t = read_telemetry(ser)
    assert t["stale_rej"] >= 1, f"T3c stale_rej failed: {t}"
    print(f"[PASS] T3c: Stale epoch 1 rejected in silicon (stale_rej={t['stale_rej']}, inv={t['inv_cnt']})")

    # Backward PULL on ReactiveAlu:3 releases WaitAll inputs
    send_token(ser, pack_token(PE_RALU0, 3, TTYPE_NULL, 3, FLAGS_PULL, 2, 0, rw_cap))
    time.sleep(0.05)

    # T4: ReactiveBranch(0x2000) -> ReactiveMemory(0x3000) Speculative Store Buffer Rollback & Commit!
    send_token(ser, pack_token(PE_RMEM0, 0, TTYPE_PTR, 4, FLAGS_DATA, 1, 0x0000, rw_cap))
    send_token(ser, pack_token(PE_RMEM0, 2, TTYPE_UINT64, 4, FLAGS_DATA, 1, 1, rw_cap))  # WRITE
    send_token(ser, pack_token(PE_RBRANCH0, 0, TTYPE_UINT64, 4, FLAGS_DATA, 1, 1, rw_cap))  # cond=true
    send_token(ser, pack_token(PE_RBRANCH0, 1, TTYPE_UINT64, 4, FLAGS_DATA, 1, 0xDEAD, rw_cap))
    r = recv_token(ser)
    assert r["port"] == 1 and r["val"] == 0xDEAD, f"T4a failed: {r}"
    print("[PASS] T4a: True-branch staged speculative write 0xDEAD in store buffer")

    # Flip cond=0 (false), data=777 -> retracts mem0 (1-cycle ROLLBACK!) & routes 777 to SINK:2!
    send_token(ser, pack_token(PE_RBRANCH0, 0, TTYPE_UINT64, 4, FLAGS_DATA, 2, 0, rw_cap))
    send_token(ser, pack_token(PE_RBRANCH0, 1, TTYPE_UINT64, 4, FLAGS_DATA, 2, 777, rw_cap))
    r = recv_token(ser)
    assert r["port"] == 2 and r["val"] == 777, f"T4b failed: {r}"
    t = read_telemetry(ser)
    assert t["sb_rollbacks"] == 1 and t["branch_retracts"] == 1, f"T4b telemetry failed: {t}"
    print(f"[PASS] T4b: Branch flip retracted mem0 (rollbacks={t['sb_rollbacks']}, retracts={t['branch_retracts']}) & routed 777 to SINK:2")

    # READ 0x0000 -> MUST be 0 (committed RAM untouched!)
    send_token(ser, pack_token(PE_RMEM0, 2, TTYPE_UINT64, 4, FLAGS_DATA, 3, 0, rw_cap))  # READ
    r = recv_token(ser)
    assert r["port"] == 1 and r["val"] == 0, f"T4c failed: {r}"
    print("[PASS] T4c: Committed silicon RAM untouched (READ = 0x0; 0xDEAD rolled back!)")
    send_token(ser, pack_token(PE_RMEM0, 3, TTYPE_NULL, 4, FLAGS_PULL, 3, 0, rw_cap))
    time.sleep(0.05)

    # Flip cond=1, data=0xCAFE -> retracts SINK:2 (DROP!), stages 0xCAFE, COMMIT via PULL -> READ = 0xCAFE!
    send_token(ser, pack_token(PE_RMEM0, 2, TTYPE_UINT64, 4, FLAGS_DATA, 4, 1, rw_cap))  # WRITE
    send_token(ser, pack_token(PE_RBRANCH0, 0, TTYPE_UINT64, 4, FLAGS_DATA, 4, 1, rw_cap))
    send_token(ser, pack_token(PE_RBRANCH0, 1, TTYPE_UINT64, 4, FLAGS_DATA, 4, 0xCAFE, rw_cap))
    r_drop = recv_token(ser)
    r_ack  = recv_token(ser)
    assert r_drop["port"] == 2 and r_drop["flags"] == FLAGS_DROP, f"T4d drop failed: {r_drop}"
    assert r_ack["port"] == 1 and r_ack["val"] == 0xCAFE, f"T4d ack failed: {r_ack}"
    send_token(ser, pack_token(PE_RMEM0, 3, TTYPE_NULL, 4, FLAGS_PULL, 4, 0, rw_cap))  # COMMIT!
    time.sleep(0.05)
    send_token(ser, pack_token(PE_RMEM0, 2, TTYPE_UINT64, 4, FLAGS_DATA, 5, 0, rw_cap))  # READ
    r = recv_token(ser)
    assert r["val"] == 0xCAFE, f"T4d read failed: {r}"
    t = read_telemetry(ser)
    assert t["sb_commits"] == 1, f"T4d commit telemetry failed: {t}"
    print(f"[PASS] T4d: COMMIT-on-PULL persisted 0xCAFE to silicon RAM (commits={t['sb_commits']}, total_hops={t['hops']})")

    # T5: Mint READ-ONLY cap -> WRITE blocked with ERR_RIGHTS_DENIED & zeroed [127:0]
    send_token(ser, pack_token(PE_RMEM0, 3, TTYPE_NULL, 4, FLAGS_PULL, 5, 0, rw_cap))
    send_token(ser, pack_token(PE_CAPMINT, 0, TTYPE_UINT64, 5, 0, 0, 0x0000))
    send_token(ser, pack_token(PE_CAPMINT, 1, TTYPE_UINT64, 5, 0, 0, 0x0080))
    send_token(ser, pack_token(PE_CAPMINT, 2, TTYPE_UINT64, 5, 0, 0, 0x0001))  # READ ONLY
    ro_cap = recv_token(ser)["cap_tail"]
    send_token(ser, pack_token(PE_RMEM0, 0, TTYPE_PTR, 5, FLAGS_DATA, 6, 0x0000, ro_cap))
    send_token(ser, pack_token(PE_RMEM0, 1, TTYPE_UINT64, 5, FLAGS_DATA, 6, 0xBAD1, ro_cap))
    send_token(ser, pack_token(PE_RMEM0, 2, TTYPE_UINT64, 5, FLAGS_DATA, 6, 1, ro_cap))
    r = recv_token(ser)
    assert r["ttype"] == TTYPE_ERROR and r["val"] == ERR_RIGHTS_DENIED and r["cap_tail"] == b"\x00" * 16, f"T5 failed: {r}"
    print("[PASS] T5: Hardware READ-ONLY capability blocked WRITE (ERR_RIGHTS_DENIED, lower 128b zeroed)")

    ser.close()
    print("=== ALL 12 LIVE TANG PRIMER 20K REACTIVE FLUID SILICON TESTS PASSED ===")


if __name__ == "__main__":
    main()
