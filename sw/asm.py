#!/usr/bin/env python3
"""
asm.py — Mini-ensamblador RV32I educativo (sin dependencias).

Convierte un archivo .s en un .hex que el testbench carga con $readmemh
(una palabra de 32 bits por línea, little-endian).

Uso:
    python3 asm.py programa.s -o programa.hex [--list] [--rv32e]

    --rv32e   rechaza registros x16..x31 (para el núcleo de Tiny Tapeout)

Soporta:
  * Todas las instrucciones RV32I base (ALU, loads/stores, branches, saltos,
    LUI/AUIPC, ECALL/EBREAK/FENCE)
  * Extensiones de mini-rv32i: mul (de la extensión M), mac y dot4 (custom-0)
  * .insn r opcode, funct3, funct7, rd, rs1, rs2  (igual que en GNU as)
  * CSRs: csrrw/csrrs/csrrc(+i), csrr, csrw, csrs, csrc, csrwi, csrsi, csrci,
    mret, wfi, fence.i  (nombres: mstatus, mie, mtvec, mepc, mcause, mip)
  * Pseudo-instrucciones: nop, li, la, mv, not, neg, j, jr, ret, call,
    beqz, bnez, bltz, bgez, bgtz, blez, bgt, ble, bgtu, bleu, seqz, snez
  * Directivas: .text .data .globl .align .word .half .byte .ascii .asciz
    .string .space .equ
  * Etiquetas, comentarios con '#' o '//', números decimales/hex/binarios y 'c'

Es deliberadamente simple: todo va a una sola región de memoria que parte en
la dirección 0. Para algo serio usa riscv64-unknown-elf-gcc (ver Makefile).
"""
import argparse
import re
import sys

# --------------------------------------------------------------------------
# Registros
# --------------------------------------------------------------------------
ABI = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
       "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
       "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
       "t3", "t4", "t5", "t6"]
REGS = {name: i for i, name in enumerate(ABI)}
REGS.update({f"x{i}": i for i in range(32)})
REGS["fp"] = 8

# --------------------------------------------------------------------------
# Tablas de instrucciones: (opcode, funct3, funct7)
# --------------------------------------------------------------------------
R_TYPE = {
    "add": (0x33, 0, 0x00), "sub": (0x33, 0, 0x20), "sll": (0x33, 1, 0x00),
    "slt": (0x33, 2, 0x00), "sltu": (0x33, 3, 0x00), "xor": (0x33, 4, 0x00),
    "srl": (0x33, 5, 0x00), "sra": (0x33, 5, 0x20), "or": (0x33, 6, 0x00),
    "and": (0x33, 7, 0x00),
    # Extensión M (solo multiplicación baja)
    "mul": (0x33, 0, 0x01),
    # Extensión propia en el espacio custom-0: rd = rd + rs1 * rs2
    "mac": (0x0B, 0, 0x00),
    # TinyML (v5): rd = rd + Σ int8(rs1.byte[i]) * int8(rs2.byte[i]), i = 0..3
    "dot4": (0x0B, 1, 0x00),
}
I_ALU = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}
I_SHIFT = {"slli": (1, 0x00), "srli": (5, 0x00), "srai": (5, 0x20)}
LOADS = {"lb": 0, "lh": 1, "lw": 2, "lbu": 4, "lhu": 5}
STORES = {"sb": 0, "sh": 1, "sw": 2}
BRANCHES = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}

# CSRs de modo máquina (los que implementa mini-rv32e v2)
CSRS = {"mstatus": 0x300, "mie": 0x304, "mtvec": 0x305, "mscratch": 0x340,
        "mepc": 0x341, "mcause": 0x342, "mip": 0x344}
CSR_OPS = {"csrrw": 1, "csrrs": 2, "csrrc": 3, "csrrwi": 5, "csrrsi": 6, "csrrci": 7}


class AsmError(Exception):
    pass


