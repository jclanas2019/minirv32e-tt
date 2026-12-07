# GENERADO por sw/fastvariant.py desde sw/sensores_hw_20mhz.s.tmp (QSPI_CFG = 0x6F)
# GENERADO por sw/config.py desde sw/sensores_hw.s con CLK_KHZ=20000 UART_CFG=174 I2C_DIV_CFG=25 REPORTES=0 — no editar
# =============================================================================
# sensores_hw.s — Nodo T/HR/vibración con I2C de hardware y PILA INTERNA (v4)
# -----------------------------------------------------------------------------
# Mismo comportamiento, mismos pines y mismo circuito que sw/sensores.s (I2C por
# software), pero cada transacción I2C la hace el periférico mientras el
# procesador DUERME:
#
#     escribir I2C_CMD  ->  wfi  ...(el hardware transfiere)...  ->  "done"
#
# Además el búfer de 8 bytes entrega X/Y/Z del ADXL345 ya armados en dos
# palabras: no hay que juntar bytes.
#
# v4: la pila vive en la RAM interna de 1 ciclo (STACK_TOP = 0x2000_0040, 64 B).
# La cadena de llamadas más profunda (vib_measure -> print_perf -> putdec) usa
# 48 bytes. Con STACK_TOP = 0x3ff0 la pila vuelve a la memoria externa (v3).
#
# Registros globales: s0 = periféricos, s1 = próximo reporte de T/HR,
#                     gp = eventos de vibración, a3 = reportes enviados.
# =============================================================================
        .equ P,            0x10000000
        .equ UART_DATA,    0x00
        .equ UART_DIV,     0x08
        .equ GPIO_OUT,     0x0C
        .equ CYCLES,       0x14
        .equ SLEEP_CYCLES, 0x18
        .equ IRQ_EN,       0x1C
        .equ IRQ_PENDING,  0x20
        .equ MTIME,        0x24
        .equ MTIMECMP,     0x28
        .equ PWM_CTRL,     0x2C
        .equ PWM_PERIOD,   0x30
        .equ PWM_DUTY0,    0x34
        .equ I2C_CMD,      0x40
        .equ I2C_STATUS,   0x44
        .equ I2C_CFG,      0x48
        .equ I2C_BUF0,     0x4C
        .equ I2C_BUF1,     0x50

        # ---- Configuración ----
        .equ CLK_KHZ,      20000         # ciclos de reloj por ms: 20000 a 20 MHz
        .equ UART_CFG,     174          # ciclos por bit: 174 = 115200 baud a 20 MHz
        .equ I2C_DIV_CFG,  25          # ciclos por cuarto de bit: 25 = 200 kHz a 20 MHz
        .equ PERIODO_MS,   2000
        .equ REPORTES,     0          # 0 = para siempre
        .equ VIB_N,        16
        .equ VIB_SHIFT,    4
        .equ VIB_ODR_MS,   10
        .equ ALARMA_MG,    150
        .equ STACK_TOP,    0x20000040 # RAM interna (v4); 0x3ff0 = memoria externa
        .equ PERF,         1          # 1 = informar ciclos activos/totales de cada medición

        .equ SHT31,        0x44
        .equ ADXL,         0x53

_start:
        li   t0, 0x10000000            # (fastvariant.py)
        li   t1, 0x6F
        sw   t1, 0x3C(t0)              # QSPI_CFG: SCK rápido
        li   sp, STACK_TOP
        li   s0, P
        li   t0, UART_CFG
        sw   t0, UART_DIV(s0)
        li   t0, I2C_DIV_CFG
        li   t1, 0x80000000
        or   t0, t0, t1
        sw   t0, I2C_CFG(s0)           # I2C de hardware: toma uo_out[4] y [5]
        li   gp, 0
        li   a3, 0

        li   t0, 256
        sw   t0, PWM_PERIOD(s0)
        li   t0, 1
        sw   t0, PWM_CTRL(s0)
        li   t0, 6
        sw   t0, IRQ_EN(s0)            # despiertan: flanco en ui_in[0] e I2C terminado
        li   t0, 0x880
        csrw mie, t0                   # timer + externa (MIE = 0: solo despiertan)

        la   a0, msg_hola
        call puts
        call adxl_init
        mv   a4, a0
        la   a0, msg_id
        call puts
        mv   a0, a4
        call putdec
        la   a0, msg_id2
        call puts

        lw   s1, MTIME(s0)
        sw   s1, MTIMECMP(s0)

main_loop:
        wfi                            # ======== durmiendo ========
        lw   t0, IRQ_PENDING(s0)
        andi t0, t0, 2
        beqz t0, check_time
        li   t0, 2
        sw   t0, IRQ_PENDING(s0)
        call vib_measure
