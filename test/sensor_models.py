# =============================================================================
# sensor_models.py — Modelos de sensores I2C para simular sw/sensores.s
# -----------------------------------------------------------------------------
# * I2CBus: línea SDA de colector abierto (cualquiera la puede tirar a 0) y
#   detección de START / STOP / bits, ciclo a ciclo.
# * SHT31:   temperatura y humedad, comando 0x2400, 6 bytes con CRC-8 real.
# * ADXL345: registros, ID 0xE5, interrupción de actividad en INT1 y lectura
#   en ráfaga de X/Y/Z desde una lista de muestras.
# * reference_*: la MISMA aritmética entera que hace el firmware, para saber
#   exactamente qué debe imprimir el chip.
# =============================================================================
import math


def crc8_sensirion(data):
    crc = 0xFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x31) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


class I2CSlave:
    address = 0x00

    def start(self):
        pass

    def write(self, byte):
        pass

    def read(self):
        return 0xFF


class I2CBus:
    """Bus I2C: el maestro (chip) maneja SCL y puede tirar SDA a 0."""

    def __init__(self, slaves):
        self.slaves = {s.address: s for s in slaves}
        self.prev_scl = 1
        self.prev_sda = 1
        self.pull = 0              # el esclavo tira SDA a 0
        self.phase = "idle"
        self.bits = 0
        self.shift = 0
        self.dev = None
        self.out = 0
        self.starts = 0
        self.nacks = 0

    def step(self, scl, master_pull):
        sda = 0 if (master_pull or self.pull) else 1
        rising = scl and not self.prev_scl
        falling = (not scl) and self.prev_scl

        if scl and self.prev_scl and self.prev_sda and not sda and not self.pull:
            self.phase, self.bits, self.shift, self.pull = "addr", 0, 0, 0   # START
            self.starts += 1
            for s in self.slaves.values():
                s.start()
        elif scl and self.prev_scl and not self.prev_sda and sda:
            self.phase, self.pull = "idle", 0                                # STOP
        elif rising:
            if self.phase in ("addr", "wr"):
                self.shift = ((self.shift << 1) | sda) & 0xFF
                self.bits += 1
            elif self.phase == "rd":
                self.bits += 1
            elif self.phase == "mack":
                self.ack = (sda == 0)
        elif falling:
            if self.phase == "addr" and self.bits == 8:
                self.dev = self.slaves.get(self.shift >> 1)
                self.rw = self.shift & 1
                if self.dev:
                    self.pull, self.phase = 1, "ack_addr"
                else:
                    self.pull, self.phase = 0, "idle"
                    self.nacks += 1
            elif self.phase == "ack_addr":
                if self.rw == 0:
                    self.pull, self.phase, self.bits, self.shift = 0, "wr", 0, 0
                else:
                    self._load_byte()
            elif self.phase == "wr" and self.bits == 8:
                self.dev.write(self.shift)
                self.pull, self.phase = 1, "ack_wr"
            elif self.phase == "ack_wr":
                self.pull, self.phase, self.bits, self.shift = 0, "wr", 0, 0
            elif self.phase == "rd":
                if self.bits < 8:
                    self.pull = 0 if (self.out >> (7 - self.bits)) & 1 else 1
                else:
                    self.pull, self.phase = 0, "mack"        # el maestro responde
            elif self.phase == "mack":
                if self.ack:
                    self._load_byte()
                else:
                    self.pull, self.phase = 0, "idle"

        self.prev_scl = scl
        self.prev_sda = 0 if (master_pull or self.pull) else 1
        return self.prev_sda

    def _load_byte(self):
        self.out = self.dev.read() & 0xFF
        self.bits = 0
        self.phase = "rd"
        self.pull = 0 if (self.out >> 7) & 1 else 1


class SHT31(I2CSlave):
    address = 0x44

    def __init__(self, temp_c, rh_pct):
        self.raw_t = round((temp_c + 45) * 65535 / 175)
        self.raw_rh = round(rh_pct * 65535 / 100)
        self.cmd = []
        self.data = []
        self.measurements = 0

    def start(self):
        self.idx = 0

    def write(self, byte):
        self.cmd.append(byte)
        if self.cmd[-2:] == [0x24, 0x00]:                     # medición única
            t = [self.raw_t >> 8, self.raw_t & 0xFF]
            h = [self.raw_rh >> 8, self.raw_rh & 0xFF]
            self.data = t + [crc8_sensirion(t)] + h + [crc8_sensirion(h)]
            self.measurements += 1
            self.cmd = []

    def read(self):
        b = self.data[self.idx] if self.idx < len(self.data) else 0xFF
        self.idx += 1
        return b


class ADXL345(I2CSlave):
    address = 0x53

    def __init__(self, samples):
        self.regs = bytearray(64)
        self.regs[0x00] = 0xE5
        self.samples = samples           # lista de (x, y, z) en LSB
        self.sample_i = 0
        self.ptr = 0
        self.first = False
        self.activity = False            # vibración detectada (INT pendiente)

    @property
    def int1(self):
        enabled = (self.regs[0x2E] & 0x10) and (self.regs[0x2D] & 0x08)
        return 1 if (self.activity and enabled) else 0

    def start(self):
        self.first = True

    def write(self, byte):
        if self.first:
            self.ptr, self.first = byte & 0x3F, False
        else:
            self.regs[self.ptr] = byte
            self.ptr = (self.ptr + 1) & 0x3F

    def read(self):
        r = self.ptr
        self.ptr = (self.ptr + 1) & 0x3F
        if r == 0x30:                                        # INT_SOURCE
            v = 0x10 if self.activity else 0x00
            self.activity = False
            return v
        if 0x32 <= r <= 0x37:
            if r == 0x32:
                self.cur = self.samples[self.sample_i % len(self.samples)]
                self.sample_i += 1
            v = self.cur[(r - 0x32) // 2] & 0xFFFF
            return v & 0xFF if (r - 0x32) % 2 == 0 else v >> 8
        return self.regs[r]


def vibration_samples(n, amp_lsb, freq_ratio=0.23):
    """Vibración sinusoidal en X (con un poco en Y) sobre 1 g de gravedad en Z."""
    out = []
    for i in range(n):
        x = round(amp_lsb * math.sin(2 * math.pi * freq_ratio * i))
        y = round(0.3 * amp_lsb * math.cos(2 * math.pi * freq_ratio * i))
        out.append((x, y, 256))
    return out


# ---- Lo que DEBE imprimir el firmware (misma aritmética entera) ----
def reference_th(sht):
    t = ((sht.raw_t * 17500) >> 16) - 4500
    rh = (sht.raw_rh * 10000) >> 16

    def fmt(v):
        s = "-" if v < 0 else ""
        v = abs(v)
        return "%s%d.%02d" % (s, v // 100, v % 100)
    return "T=%s C  HR=%s %%" % (fmt(t), fmt(rh))


def reference_vib_mg(samples, shift=4):
    n = 1 << shift
    var = 0
    for axis in range(3):
        vals = [s[axis] for s in samples[:n]]
        mean = sum(vals) >> shift
        msq = sum(v * v for v in vals) >> shift
        var += msq - mean * mean
    var = max(var, 0)
    return (math.isqrt(var) * 1000) >> 8
