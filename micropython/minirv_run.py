# =============================================================================
# minirv_run.py (v2) — Ejecuta programas en mini-rv32e v2 desde la placa
# -----------------------------------------------------------------------------
# El RP2040/RP2350 de la placa de Tiny Tapeout:
#   1. da el reloj del chip de a un ciclo,
#   2. emula la memoria QSPI (el .hex vive en la RAM del RP2),
#   3. muestra la UART del chip y le puede ENVIAR texto (UART RX, ui_in[7]),
#   4. maneja las entradas ui_in[6:0] (el "sensor") y puede simular un botón.
#
# Uso (REPL de la placa):
#   >>> import minirv_run
#   >>> minirv_run.run("test_v2.hex", events=[(20000, "send:K"), (30000, "ui0:1")])
#   >>> minirv_run.run("iot_nodo.hex", inputs=42, events=[(40000, "send:e")])
#   >>> minirv_run.run("sensores.hex", sensores=True)     # SHT31 + ADXL345 reales
#
# Copiar a la placa:
#   mpremote cp micropython/minirv_emu.py micropython/minirv_run.py sw/*.hex :
#
# SEGURIDAD ELÉCTRICA: el RP2 solo maneja las líneas SD que el emulador indica
# (máscara), y solo durante la fase de datos de una lectura, cuando el chip ya
# las soltó. Las pruebas cocotb verifican en cada ciclo que nunca haya
# contención. No cambies el orden tick -> leer -> emular -> escribir.
# =============================================================================
import time
from minirv_emu import MiniRvHarness, parse_hex

PROJECT = "tt_um_jclanas2019_minirv32e_v5"   # cambia si renombraste el módulo


class Board:
    """Adaptador al SDK de Tiny Tapeout. Si tu firmware usa otros nombres,
    este es el único lugar que hay que ajustar."""

    def __init__(self, external_inputs=False):
        from ttboard.demoboard import DemoBoard
        from ttboard.mode import RPMode
        self.tt = DemoBoard.get()
        # Con sensores reales, ui_in lo manejan los sensores (y los DIP):
        # el RP2 NO debe manejar esos pines.
        self.tt.mode = RPMode.ASIC_MANUAL_INPUTS if external_inputs else RPMode.ASIC_RP_CONTROL
        self.external_inputs = external_inputs
        try:
            import ttboard.util.platform as platform
            self.p = platform
        except ImportError:
            self.p = None

    def has(self, name):
        return self.p is not None and hasattr(self.p, name)

    def select(self, name):
        getattr(self.tt.shuttle, name).enable()
        self.tt.clock_project_stop()

    def reset(self, active):
        self.tt.reset_project(active)

    def tick(self):
        self.tt.clock_project_once()

    def read_uo(self):
        return self.p.read_uo_out_byte() if self.has("read_uo_out_byte") else int(self.tt.uo_out.value)

    def read_uio(self):
        return self.p.read_uio_byte() if self.has("read_uio_byte") else int(self.tt.uio_out.value)

    def uio_drive_mask(self, mask):
        if self.has("write_uio_outputenable"):
            self.p.write_uio_outputenable(mask)
        else:
            self.tt.uio_oe_pico.value = mask

    def uio_write(self, value):
        if self.has("write_uio_byte"):
            self.p.write_uio_byte(value)
        else:
            self.tt.uio_in.value = value

    def ui_write(self, value):
        if self.external_inputs:
            return                      # las entradas vienen de afuera
        if self.has("write_ui_in_byte"):
            self.p.write_ui_in_byte(value)
        else:
            self.tt.ui_in.value = value


def run(hexfile="iot_nodo.hex", inputs=0x00, events=(), max_cycles=3000000, verbose=True,
        sensores=False):
    """Carga 'hexfile', ejecuta hasta ECALL y devuelve el texto de la UART.

    inputs   : valor de ui_in[6:0] (el "sensor"), si el RP2 maneja las entradas
    events   : lista de (ciclo, acción), acción = "send:texto" o "ui0:1"/"ui0:0"
    sensores : True si hay sensores reales conectados a ui_in (SENSORES.md):
               el RP2 deja de manejar ui_in. Usa sensores.hex (CLK_KHZ = 20).
    """
    with open(hexfile) as f:
        words = parse_hex(f.read())
    h = MiniRvHarness(ram_size=16384, uart_div=4, inputs=inputs)
    h.mem0.load_words(words)
    for cyc, action in events:
        h.at(cyc, action)

    b = Board(external_inputs=sensores)
    b.select(PROJECT)
    b.uio_drive_mask(0)                 # el RP2 no maneja nada todavía
    b.uio_write(0)
    ui = 0x80 | (inputs & 0x7F)         # ui_in[7] = UART RX en reposo
    b.ui_write(ui)
    b.reset(True)
    for _ in range(5):
        b.tick()
    b.reset(False)

    if verbose:
        print("mini-rv32e v2: %d palabras cargadas, ejecutando..." % len(words))
    t0 = time.ticks_ms()
    printed = 0
    mask = 0
    uo = 0
    while h.cycles < max_cycles:
        b.tick()
        uo = b.read_uo()
        val, msk, new_ui = h.step(b.read_uio(), uo)
        if msk != mask:                 # cambia la dirección solo cuando hace falta
            if msk == 0:
                b.uio_drive_mask(0)
            b.uio_write(val)
            if msk:
                b.uio_drive_mask(msk)
            mask = msk
        elif msk:
            b.uio_write(val)
        if new_ui != ui:
            b.ui_write(new_ui)
            ui = new_ui
        if len(h.text) > printed:
            print(h.text[printed:], end="")
            printed = len(h.text)
        if uo & 0b110:                  # halted o trap
            break
    b.uio_drive_mask(0)
    dt = time.ticks_diff(time.ticks_ms(), t0) / 1000

    if verbose:
        halted, trap = (uo >> 1) & 1, (uo >> 2) & 1
        print("\n---")
        print("estado  : %s" % ("ECALL (terminó)" if halted else
                                "TRAP (instrucción ilegal)" if trap else "límite de ciclos"))
        print("ciclos  : %d en %.1f s (%.0f ciclos/s)" % (h.cycles, dt, h.cycles / max(dt, 0.001)))
        print("dormido : %d ciclos (%d%%)" % (h.sleep_cycles, 100 * h.sleep_cycles // max(h.cycles, 1)))
        print("memoria : %d lecturas, %d escrituras" % (h.mem0.reads, h.mem0.writes))
    return h.text