check_time:
        lw   t0, MTIME(s0)
        sub  t0, t0, s1
        bltz t0, main_loop
        li   t0, PERIODO_MS
        li   t1, CLK_KHZ
        mul  t0, t0, t1
        add  s1, s1, t0
        sw   s1, MTIMECMP(s0)
        call th_report
        addi a3, a3, 1
        li   t0, REPORTES
        beqz t0, main_loop
        blt  a3, t0, main_loop
        la   a0, msg_fin
        call puts
        li   a0, 0
        ecall

# =============================================================================
# I2C de hardware
# =============================================================================
# i2c_xfer(a0 = dirección | bytes_a_escribir << 8 | bytes_a_leer << 12)
#   -> a0 = 0 si todo bien, 1 si un esclavo no respondió (NACK)
#   Los datos van y vienen por I2C_BUF0/I2C_BUF1. Usa t0, t1.
#
# IMPORTANTE: WFI despierta con CUALQUIER interrupción habilitada en mie. Si el
# timer ya está vencido (p. ej. tocaba reportar T/HR), WFI volvería de inmediato
# una y otra vez: el procesador "esperaría despierto". Por eso, mientras espera
# al I2C, se apaga el timer en mie (MTIE) y se vuelve a encender al final.
i2c_xfer:
        li   t1, 0x80
        csrc mie, t1                   # mientras tanto, el timer no despierta
        sw   a0, I2C_CMD(s0)           # el hardware empieza solo ...
ix_wait:
        wfi                            # ... y el procesador se duerme
        lw   t0, I2C_STATUS(s0)
        andi t1, t0, 2
        beqz t1, ix_wait               # despertó por otra cosa: seguir durmiendo
        li   t1, 2
        sw   t1, I2C_STATUS(s0)        # limpiar "done"
        li   t1, 0x80
        csrs mie, t1                   # timer habilitado otra vez
        srli a0, t0, 2
        andi a0, a0, 1
        ret

# =============================================================================
# Temperatura y humedad
# =============================================================================
th_report:
        addi sp, sp, -16
        sw   ra, 12(sp)
        call perf_begin                # guarda CYCLES y SLEEP_CYCLES en 4(sp), 8(sp)
        call sht31_read                # a0 = T (centésimas °C), a1 = HR (centésimas %)
        call perf_end                  # 4(sp) = ciclos totales, 8(sp) = activos
        bnez a2, th_err
        sw   a1, 0(sp)
        mv   a4, a0
        la   a0, msg_t
        call puts
        mv   a0, a4
        call put_fixed2
        la   a0, msg_hr
        call puts
        lw   a0, 0(sp)
        call put_fixed2
        la   a0, msg_pct
        call puts
        lw   a0, 8(sp)
        lw   a1, 4(sp)
        call print_perf
        j    th_end
th_err:
        la   a0, msg_sht_err
        call puts
th_end:
        lw   ra, 12(sp)
        addi sp, sp, 16
        ret

# perf_begin / perf_end: miden una operación con los contadores del chip.
# Usan las palabras 4(sp) y 8(sp) del MARCO DEL QUE LLAMA (no tocan a0..a2).
perf_begin:
        lw   t0, CYCLES(s0)
        sw   t0, 4(sp)
        lw   t0, SLEEP_CYCLES(s0)
        sw   t0, 8(sp)
        ret
perf_end:
        lw   t0, CYCLES(s0)
        lw   t1, 4(sp)
        sub  t0, t0, t1                # total
        sw   t0, 4(sp)
        lw   t1, SLEEP_CYCLES(s0)
        lw   t2, 8(sp)
        sub  t1, t1, t2                # dormido
        sub  t1, t0, t1                # activo = total - dormido
        sw   t1, 8(sp)
        ret

# print_perf(a0 = activos, a1 = totales): "  [medicion: activo=A de T ciclos]"
print_perf:
        li   t0, PERF
        beqz t0, pp_end
        addi sp, sp, -8
        sw   ra, 4(sp)
        sw   a1, 0(sp)
        mv   a4, a0
        la   a0, msg_perf1
        call puts
        mv   a0, a4
        call putdec
        la   a0, msg_perf2
        call puts
        lw   a0, 0(sp)
        call putdec
        la   a0, msg_perf3
        call puts
        lw   ra, 4(sp)
        addi sp, sp, 8
pp_end:
        ret

