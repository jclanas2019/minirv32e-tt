#!/usr/bin/env python3
"""
config.py — Genera una variante de un programa cambiando sus constantes .equ

    python3 sw/config.py sw/sensores.s sw/sensores_20mhz.s CLK_KHZ=20000 UART_CFG=174
"""
import re
import sys

src, dst, *pairs = sys.argv[1:]
text = open(src, encoding="utf-8").read()
for pair in pairs:
    name, value = pair.split("=")
    text, n = re.subn(r"(\.equ\s+%s,\s*)\S+" % re.escape(name), r"\g<1>" + value, text)
    if n != 1:
        sys.exit("config.py: no encontré '.equ %s' en %s" % (name, src))
open(dst, "w", encoding="utf-8").write(
    "# GENERADO por sw/config.py desde %s con %s — no editar\n" % (src, " ".join(pairs)) + text)