# --------------------------------------------------------------------------
# Codificadores por formato
# --------------------------------------------------------------------------
def check_range(val, bits, signed, what):
    if signed:
        lo, hi = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    else:
        lo, hi = 0, (1 << bits) - 1
    if not lo <= val <= hi:
        raise AsmError(f"{what} fuera de rango: {val} (permitido {lo}..{hi})")


def enc_r(op, f3, f7, rd, rs1, rs2):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_i(op, f3, rd, rs1, imm):
    check_range(imm, 12, True, "inmediato I")
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def enc_s(op, f3, rs1, rs2, imm):
    check_range(imm, 12, True, "inmediato S")
    imm &= 0xFFF
    return ((imm >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | \
           ((imm & 0x1F) << 7) | op


def enc_b(op, f3, rs1, rs2, off):
    check_range(off, 13, True, "offset de branch")
    if off & 1:
        raise AsmError("offset de branch impar")
    o = off & 0x1FFF
    return (((o >> 12) & 1) << 31) | (((o >> 5) & 0x3F) << 25) | (rs2 << 20) | \
           (rs1 << 15) | (f3 << 12) | (((o >> 1) & 0xF) << 8) | \
           (((o >> 11) & 1) << 7) | op


def enc_u(op, rd, imm20):
    check_range(imm20, 20, False, "inmediato U")
    return (imm20 << 12) | (rd << 7) | op


def enc_j(op, rd, off):
    check_range(off, 21, True, "offset de JAL")
    if off & 1:
        raise AsmError("offset de JAL impar")
    o = off & 0x1FFFFF
    return (((o >> 20) & 1) << 31) | (((o >> 1) & 0x3FF) << 21) | \
           (((o >> 11) & 1) << 20) | (((o >> 12) & 0xFF) << 12) | (rd << 7) | op


def hi_lo(value):
    """Parte un valor de 32 bits en (hi20, lo12) para LUI+ADDI."""
    value &= 0xFFFFFFFF
    hi = ((value + 0x800) >> 12) & 0xFFFFF
    lo = value & 0xFFF
    if lo >= 0x800:
        lo -= 0x1000
    return hi, lo


# --------------------------------------------------------------------------
# Ensamblador de dos pasadas
# --------------------------------------------------------------------------
class Assembler:
    def __init__(self, rv32e=False):
        self.rv32e = rv32e
        self.symbols = {}
        self.out = bytearray()
        self.listing = []

    # ---- utilidades de parsing ----
    def reg(self, tok):
        tok = tok.strip().lower()
        if tok not in REGS:
            raise AsmError(f"registro desconocido: '{tok}'")
        if self.rv32e and REGS[tok] >= 16:
            raise AsmError(f"'{tok}' (x{REGS[tok]}) no existe en RV32E (solo x0..x15)")
        return REGS[tok]

    def value(self, tok, final=True):
        tok = tok.strip()
        if re.fullmatch(r"'(\\?.)'", tok):
            ch = tok[1:-1]
            return ord(bytes(ch, "utf-8").decode("unicode_escape"))
        try:
            return int(tok, 0)
        except ValueError:
            pass
        if tok in self.symbols:
            return self.symbols[tok]
        if not final:
            return 0          # primera pasada: la etiqueta aún no existe
        raise AsmError(f"símbolo o número inválido: '{tok}'")

    def mem_operand(self, tok, final):
        m = re.fullmatch(r"(.*)\((\w+)\)", tok.strip())
        if not m:
            raise AsmError(f"se esperaba offset(reg), se obtuvo '{tok}'")
        off = m.group(1).strip() or "0"
        return self.value(off, final), self.reg(m.group(2))

    @staticmethod
    def split_ops(rest):
        """Separa operandos por comas, respetando literales como ','."""
        if not rest.strip():
            return []
        ops, cur, quote = [], "", False
        for ch in rest:
            if ch == "'":
                quote = not quote
            if ch == "," and not quote:
                ops.append(cur.strip())
                cur = ""
            else:
                cur += ch
        ops.append(cur.strip())
        return ops

    # ---- tamaño de cada línea (pasada 1) ----
    def size_of(self, mnem, ops, pc):
        if mnem == "li":
            v = self.value(ops[1], final=False)
            return 4 if -2048 <= v <= 2047 else 8
        if mnem == "la":
            return 8
        return 4

    # ---- codificación de una instrucción (pasada 2) ----
    def encode(self, mnem, ops, pc):
        v = lambda t: self.value(t, final=True)  # noqa: E731
        rel = lambda t: v(t) - pc                 # noqa: E731
        R = self.reg

        # --- pseudo-instrucciones ---
        if mnem == "nop":
            return [enc_i(0x13, 0, 0, 0, 0)]
        if mnem == "li":
            rd, imm = R(ops[0]), v(ops[1])
            if -2048 <= imm <= 2047:
                return [enc_i(0x13, 0, rd, 0, imm)]
            hi, lo = hi_lo(imm)
            return [enc_u(0x37, rd, hi), enc_i(0x13, 0, rd, rd, lo)]
        if mnem == "la":                          # dirección absoluta
            rd = R(ops[0])
            hi, lo = hi_lo(v(ops[1]))
            return [enc_u(0x37, rd, hi), enc_i(0x13, 0, rd, rd, lo)]
        if mnem == "mv":
            return [enc_i(0x13, 0, R(ops[0]), R(ops[1]), 0)]
        if mnem == "not":
            return [enc_i(0x13, 4, R(ops[0]), R(ops[1]), -1)]
        if mnem == "neg":
            return [enc_r(0x33, 0, 0x20, R(ops[0]), 0, R(ops[1]))]
        if mnem == "seqz":
            return [enc_i(0x13, 3, R(ops[0]), R(ops[1]), 1)]
        if mnem == "snez":
            return [enc_r(0x33, 3, 0, R(ops[0]), 0, R(ops[1]))]
        if mnem == "j":
            return [enc_j(0x6F, 0, rel(ops[0]))]
        if mnem == "call":
            return [enc_j(0x6F, 1, rel(ops[0]))]
        if mnem == "jr":
            return [enc_i(0x67, 0, 0, R(ops[0]), 0)]
        if mnem == "ret":
            return [enc_i(0x67, 0, 0, 1, 0)]
        if mnem == "beqz":
            return [enc_b(0x63, 0, R(ops[0]), 0, rel(ops[1]))]
        if mnem == "bnez":
            return [enc_b(0x63, 1, R(ops[0]), 0, rel(ops[1]))]
        zero_cmp = {"bltz": (4, False), "bgez": (5, False), "bgtz": (4, True), "blez": (5, True)}
        if mnem in zero_cmp:                      # bltz a,L == blt a,x0,L ; bgtz a,L == blt x0,a,L
            f3, swap = zero_cmp[mnem]
            r = R(ops[0])
            return [enc_b(0x63, f3, 0 if swap else r, r if swap else 0, rel(ops[1]))]
        swapped = {"bgt": 4, "ble": 5, "bgtu": 6, "bleu": 7}
        if mnem in swapped:                       # bgt a,b == blt b,a
            return [enc_b(0x63, swapped[mnem], R(ops[1]), R(ops[0]), rel(ops[2]))]

        # --- instrucciones reales ---
        if mnem in R_TYPE:
            op, f3, f7 = R_TYPE[mnem]
            return [enc_r(op, f3, f7, R(ops[0]), R(ops[1]), R(ops[2]))]
        if mnem in I_ALU:
            return [enc_i(0x13, I_ALU[mnem], R(ops[0]), R(ops[1]), v(ops[2]))]
        if mnem in I_SHIFT:
            f3, f7 = I_SHIFT[mnem]
            sh = v(ops[2])
            check_range(sh, 5, False, "shamt")
            return [enc_r(0x13, f3, f7, R(ops[0]), R(ops[1]), sh)]
        if mnem in LOADS:
            off, base = self.mem_operand(ops[1], True)
            return [enc_i(0x03, LOADS[mnem], R(ops[0]), base, off)]
        if mnem in STORES:
            off, base = self.mem_operand(ops[1], True)
            return [enc_s(0x23, STORES[mnem], base, R(ops[0]), off)]
        if mnem in BRANCHES:
            return [enc_b(0x63, BRANCHES[mnem], R(ops[0]), R(ops[1]), rel(ops[2]))]
        if mnem == "jal":
            if len(ops) == 1:
                return [enc_j(0x6F, 1, rel(ops[0]))]
            return [enc_j(0x6F, R(ops[0]), rel(ops[1]))]
        if mnem == "jalr":
            if len(ops) == 1:                     # jalr rs
                return [enc_i(0x67, 0, 1, R(ops[0]), 0)]
            if len(ops) == 2:                     # jalr rd, off(rs1)
                off, base = self.mem_operand(ops[1], True)
                return [enc_i(0x67, 0, R(ops[0]), base, off)]
            return [enc_i(0x67, 0, R(ops[0]), R(ops[1]), v(ops[2]))]
        if mnem == "lui":
            return [enc_u(0x37, R(ops[0]), v(ops[1]) & 0xFFFFF)]
        if mnem == "auipc":
            return [enc_u(0x17, R(ops[0]), v(ops[1]) & 0xFFFFF)]
        # --- CSRs y sistema ---
        def csr(tok):
            t = tok.strip().lower()
            c = CSRS[t] if t in CSRS else v(tok)
            check_range(c, 12, False, "número de CSR")
            return c

        def enc_csr(f3, rd, c, src):
            return (c << 20) | (src << 15) | (f3 << 12) | (rd << 7) | 0x73

        if mnem in CSR_OPS:
            f3 = CSR_OPS[mnem]
            if f3 & 4:
                z = v(ops[2]); check_range(z, 5, False, "inmediato de CSR")
                return [enc_csr(f3, R(ops[0]), csr(ops[1]), z)]
            return [enc_csr(f3, R(ops[0]), csr(ops[1]), R(ops[2]))]
        if mnem == "csrr":
            return [enc_csr(2, R(ops[0]), csr(ops[1]), 0)]
        pseudo_csr = {"csrw": 1, "csrs": 2, "csrc": 3}
        if mnem in pseudo_csr:
            return [enc_csr(pseudo_csr[mnem], 0, csr(ops[0]), R(ops[1]))]
        pseudo_csri = {"csrwi": 5, "csrsi": 6, "csrci": 7}
        if mnem in pseudo_csri:
            z = v(ops[1]); check_range(z, 5, False, "inmediato de CSR")
            return [enc_csr(pseudo_csri[mnem], 0, csr(ops[0]), z)]
        if mnem == "mret":
            return [0x30200073]
        if mnem == "wfi":
            return [0x10500073]
        if mnem == "fence.i":
            return [0x0000100F]

        if mnem == ".insn":                       # .insn r op, f3, f7, rd, rs1, rs2
            if ops[0].lower() != "r":
                raise AsmError("solo se soporta .insn r")
            return [enc_r(v(ops[1]), v(ops[2]), v(ops[3]), R(ops[4]), R(ops[5]), R(ops[6]))]
        if mnem == "ecall":
            return [0x00000073]
        if mnem == "ebreak":
            return [0x00100073]
        if mnem == "fence":
            return [0x0FF0000F]
        raise AsmError(f"instrucción desconocida: '{mnem}'")

    # ---- directivas de datos ----
    def directive(self, name, rest, final, emit):
        if name in (".text", ".data", ".globl", ".global", ".section", ".option"):
            return
        if name == ".equ":
            sym, val = [t.strip() for t in rest.split(",", 1)]
            self.symbols[sym] = self.value(val, final)
            return
        if name == ".align":                      # .align n -> alinear a 2^n
            n = 1 << self.value(rest)
            while len(self.out) % n:
                emit(b"\x00")
            return
        if name == ".space":
            emit(b"\x00" * self.value(rest))
            return
        sizes = {".word": 4, ".half": 2, ".byte": 1}
        if name in sizes:
            for tok in self.split_ops(rest):
                val = self.value(tok, final) & ((1 << (8 * sizes[name])) - 1)
                emit(val.to_bytes(sizes[name], "little"))
            return
        if name in (".ascii", ".asciz", ".string"):
            m = re.fullmatch(r'\s*"(.*)"\s*', rest)
            if not m:
                raise AsmError(f"{name} espera un string entre comillas")
            data = bytes(m.group(1), "utf-8").decode("unicode_escape").encode("latin-1")
            if name != ".ascii":
                data += b"\x00"
            emit(data)
            return
        raise AsmError(f"directiva desconocida: '{name}'")

    # ---- recorrido del archivo ----
    def run_pass(self, lines, final):
        self.out = bytearray()
        self.listing = []

        def emit(b):
            self.out.extend(b)

        for lineno, raw in enumerate(lines, 1):
            line = re.split(r"#|//", raw, maxsplit=1)[0].strip()
            try:
                while True:                       # una o más etiquetas al inicio
                    m = re.match(r"^([A-Za-z_.][\w.]*)\s*:(.*)$", line)
                    if not m:
                        break
                    label = m.group(1)
                    if not final and label in self.symbols:
                        raise AsmError(f"etiqueta duplicada: '{label}'")
                    self.symbols[label] = len(self.out)
                    line = m.group(2).strip()
                if not line:
                    continue
                parts = line.split(None, 1)
                mnem = parts[0].lower()
                rest = parts[1] if len(parts) > 1 else ""
                if mnem.startswith(".") and mnem != ".insn":
                    self.directive(mnem, rest, final, emit)
                    continue
                ops = self.split_ops(rest)
                if mnem == ".insn":                    # ".insn r ..." -> ops[0] = "r"
                    first, _, tail = rest.partition(" ")
                    ops = [first] + self.split_ops(tail)
                pc = len(self.out)
                if pc % 4:
                    raise AsmError("instrucción no alineada a 4 bytes (falta .align 2)")
                if final:
                    words = self.encode(mnem, ops, pc)
                    for w in words:
                        emit(w.to_bytes(4, "little"))
                    self.listing.append((pc, words, raw.rstrip()))
                else:
                    emit(b"\x00" * self.size_of(mnem, ops, pc))
            except (AsmError, IndexError) as e:
                msg = str(e) if isinstance(e, AsmError) else "faltan operandos"
                raise AsmError(f"línea {lineno}: {msg}\n    {raw.rstrip()}") from None

    def assemble(self, text):
        lines = text.splitlines()
        self.run_pass(lines, final=False)   # pasada 1: direcciones de etiquetas
        self.run_pass(lines, final=True)    # pasada 2: codificación
        while len(self.out) % 4:
            self.out.append(0)
        return bytes(self.out)


def to_hex_words(data):
    return "\n".join(f"{int.from_bytes(data[i:i+4], 'little'):08x}"
                     for i in range(0, len(data), 4)) + "\n"


def main():
    ap = argparse.ArgumentParser(description="Mini-ensamblador RV32I")
    ap.add_argument("source")
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--list", action="store_true", help="mostrar listado")
    ap.add_argument("--rv32e", action="store_true", help="solo registros x0..x15")
    args = ap.parse_args()

    asm = Assembler(rv32e=args.rv32e)
    try:
        with open(args.source, encoding="utf-8") as f:
            data = asm.assemble(f.read())
    except AsmError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(1)

    with open(args.output, "w") as f:
        f.write(to_hex_words(data))

    if args.list:
        for pc, words, src in asm.listing:
            print(f"{pc:08x}: {words[0]:08x}   {src.strip()}")
            for i, w in enumerate(words[1:], 1):
                print(f"{pc + 4*i:08x}: {w:08x}")
    print(f"{args.source} -> {args.output}: {len(data)} bytes, "
          f"{len(data)//4} palabras", file=sys.stderr)


if __name__ == "__main__":
    main()