# sht31_read -> a0 = T*100, a1 = HR*100, a2 = 0 si OK (1 = sin respuesta, 2 = CRC)
sht31_read:
        addi sp, sp, -12
        sw   ra, 8(sp)
        li   t0, 0x0024                # comando 0x24 0x00 (bytes 0 y 1 del búfer)
        sw   t0, I2C_BUF0(s0)
        li   a0, 0x244                 # SHT31, escribir 2, leer 0
        call i2c_xfer
        bnez a0, sr_nodev
        li   a0, 20                    # la medición toma ~15 ms: dormir 20 ms
        call wait_ms
        li   a0, 0x6044                # SHT31, escribir 0, leer 6
        call i2c_xfer
        bnez a0, sr_nodev
        lw   t0, I2C_BUF0(s0)          # bytes 0..5 a la pila para el CRC
        sw   t0, 0(sp)
        lw   t0, I2C_BUF1(s0)
        sw   t0, 4(sp)

        mv   a0, sp
        call crc8
        lbu  t0, 2(sp)
        bne  a0, t0, sr_crc
        addi a0, sp, 3
        call crc8
        lbu  t0, 5(sp)
        bne  a0, t0, sr_crc

        lbu  t0, 0(sp)                 # T = -45 + 175 * raw / 65536
        lbu  t1, 1(sp)
        slli t0, t0, 8
        or   t0, t0, t1
        li   t1, 17500
        mul  t0, t0, t1
        srli t0, t0, 16
        li   t1, -4500
        add  a0, t0, t1
        lbu  t0, 3(sp)                 # HR = 100 * raw / 65536
        lbu  t1, 4(sp)
        slli t0, t0, 8
        or   t0, t0, t1
        li   t1, 10000
        mul  t0, t0, t1
        srli a1, t0, 16
        li   a2, 0
        j    sr_end
sr_nodev:
        li   a2, 1
        j    sr_end
sr_crc:
        li   a2, 2
sr_end:
        lw   ra, 8(sp)
        addi sp, sp, 12
        ret

# crc8(a0 = puntero a 2 bytes) -> a0. Polinomio 0x31, valor inicial 0xFF (Sensirion)
crc8:
        li   a1, 0xFF
        li   t2, 2
c_byte:
        lbu  t0, 0(a0)
        xor  a1, a1, t0
        li   t1, 8
c_bit:
        andi t0, a1, 0x80
        slli a1, a1, 1
        beqz t0, c_nox
        xori a1, a1, 0x31
c_nox:
        andi a1, a1, 0xFF
        addi t1, t1, -1
        bnez t1, c_bit
        addi a0, a0, 1
        addi t2, t2, -1
        bnez t2, c_byte
        mv   a0, a1
        ret

# =============================================================================
# Vibración (ADXL345)
# =============================================================================
# adxl_init -> a0 = DEVID (debe ser 229 = 0xE5)
adxl_init:
        addi sp, sp, -8
        sw   ra, 4(sp)
        li   a0, 0x00
        call adxl_rd
        sw   a0, 0(sp)
        li   a0, 0x31                  # DATA_FORMAT: resolución completa, ±2 g
        li   a1, 0x08                  # (1 LSB = 3,9 mg)
        call adxl_wr
        li   a0, 0x2C                  # BW_RATE: 100 muestras/s
        li   a1, 0x0A
        call adxl_wr
        li   a0, 0x24                  # THRESH_ACT: 4 x 62,5 mg = 250 mg
        li   a1, 0x04
        call adxl_wr
        li   a0, 0x27                  # ACT_INACT_CTL: actividad en X, Y, Z,
        li   a1, 0xF0                  # acoplada en AC (ignora la gravedad)
        call adxl_wr
        li   a0, 0x2F                  # INT_MAP: todo a INT1
        li   a1, 0x00
        call adxl_wr
        li   a0, 0x2E                  # INT_ENABLE: actividad
        li   a1, 0x10
        call adxl_wr
        li   a0, 0x2D                  # POWER_CTL: medir
        li   a1, 0x08
        call adxl_wr
        lw   a0, 0(sp)
        lw   ra, 4(sp)
        addi sp, sp, 8
        ret

# vib_measure: VIB_N muestras de X, Y, Z -> RMS de la parte variable (mg)
#   var = Σ_ejes ( media(v²) - media(v)² )      rms = √var
# Las 6 sumas viven en REGISTROS (a1 a2 | a5 tp | s1 gp), no en la pila: la
# pila está en memoria externa y cada acceso cuesta ~60 ciclos. s1 y gp son
# globales, así que se guardan al entrar y se restauran antes de imprimir.
# Marco: 4(sp), 8(sp) = medición de ciclos (perf); 12 = ra; 16 = s1; 20 = gp
vib_measure:
        addi sp, sp, -24
        sw   ra, 12(sp)
        sw   s1, 16(sp)
        sw   gp, 20(sp)
        call perf_begin
        li   a0, 0x30                  # leer INT_SOURCE: baja el pin INT1
        call adxl_rd
        li   a1, 0                     # Σx
        li   a2, 0                     # Σx²
        li   a5, 0                     # Σy
        li   tp, 0                     # Σy²
        li   s1, 0                     # Σz
        li   gp, 0                     # Σz²
        li   a4, VIB_N
