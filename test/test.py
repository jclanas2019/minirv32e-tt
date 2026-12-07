# =============================================================================
# test.py — Pruebas cocotb de mini-rv32e v2
# -----------------------------------------------------------------------------
# El chip simulado se maneja con EXACTAMENTE el mismo emulador que corre en la
# placa (micropython/minirv_emu.py). Además se verifica en cada ciclo que el
# emulador NUNCA maneje una línea que el chip también está manejando
# (contención): en la placa real eso podría dañar los pines.
# =============================================================================
import os
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "micropython"))
from minirv_emu import MiniRvHarness, parse_hex  # noqa: E402


def make_clock(sig):
    try:
        return Clock(sig, 20, unit="ns")
    except TypeError:
        return Clock(sig, 20, units="ns")


async def run_program(dut, hexname, max_cycles=600_000, inputs=0x00, events=()):
    with open(os.path.join(HERE, "..", "sw", hexname)) as f:
        words = parse_hex(f.read())
    h = MiniRvHarness(ram_size=16384, uart_div=4, inputs=inputs)
    h.mem0.load_words(words)
    for cyc, action in events:
        h.at(cyc, action)

    cocotb.start_soon(make_clock(dut.clk).start())
    dut.ena.value = 1
    dut.ui_in.value = 0x80 | inputs
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 5)
    await ReadOnly()
    assert int(dut.uio_oe.value) == 0, "durante el reset los uio deben estar en alta impedancia"
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1

    uo = 0
    contention = 0
    while h.cycles < max_cycles:
        await RisingEdge(dut.clk)
        await ReadOnly()
        uo = int(dut.uo_out.value)
        chip_oe = int(dut.uio_oe.value)
        val, msk, ui = h.step(int(dut.uio_out.value), uo)
        if chip_oe & msk:
            contention += 1
        await FallingEdge(dut.clk)
        dut.uio_in.value = val & msk
        dut.ui_in.value = ui
        if uo & 0b110:
            break

    dut._log.info("UART:\n" + h.text)
    dut._log.info("ciclos=%d dormido=%d (%d%%) lecturas=%d escrituras=%d",
                  h.cycles, h.sleep_cycles, 100 * h.sleep_cycles // max(h.cycles, 1),
                  h.mem0.reads, h.mem0.writes)
    assert contention == 0, "el emulador y el chip manejaron la misma línea %d veces" % contention
    assert not (uo >> 2) & 1, "trap (instrucción ilegal)"
    assert (uo >> 1) & 1, "el programa no llegó a ECALL"
    return h, uo


@cocotb.test()
async def test_compat_v1(dut):
    """test_e.s: todo lo de la v1 (RV32E, mul/mac, periféricos) sobre la v2."""
    h, _ = await run_program(dut, "test_e.hex")
    assert "todas las pruebas pasaron" in h.text, h.text


@cocotb.test()
async def test_v2(dut):
    """test_v2.s: CSRs, timer, WFI, UART RX, flanco en ui_in[0], caché, PWM."""
    h, _ = await run_program(dut, "test_v2.hex",
                             events=[(20000, "send:K"), (30000, "ui0:1")])
    assert "todas las pruebas pasaron" in h.text, h.text
    assert h.sleep_cycles > 10000, "el núcleo debió dormir en WFI"


@cocotb.test()
async def test_iot(dut):
    """iot_nodo.s: nodo sensor que duerme entre muestras y responde comandos."""
    h, uo = await run_program(dut, "iot_nodo.hex", inputs=0x2A,
                              events=[(40000, "send:e")])
    assert "promedio=" in h.text, h.text
    assert "ciclo de trabajo" in h.text, h.text
    assert h.sleep_cycles > h.cycles // 2, "un nodo IoT debe pasar la mayor parte del tiempo dormido"


# =============================================================================
# Nodo de sensores (sw/sensores.s) con modelos I2C de SHT31 y ADXL345
# =============================================================================
from sensor_models import (ADXL345, SHT31, I2CBus, reference_th,  # noqa: E402
                           reference_vib_mg, vibration_samples)


