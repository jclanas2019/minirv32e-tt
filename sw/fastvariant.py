#!/usr/bin/env python3
"""
fastvariant.py — Crea una variante de un programa que, al arrancar, escribe
QSPI_CFG (por defecto 0x6F: QSPI, caché, SCK rápido, búfer de datos, 6 dummy).

    python3 sw/fastvariant.py entrada.s salida.s [valor]

Solo sirve con memoria "real" (en simulación: el modelo Verilog de tb_fast.v).
El emulador ciclo a ciclo del RP2 NO puede seguir el SCK rápido.
"""
import sys

src, dst = sys.argv[1], sys.argv[2]
cfg = sys.argv[3] if len(sys.argv) > 3 else "0x6F"
text = open(src, encoding="utf-8").read()
prelude = ("_start:\n"
           "        li   t0, 0x10000000            # (fastvariant.py)\n"
           "        li   t1, %s\n"
           "        sw   t1, 0x3C(t0)              # QSPI_CFG: SCK rápido\n" % cfg)
assert text.count("_start:\n") == 1, "no encontré _start:"
open(dst, "w", encoding="utf-8").write(
    "# GENERADO por sw/fastvariant.py desde %s (QSPI_CFG = %s)\n" % (src, cfg)
    + text.replace("_start:\n", prelude))