vm_loop:
        li   a0, VIB_ODR_MS
        call wait_ms                   # usa a0, t0..t2
        li   t0, 0x32                  # leer 6 bytes desde DATAX0
        sw   t0, I2C_BUF0(s0)
        li   a0, 0x6153                # ADXL345, escribir 1, leer 6
        call i2c_xfer                  # usa a0, t0, t1
        lw   t2, I2C_BUF0(s0)          # {Y1 Y0 X1 X0}
        slli t0, t2, 16
        srai t0, t0, 16                # X con signo
        add  a1, a1, t0
        mac  a2, t0, t0                # Σx² += x·x   (instrucción propia)
        srai t0, t2, 16                # Y con signo
        add  a5, a5, t0
        mac  tp, t0, t0
        lw   t2, I2C_BUF1(s0)          # {.. .. Z1 Z0}
        slli t0, t2, 16
        srai t0, t0, 16                # Z con signo
        add  s1, s1, t0
        mac  gp, t0, t0
        addi a4, a4, -1
        bnez a4, vm_loop

        srai t0, a1, VIB_SHIFT         # varianza total
        mul  t0, t0, t0
        srli a4, a2, VIB_SHIFT
        sub  a4, a4, t0
        srai t0, a5, VIB_SHIFT
        mul  t0, t0, t0
        srli t1, tp, VIB_SHIFT
        sub  t1, t1, t0
        add  a4, a4, t1
        srai t0, s1, VIB_SHIFT
        mul  t0, t0, t0
        srli t1, gp, VIB_SHIFT
        sub  t1, t1, t0
        add  a4, a4, t1
        lw   s1, 16(sp)                # restaurar globales
        lw   gp, 20(sp)
        bgez a4, vm_pos
        li   a4, 0
vm_pos:
        mv   a0, a4
        call isqrt
        li   t0, 1000
        mul  a0, a0, t0
        srli a5, a0, 8                 # mg = LSB * 1000 / 256  (3,9 mg/LSB)
        call perf_end                  # 4(sp) = total, 8(sp) = activo
        addi gp, gp, 1

        la   a0, msg_vib
        call puts
        mv   a0, a5
        call putdec
        la   a0, msg_vib2
        call puts
        mv   a0, gp
        call putdec

        lw   t1, GPIO_OUT(s0)          # alarma
        li   t0, ALARMA_MG
        blt  a5, t0, vm_ok
        ori  t1, t1, 4
        sw   t1, GPIO_OUT(s0)
        la   a0, msg_alarma
        call puts
        j    vm_led
vm_ok:
        andi t1, t1, -5
        sw   t1, GPIO_OUT(s0)
        la   a0, msg_nl
        call puts
vm_led:
        lw   a0, 8(sp)
        lw   a1, 4(sp)
        call print_perf
        mv   t0, a5                    # brillo del LED: min(mg, 255)
        li   t1, 255
        ble  t0, t1, vm_duty
        mv   t0, t1
vm_duty:
        sw   t0, PWM_DUTY0(s0)
        lw   ra, 12(sp)
        addi sp, sp, 24
        ret

# isqrt(a0) -> a0 = parte entera de √a0   (bit a bit, sin división)
isqrt:
        li   t0, 0
        li   t1, 0x40000000
is_top:
        bleu t1, a0, is_loop
        srli t1, t1, 2
        bnez t1, is_top
is_loop:
        beqz t1, is_end
        add  t2, t0, t1
        bltu a0, t2, is_else
        sub  a0, a0, t2
        srli t0, t0, 1
        add  t0, t0, t1
        j    is_next
is_else:
        srli t0, t0, 1
is_next:
        srli t1, t1, 2
        j    is_loop
is_end:
        mv   a0, t0
        ret

# adxl_wr(a0 = registro, a1 = valor)
adxl_wr:
        addi sp, sp, -4
        sw   ra, 0(sp)
        slli a1, a1, 8
        or   a0, a0, a1
        sw   a0, I2C_BUF0(s0)          # byte 0 = registro, byte 1 = valor
        li   a0, 0x253                 # ADXL345, escribir 2, leer 0
        call i2c_xfer
        lw   ra, 0(sp)
        addi sp, sp, 4
        ret