async def run_sensores(dut, hexname):
    """Corre un firmware de sensores contra los modelos de SHT31 y ADXL345."""
    sht = SHT31(temp_c=23.5, rh_pct=55.0)
    samples = vibration_samples(16, amp_lsb=60)            # ~0,23 g de vibración
    adxl = ADXL345(samples)
    bus = I2CBus([sht, adxl])
    vib_at = 30000                                         # la máquina empieza a vibrar

    with open(os.path.join(HERE, "..", "sw", hexname)) as f:
        words = parse_hex(f.read())
    h = MiniRvHarness(ram_size=16384, uart_div=4)
    h.mem0.load_words(words)

    cocotb.start_soon(make_clock(dut.clk).start())
    dut.ena.value = 1
    dut.ui_in.value = 0x80
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 5)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1

    uo = 0
    contention = 0
    stamps = []                                            # (ciclo, dormidos, línea)
    while h.cycles < 3_000_000:
        await RisingEdge(dut.clk)
        await ReadOnly()
        uo = int(dut.uo_out.value)
        chip_oe = int(dut.uio_oe.value)
        nlines = h.text.count("\n")
        val, msk, ui = h.step(int(dut.uio_out.value), uo)
        if h.text.count("\n") != nlines:
            stamps.append((h.cycles, h.sleep_cycles, h.text.rstrip("\n").split("\n")[-1]))
        if chip_oe & msk:
            contention += 1
        if h.cycles == vib_at:
            adxl.activity = True
        gpio = uo >> 4                                     # SCL = bit 0, tirar SDA = bit 1
        sda = bus.step(gpio & 1, (gpio >> 1) & 1)
        ui = (ui & 0xFC) | (sda << 1) | adxl.int1
        await FallingEdge(dut.clk)
        dut.uio_in.value = val & msk
        dut.ui_in.value = ui
        if uo & 0b110:
            break

    dut._log.info("UART:\n" + h.text)
    dut._log.info("ciclos=%d dormido=%d%%  I2C: %d STARTs, %d NACKs, %d mediciones SHT31",
                  h.cycles, 100 * h.sleep_cycles // max(h.cycles, 1),
                  bus.starts, bus.nacks, sht.measurements)

    # ---- Costo medido por el propio firmware con CYCLES y SLEEP_CYCLES ----
    import re as _re
    cost = {}
    lines = h.text.split("\n")
    for prev, line in zip(lines, lines[1:]):
        m = _re.match(r"  \[medicion: activo=(\d+) de (\d+) ciclos\]", line)
        if m:
            kind = "T/HR" if prev.startswith("T=") else "vibracion"
            cost.setdefault(kind, (int(m.group(2)), int(m.group(1))))
    for k, (tot, act) in cost.items():
        dut._log.info("COSTO %-10s total %7d  activo %7d  dormido %5.1f%%",
                      k, tot, act, 100 * (tot - act) / tot)
    exp_th = reference_th(sht)
    exp_mg = reference_vib_mg(samples)
    dut._log.info("esperado: '%s' y vibración rms=%d mg", exp_th, exp_mg)
    assert contention == 0
    assert (uo >> 1) & 1, "el programa no llegó a ECALL"
    assert "ADXL345 id=229" in h.text, h.text
    assert h.text.count(exp_th) == 2, "T/HR incorrectos:\n" + h.text
    assert "vibracion: rms=%d mg  eventos=1" % exp_mg in h.text, h.text
    assert ("ALARMA" in h.text) == (exp_mg >= 150)
    assert bus.nacks == 0, "algún sensor no respondió"
    assert (uo >> 6) & 1 == (1 if exp_mg >= 150 else 0), "LED de alarma (uo_out[6])"
    return cost


SW_COST = {}


@cocotb.test()
async def test_sensores(dut):
    """sensores.s: I2C por SOFTWARE (compatible con la v2)."""
    SW_COST.update(await run_sensores(dut, os.environ.get("SENSORES_HEX", "sensores.hex")))


HW_EXT_COST = {}


@cocotb.test()
async def test_sensores_hw_ext(dut):
    """sensores_hw.s con la pila en memoria EXTERNA (como la v3)."""
    cost = await run_sensores(dut, "sensores_hw_ext.hex")
    HW_EXT_COST.update(cost)
    for kind in ("T/HR", "vibracion"):
        if kind in SW_COST:
            dut._log.info("COSTO %-10s I2C de hardware: %.1f veces menos CPU que por software",
                          kind, SW_COST[kind][1] / cost[kind][1])
            assert SW_COST[kind][1] / cost[kind][1] > 3


