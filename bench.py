#!/usr/bin/env python3
"""
bench.py — Compara el lazo PID (sw/pid_e.s) en mini-rv32e v1 y en la v5 con
cada configuración de memoria, y la inferencia TinyML (sw/tinyml_full.s) con
y sin dot4. Necesita iverilog.   python3 bench.py
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
V1 = os.path.join(HERE, "..", "tt")
CONFIGS = [
    ("v5: SPI 1 bit, sin caché", 0x60),
    ("v5: SPI 1 bit + caché",    0x62),
    ("v5: QSPI, sin caché",      0x61),
    ("v5: QSPI + caché",         0x63),
    ("v5: + búfer de datos",     0x6B),
    ("v5: + SCK rápido",         0x6F),
]


def sh(cmd, cwd):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"falló: {' '.join(cmd)}\n{r.stdout}{r.stderr}")
    return r.stdout


def build(cwd, srcs, model):
    sh(["iverilog", "-g2012", "-Wno-timescale", "-Isrc", "-o", "test/bench.vvp",
        *[f"src/{s}" for s in srcs], f"test/{model}", "test/tb_fast.v"], cwd)


def assemble(cfg):
    src = open(os.path.join(HERE, "sw", "pid_e.s"), encoding="utf-8").read()
    src = re.sub(r"\.equ CFG,\s*0x[0-9a-fA-F]+", f".equ CFG,      0x{cfg:02x}", src)
    tmp = os.path.join(HERE, "test", f"pid_{cfg:02x}.s")
    open(tmp, "w", encoding="utf-8").write(src)
    hexf = tmp[:-2] + ".hex"
    sh([sys.executable, "sw/asm.py", tmp, "-o", hexf, "--rv32e"], HERE)
    return hexf


def run(cwd, hexf, raw=False):
    out = sh(["vvp", "-n", "test/bench.vvp", f"+hex={hexf}"], cwd)
    if "*** PASS ***" not in out:
        sys.exit(f"la simulación falló:\n{out}")
    if raw:
        return out
    return int(re.search(r"ciclos=0x([0-9a-f]{8})", out).group(1), 16)


def main():
    rows = []
    build(V1, ["project.v", "minirv_mc_core.v", "spi_mem.v", "uart_tx.v", "alu.v", "decoder.v",
               "imm_gen.v", "branch_unit.v", "lsu.v", "regfile.v"], "spi_ram_model.v")
    rows.append(("v1: SPI 1 bit, sin caché", run(V1, assemble(0x63))))
    build(HERE, ["project.v", "minirv5_core.v", "qspi_mem.v", "icache.v", "periph.v", "i2c_master.v", "scratchpad.v", "sbuf.v", "uart_tx.v",
                 "uart_rx.v", "alu.v", "decoder.v", "imm_gen.v", "branch_unit.v", "lsu.v",
                 "regfile.v"], "qspi_ram_model.v")
    for name, cfg in CONFIGS:
        rows.append((name, run(HERE, assemble(cfg))))

    base = rows[0][1]
    print("\nLazo PID con mac, 100 iteraciones (15 instrucciones por iteración)\n")
    print("| Configuración              | Ciclos | Ciclos/iter | Ciclos/instr | vs v1 |")
    print("|----------------------------|-------:|------------:|-------------:|------:|")
    for name, c in rows:
        print(f"| {name:<26} | {c:>6} | {c/100:>11.1f} | {c/1500:>12.1f} | {base/c:>4.1f}x |")
    print(f"\nA 20 MHz, la mejor configuración hace {20e6/(rows[-1][1]/100):,.0f} iteraciones PID por segundo.")

    # ---- TinyML: una inferencia completa (304 MACs) en cada configuración ----
    print("\nTinyML: inferencia del clasificador 16-16-3 (vector 1)\n")
    print("| Configuración                     | Escalar (lb+mac) | dot4  |")
    print("|-----------------------------------|-----------------:|------:|")
    full = os.path.join(HERE, "sw", "tinyml_full.s")
    for name, cfg in [("SCK lento, sin búfer de datos", 0x63), ("SCK lento + búfer de datos", 0x6B),
                      ("SCK rápido, sin búfer de datos", 0x67), ("SCK rápido + búfer de datos", 0x6F)]:
        tmp = os.path.join(HERE, "test", f"tml_{cfg:02x}.s")
        sh([sys.executable, "sw/fastvariant.py", full, tmp, f"0x{cfg:02X}"], HERE)
        sh([sys.executable, "sw/asm.py", tmp, "-o", tmp[:-2] + ".hex", "--rv32e"], HERE)
        out = run(HERE, tmp[:-2] + ".hex", raw=True)
        blk = out[out.index("vector 1"):]
        d = int(re.search(r"dot4:.*ciclos=(\d+)", blk).group(1))
        e = int(re.search(r"escalar:.*ciclos=(\d+)", blk).group(1))
        print(f"| {name:<33} | {e:>16} | {d:>5} |")


if __name__ == "__main__":
    main()