# adxl_rd(a0 = registro) -> a0 = valor   (escribe el registro, START repetido, lee 1)
adxl_rd:
        addi sp, sp, -4
        sw   ra, 0(sp)
        sw   a0, I2C_BUF0(s0)
        li   a0, 0x1153                # ADXL345, escribir 1, leer 1
        call i2c_xfer
        lw   a0, I2C_BUF0(s0)
        andi a0, a0, 0xFF
        lw   ra, 0(sp)
        addi sp, sp, 4
        ret

# =============================================================================
# Utilidades
# =============================================================================
# wait_ms(a0): dormir a0 milisegundos (usa el timer y restaura MTIMECMP).
# Mientras espera apaga la interrupción externa (MEIE): una vibración nueva
# queda anotada en IRQ_PENDING para después, pero no lo despierta en vano.
wait_ms:
        li   t0, CLK_KHZ
        mul  a0, a0, t0
        lw   t1, MTIME(s0)
        add  a0, a0, t1
        lw   t2, MTIMECMP(s0)
        sw   a0, MTIMECMP(s0)
        li   t0, 0x800
        csrc mie, t0                   # solo despierta el timer
wm_loop:
        wfi
        lw   t1, MTIME(s0)
        sub  t1, t1, a0
        bltz t1, wm_loop
        sw   t2, MTIMECMP(s0)
        li   t0, 0x800
        csrs mie, t0
        ret

# put_fixed2(a0 = valor en centésimas, con signo): imprime "23.45"
put_fixed2:
        addi sp, sp, -8
        sw   ra, 4(sp)
        bgez a0, pf_pos
        sw   a0, 0(sp)
        li   a0, '-'
        call putc
        lw   a0, 0(sp)
        neg  a0, a0
pf_pos:
        li   a1, 100
        call udiv
        sw   a1, 0(sp)
        call putdec
        li   a0, '.'
        call putc
        lw   a0, 0(sp)
        li   t0, 10
        bge  a0, t0, pf_two
        li   a0, '0'
        call putc
        lw   a0, 0(sp)
pf_two:
        call putdec
        lw   ra, 4(sp)
        addi sp, sp, 8
        ret

# udiv: a0 = a0 / a1, a1 = a0 % a1   (usa t0, t1, t2, a2)
udiv:
        li   t0, 0
        li   t1, 0
        li   t2, 32
udiv_loop:
        slli t1, t1, 1
        srli a2, a0, 31
        or   t1, t1, a2
        slli a0, a0, 1
        slli t0, t0, 1
        bltu t1, a1, udiv_skip
        sub  t1, t1, a1
        ori  t0, t0, 1
udiv_skip:
        addi t2, t2, -1
        bnez t2, udiv_loop
        mv   a0, t0
        mv   a1, t1
        ret

# putdec(a0): decimal sin signo (usa tp, a0, a1, a2 y la pila)
putdec:
        addi sp, sp, -16
        sw   ra, 12(sp)
        addi tp, sp, 11
        sb   zero, 0(tp)
pd_loop:
        li   a1, 10
        call udiv
        addi a1, a1, 48
        addi tp, tp, -1
        sb   a1, 0(tp)
        bnez a0, pd_loop
        mv   a0, tp
        call puts
        lw   ra, 12(sp)
        addi sp, sp, 16
        ret

putc:
        li   t0, P
        sw   a0, UART_DATA(t0)
        ret

puts:
        li   t0, P
puts_loop:
        lbu  t1, 0(a0)
        beqz t1, puts_end
        sw   t1, UART_DATA(t0)
        addi a0, a0, 1
        j    puts_loop
puts_end:
        ret

        .align 2
msg_hola:    .asciz "nodo T/HR/vibracion mini-rv32e\n"
msg_id:      .asciz "ADXL345 id="
msg_id2:     .asciz " (esperado 229)\n"
msg_t:       .asciz "T="
msg_hr:      .asciz " C  HR="
msg_pct:     .asciz " %\n"
msg_sht_err: .asciz "SHT31: sin respuesta o CRC incorrecto\n"
msg_vib:     .asciz "vibracion: rms="
msg_vib2:    .asciz " mg  eventos="
msg_alarma:  .asciz "  ** ALARMA **\n"
msg_nl:      .asciz "\n"
msg_fin:     .asciz "listo.\n"
msg_perf1:   .asciz "  [medicion: activo="
msg_perf2:   .asciz " de "
msg_perf3:   .asciz " ciclos]\n"