@cocotb.test()
async def test_sensores_hw(dut):
    """sensores_hw.s: I2C de hardware y pila en la RAM INTERNA (v4)."""
    cost = await run_sensores(dut, "sensores_hw.hex")
    for kind in ("T/HR", "vibracion"):
        assert cost[kind][1] < cost[kind][0], "debe dormir durante las transferencias I2C"
        if kind in HW_EXT_COST:
            ratio = HW_EXT_COST[kind][1] / cost[kind][1]
            dut._log.info("COSTO %-10s pila interna: %.1f veces menos CPU que con pila externa",
                          kind, ratio)
            assert ratio > 1.0, "la pila interna no debería ser más lenta"
        if kind in SW_COST:
            dut._log.info("COSTO %-10s total vs I2C por software: %.1f veces menos CPU",
                          kind, SW_COST[kind][1] / cost[kind][1])


@cocotb.test()
async def test_ram_interna(dut):
    """test_v4.s: anchos de acceso, reflejo, pila interna, ejecución y velocidad."""
    h, _ = await run_program(dut, "test_v4.hex")
    assert "RAM interna OK" in h.text, h.text


# =============================================================================
# TinyML (v5): la inferencia en el chip debe ser IDÉNTICA a la referencia
# entera de ml/train_tinyml.py, con dot4 y sin dot4.
# =============================================================================
@cocotb.test()
async def test_tinyml(dut):
    """tinyml_full.s: clasificador de vibración int8 (16-16-3), dot4 vs escalar."""
    import json
    import re as _re
    with open(os.path.join(HERE, "..", "ml", "tinyml_ref.json")) as f:
        ref = json.load(f)
    h, _ = await run_program(dut, "tinyml_full.hex", max_cycles=900_000)
    rows = _re.findall(r"  (dot4|escalar):\s+clase=(\w+) logits=(-?\d+),(-?\d+),(-?\d+) ciclos=(\d+)",
                       h.text)
    assert len(rows) == 2 * len(ref["vectores"]), h.text
    cyc = {"dot4": [], "escalar": []}
    for i, v in enumerate(ref["vectores"]):
        for kind, cls, z0, z1, z2, c in rows[2 * i: 2 * i + 2]:
            assert [int(z0), int(z1), int(z2)] == v["logits"], (i, kind, v)
            assert cls == ref["clases"][v["clase"]], (i, kind, cls)
            cyc[kind].append(int(c))
    dut._log.info("TinyML: %d vectores idénticos a Python. Ciclos promedio: dot4 %d, escalar %d (%.1fx)",
                  len(ref["vectores"]), sum(cyc["dot4"]) / len(cyc["dot4"]),
                  sum(cyc["escalar"]) / len(cyc["escalar"]),
                  sum(cyc["escalar"]) / sum(cyc["dot4"]))
    assert sum(cyc["escalar"]) > 3 * sum(cyc["dot4"]), "dot4 debería ser bastante más rápido"


@cocotb.test()
async def test_frio(dut):
    """frio_full.s: mantenimiento predictivo de cámaras de frío (rasgos + red int8)."""
    import json
    import re as _re
    with open(os.path.join(HERE, "..", "ml", "frio_ref.json")) as f:
        ref = json.load(f)
    h, _ = await run_program(dut, "frio_full.hex", max_cycles=1_500_000)
    feats = _re.findall(r"rasgos=([-\d,]+) ciclos=(\d+)", h.text)
    res = _re.findall(r"clase=(\w+) logits=(-?\d+),(-?\d+),(-?\d+) ciclos=(\d+)", h.text)
    assert len(feats) == len(res) == len(ref["vectores"]), h.text
    for i, v in enumerate(ref["vectores"]):
        assert [int(x) for x in feats[i][0].split(",")] == v["rasgos"], (i, feats[i], v["rasgos"])
        assert [int(x) for x in res[i][1:4]] == v["logits"], (i, res[i], v)
        assert res[i][0] == ref["clases"][v["clase"]], (i, res[i][0])
    dut._log.info("Frío: %d ventanas con rasgos y logits idénticos a Python. Ciclos: rasgos %d, red %d",
                  len(res), int(feats[0][1]), int(res[0][4]))
