#!/usr/bin/env python3
"""Regenerate the committed seed traces under mayhem/<target>/testsuite/ (deterministic; not run by build.sh).

ChampSim records (inc/trace_instruction.h): input_instr = 64 bytes '<QBB2B4B2Q4Q';
cloudsuite_instr = 96 bytes '<QBB4B4B6x4Q4Q2B6x'. Register 6 = SP, 25 = FLAGS, 26 = IP decide the
branch type. CVP-1 records are the variable-length format tracer/cvp_converter/cvp2champsim.cc reads.
"""
import bz2, gzip, lzma, os, random, struct, sys

ROOT = os.path.dirname(os.path.abspath(__file__))
SP, FLAGS, IP = 6, 25, 26

def program(seed, n):
    """A small loop body: ALU ops, loads, stores, a conditional back-edge, calls and returns."""
    r = random.Random(seed)
    out, ip = [], 0x400000
    for i in range(n):
        k = i % 10
        if k == 9:   # conditional branch: reads FLAGS + IP, writes IP
            taken = r.random() < 0.8
            out.append((ip, 1, int(taken), [IP], [IP, FLAGS], [], []))
            ip = 0x400000 if taken else ip + 4
            continue
        if k == 4:   # direct call: reads IP+SP, writes IP+SP, stores return address
            out.append((ip, 1, 1, [IP, SP], [IP, SP], [0x7ff000 - 8 * (i % 4)], []))
            ip += 0x100
            continue
        if k == 6:   # return: reads SP, writes IP+SP, loads return address
            out.append((ip, 1, 1, [IP, SP], [SP], [], [0x7ff000 - 8 * (i % 4)]))
            ip += 4
            continue
        if k in (1, 5):   # load
            out.append((ip, 0, 0, [r.randrange(1, 16)], [r.randrange(1, 16)], [], [0x10000000 + 64 * r.randrange(512)]))
        elif k == 7:      # store
            out.append((ip, 0, 0, [], [r.randrange(1, 16)], [0x10000000 + 64 * r.randrange(512)], []))
        else:             # ALU
            out.append((ip, 0, 0, [r.randrange(1, 16)], [r.randrange(1, 16), r.randrange(1, 16)], [], []))
        ip += 4
    return out

def pad(xs, n):
    return (list(xs) + [0] * n)[:n]

def champsim(recs):
    return b''.join(struct.pack('<QBB2B4B2Q4Q', ip, br, tk, *pad(d, 2), *pad(s, 4), *pad(dm, 2), *pad(sm, 4))
                    for ip, br, tk, d, s, dm, sm in recs)

def cloudsuite(recs):
    return b''.join(struct.pack('<QBB4B4B6x4Q4Q2B6x', ip, br, tk, *pad(d, 4), *pad(s, 4), *pad(dm, 4), *pad(sm, 4), 0, 0)
                    for ip, br, tk, d, s, dm, sm in recs)

def cvp(seed, n):
    r = random.Random(seed)
    out, pc = bytearray(), 0x10000
    for i in range(n):
        k = i % 8
        if k in (1, 4):   # load / store: EA + size
            out += struct.pack('<QB', pc, 1 if k == 1 else 2) + struct.pack('<QB', 0x200000 + 8 * r.randrange(256), 8)
        elif k == 7:      # conditional branch, taken back to the loop head
            out += struct.pack('<QBBQ', pc, 3, 1, 0x10000)
        elif k == 5:      # fp op
            out += struct.pack('<QB', pc, 6)
        else:             # ALU
            out += struct.pack('<QB', pc, 0)
        srcs = [r.randrange(0, 31) for _ in range(2)]
        out += bytes([len(srcs)] + srcs)
        if k == 5:        # one 128-bit vector destination register (32..63)
            out += bytes([1, 32 + r.randrange(32)]) + struct.pack('<QQ', i, i)
        elif k in (4, 7):
            out += bytes([0])
        else:             # one 64-bit destination register
            out += bytes([1, r.randrange(1, 31)]) + struct.pack('<Q', i * 3)
        pc = 0x10000 if k == 7 else pc + 4
    return bytes(out)

def write(target, name, data):
    d = os.path.join(ROOT, target, 'testsuite')
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, name), 'wb') as f:
        f.write(data)

if __name__ == '__main__':
    progs = {'loop300': program(1, 300), 'loop120': program(2, 120), 'zeros50': [(0, 0, 0, [], [], [], [])] * 50}
    for name, recs in progs.items():
        raw = champsim(recs)
        for t in ('champsim', 'champsim-mods', 'champsim-repeat'):
            write(t, name + '.trace', raw)
        write('champsim-xz', name + '.trace.xz', lzma.compress(raw, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64,
                                                                   filters=[{'id': lzma.FILTER_LZMA2, 'preset': 0, 'dict_size': 4096}]))
        # Raw (uncompressed) traces too: champsim_launch compresses an input without the format's magic.
        write('champsim-xz', name + '.raw', raw)
        write('champsim-bz2', name + '.raw', raw)
        write('champsim-gz', name + '.gztrace', gzip.compress(raw, mtime=0))
        write('champsim-bz2', name + '.trace.bz2', bz2.compress(raw, compresslevel=1))
        write('champsim-cloudsuite', name + '.trace', cloudsuite(recs))
    write('cvp2champsim', 'loop200.cvp', cvp(3, 200))
    write('cvp2champsim', 'loop40.cvp', cvp(4, 40))
