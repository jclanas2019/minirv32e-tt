# =============================================================================
# minirv_emu.py (v2) — Memoria SPI/QSPI y UART emuladas, ciclo a ciclo
# -----------------------------------------------------------------------------
# Corre IGUAL en MicroPython (placa de Tiny Tapeout, vía minirv_run.py) y en
# Python normal (pruebas cocotb en test/test.py).
#
# Novedades v2:
#   * QSPI: comandos 0xEB (leer, con DUMMY ciclos de espera) y 0x38 (escribir)
#     además de 0x03/0x02. La memoria indica QUÉ líneas maneja en cada ciclo
#     (máscara): el RP2 solo debe manejar esas, para no chocar con el chip.
#   * UART en ambos sentidos: UartRx lee uo_out[0]; UartTx maneja ui_in[7].
#   * Eventos programados en ui_in (p. ej. "apretar un botón" en el ciclo N).
# =============================================================================

UIO_CS0 = 0
UIO_SCK = 3
UIO_CS1 = 6
SD_PINS = (1, 2, 4, 5)       # SD0, SD1, SD2, SD3 -> uio[1], uio[2], uio[4], uio[5]


def sd_from_uio(uio):
    return (((uio >> 1) & 1) | (((uio >> 2) & 1) << 1) |
            (((uio >> 4) & 1) << 2) | (((uio >> 5) & 1) << 3))


def sd_to_uio(v):
    return (((v & 1) << 1) | (((v >> 1) & 1) << 2) |
            (((v >> 2) & 1) << 4) | (((v >> 3) & 1) << 5))


class QspiRam:
    """Memoria SPI/QSPI. Igual que test/qspi_ram_model.v."""

    def __init__(self, size, dummy=6):
        self.mem = bytearray(size)
        self.mask = size - 1          # potencia de 2
        self.dummy = dummy
        self.out = 0                  # valor que maneja la memoria (SD3..SD0)
        self.oe = 0                   # qué líneas maneja
        self.reads = 0
        self.writes = 0
        self._reset()

    def _reset(self):
        self.nrise = 0
        self.cmd = 0
        self.addr = 0
        self.shift = 0
        self.quad = False
        self.prev_sck = 0

    def load_words(self, words, base=0):
        for i, w in enumerate(words):
            a = base + 4 * i
            for b in range(4):
                self.mem[(a + b) & self.mask] = (w >> (8 * b)) & 0xFF

    def step(self, cs_n, sck, sd):
        """Un ciclo de reloj del chip. Devuelve (valor, máscara) para SD3..SD0."""
        if cs_n:
            if self.nrise:
                self._reset()
            self.oe = 0
            self.prev_sck = sck
            return self.out, self.oe

        if sck and not self.prev_sck:                 # flanco de subida
            self.nrise += 1
            n = self.nrise
            if n <= 8:
                self.cmd = ((self.cmd << 1) | (sd & 1)) & 0xFF
                if n == 8:
                    self.quad = self.cmd in (0xEB, 0x38)
                    if self.cmd in (0x03, 0xEB):
                        self.reads += 1
                    elif self.cmd in (0x02, 0x38):
                        self.writes += 1
            elif not self.quad and n <= 32:
                self.addr = ((self.addr << 1) | (sd & 1)) & 0xFFFFFF
            elif self.quad and n <= 14:
                self.addr = ((self.addr << 4) | sd) & 0xFFFFFF
            elif self.cmd == 0x02:
                self.shift = ((self.shift << 1) | (sd & 1)) & 0xFF
                if (n - 32) % 8 == 0:
                    self.mem[(self.addr + (n - 33) // 8) & self.mask] = self.shift
            elif self.cmd == 0x38:
                self.shift = ((self.shift << 4) | sd) & 0xFF
                if (n - 14) % 2 == 0:
                    self.mem[(self.addr + (n - 15) // 2) & self.mask] = self.shift
        elif not sck:
            # Con SCK bajo se prepara lo que el chip leerá en este pulso
            n = self.nrise
            if self.cmd == 0x03 and n >= 32:
                k = n - 32
                byte = self.mem[(self.addr + (k >> 3)) & self.mask]
                self.out = ((byte >> (7 - (k & 7))) & 1) << 1     # por SD1
                self.oe = 0b0010
            elif self.cmd == 0xEB and n >= 14 + self.dummy:
                k = n - 14 - self.dummy
                byte = self.mem[(self.addr + (k >> 1)) & self.mask]
                self.out = (byte >> 4) if (k & 1) == 0 else (byte & 0xF)
                self.oe = 0b1111
            else:
                self.oe = 0
        self.prev_sck = sck
        return self.out, self.oe


class UartRx:
    """Recibe lo que el chip envía por uo_out[0]."""

    def __init__(self, div=4):
        self.div = div
        self.count = 0
        self.bit = -1
        self.byte = 0

    def step(self, tx):
        if self.bit < 0:
            if tx == 0:
                self.bit = 0
                self.count = self.div + self.div // 2
                self.byte = 0
            return None
        self.count -= 1
        if self.count > 0:
            return None
        if self.bit < 8:
            self.byte |= (tx & 1) << self.bit
            self.bit += 1
            self.count = self.div
            return None
        self.bit = -1
        return self.byte


class UartTx:
    """Envía bytes al chip por ui_in[7] (8N1, 'div' ciclos por bit)."""

    def __init__(self, div=4):
        self.div = div
        self.queue = []
        self.bits = []
        self.count = 0
        self.line = 1

    def send(self, data):
        for c in data:
            self.queue.append(c if isinstance(c, int) else ord(c))

    def step(self):
        if self.count == 0:
            if not self.bits and self.queue:
                b = self.queue.pop(0)
                self.bits = [0] + [(b >> i) & 1 for i in range(8)] + [1]
            if self.bits:
                self.line = self.bits.pop(0)
                self.count = self.div
            else:
                self.line = 1
                return 1
        self.count -= 1
        return self.line


def parse_hex(text):
    return [int(line, 16) for line in text.split("\n") if line.strip()]


class MiniRvHarness:
    """Une memoria, UART y entradas. Lo usan la placa (minirv_run.py) y cocotb.

    step(uio_out, uo_out) -> (uio_val, uio_mask, ui_in)
      uio_val/uio_mask: lo que el RP2 debe manejar en los pines uio
      ui_in:            lo que el RP2 debe poner en las entradas del chip
    """

    def __init__(self, ram_size=16384, uart_div=4, dummy=6, inputs=0x00):
        self.mem0 = QspiRam(ram_size, dummy)   # CS0: programa y datos
        self.mem1 = QspiRam(4096, dummy)       # CS1: RAM A
        self.rx = UartRx(uart_div)
        self.tx = UartTx(uart_div)
        self.inputs = inputs & 0x7F            # ui_in[6:0]
        self.events = []                       # [(ciclo, accion)]
        self.text = ""
        self.cycles = 0
        self.sleep_cycles = 0

    def at(self, cycle, action):
        """Programa una acción: 'send:texto' o 'ui0:1' (subir ui_in[0])."""
        self.events.append((cycle, action))
        self.events.sort()

    def step(self, uio_out, uo_out):
        while self.events and self.events[0][0] <= self.cycles:
            _, action = self.events.pop(0)
            if action.startswith("send:"):
                self.tx.send(action[5:])
            elif action.startswith("ui0:"):
                self.inputs = (self.inputs & 0x7E) | int(action[4:])

        sck = (uio_out >> UIO_SCK) & 1
        sd = sd_from_uio(uio_out)
        v0, m0 = self.mem0.step((uio_out >> UIO_CS0) & 1, sck, sd)
        v1, m1 = self.mem1.step((uio_out >> UIO_CS1) & 1, sck, sd)
        val, msk = (v0, m0) if m0 else (v1, m1)

        c = self.rx.step(uo_out & 1)
        if c is not None:
            self.text += chr(c)
        if (uo_out >> 3) & 1:
            self.sleep_cycles += 1
        self.cycles += 1
        ui = self.inputs | (self.tx.step() << 7)
        return sd_to_uio(val), sd_to_uio(msk), ui
