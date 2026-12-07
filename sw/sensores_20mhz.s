# GENERADO por sw/config.py desde sw/sensores.s con CLK_KHZ=20000 UART_CFG=174 I2C_DLY=10 REPORTES=0 — no editar
# =============================================================================
# sensores.s — Nodo de monitoreo: temperatura, humedad y vibración
# -----------------------------------------------------------------------------
# Para mini-rv32e v2. Pensado para monitorear máquinas (bombas, motores,
# correas): reporta T/HR periódicamente y, cuando el acelerómetro detecta
# vibración, despierta al chip, mide su intensidad (RMS) y activa una alarma.
#
# Sensores (bus I2C implementado por software, "bit-banging"):
#   SHT31   (0x44)  temperatura y humedad, con verificación CRC-8
#   ADXL345 (0x53)  acelerómetro: su pin INT1 avisa "hay vibración" (actividad)
#
# Pines
#   uo_out[4]  SCL                         (GPIO_OUT bit 0)
#   uo_out[5]  SDA: 1 = tirar la línea a 0 (GPIO_OUT bit 1) -> MOSFET N
#   ui_in[1]   SDA: lectura de la línea
#   ui_in[0]   INT1 del ADXL345 (flanco de subida -> interrupción)
#   uo_out[6]  LED de alarma               (GPIO_OUT bit 2)
#   uo_out[7]  LED con brillo ∝ vibración  (PWM canal 0)
#   uo_out[0]  UART TX: reportes
#
# Ciclo de vida:   dormir (WFI) -> despierta por TIMER  -> leer SHT31 -> reportar
#                               -> despierta por INT1   -> medir vibración -> alarma
#
# CONFIGURACIÓN: los .equ de abajo. Las variantes "placa" y "20mhz" se generan
# con sw/config.py (ver Makefile): no hace falta editarlos a mano.
#
# Registros globales: s0 = periféricos, s1 = próximo reporte de T/HR,
#                     gp = eventos de vibración, a3 = reportes enviados.
# =============================================================================
        .equ P,            0x10000000
        .equ UART_DATA,    0x00
        .equ UART_DIV,     0x08
        .equ GPIO_OUT,     0x0C
        .equ GPIO_IN,      0x10
        .equ CYCLES,       0x14
        .equ SLEEP_CYCLES, 0x18
        .equ IRQ_EN,       0x1C
        .equ IRQ_PENDING,  0x20
        .equ MTIME,        0x24
        .equ MTIMECMP,     0x28
        .equ PWM_CTRL,     0x2C
        .equ PWM_PERIOD,   0x30
        .equ PWM_DUTY0,    0x34

        # ---- Configuración ----
        .equ CLK_KHZ,      20000         # ciclos de reloj por ms: 20000 a 20 MHz
        .equ UART_CFG,     174          # ciclos por bit: 174 = 115200 baud a 20 MHz
        .equ I2C_DLY,      10          # retardo extra por flanco I2C (a 20 MHz: 10)
        .equ PERIODO_MS,   2000       # reporte de T/HR cada 2 s
        .equ REPORTES,     0          # 0 = para siempre
        .equ VIB_N,        16         # muestras por medición de vibración
        .equ VIB_SHIFT,    4          # log2(VIB_N)
        .equ VIB_ODR_MS,   10         # 1 muestra cada 10 ms (ADXL345 a 100 Hz)
        .equ ALARMA_MG,    150
        .equ PERF,         1          # 1 = informar ciclos activos/totales de cada medición        # umbral de alarma (mili-g RMS)

        .equ SHT31_W,      0x88       # 0x44 << 1
        .equ SHT31_R,      0x89
        .equ ADXL_W,       0xA6       # 0x53 << 1
        .equ ADXL_R,       0xA7

_start:
        li   sp, 0x3ff0
        li   s0, P
        li   t0, UART_CFG
        sw   t0, UART_DIV(s0)
        li   t0, 1
        sw   t0, GPIO_OUT(s0)          # bus I2C en reposo: SCL = 1, SDA suelto
        li   gp, 0
        li   a3, 0

        li   t0, 256
        sw   t0, PWM_PERIOD(s0)
        li   t0, 1
        sw   t0, PWM_CTRL(s0)
        li   t0, 2
        sw   t0, IRQ_EN(s0)            # despertar con flanco en ui_in[0] (INT1)
        li   t0, 0x880
        csrw mie, t0                   # timer + externa (MIE = 0: solo despiertan)

        la   a0, msg_hola
        call puts
        call adxl_init                 # a0 = identificador del chip
        mv   a4, a0
        la   a0, msg_id
        call puts
        mv   a0, a4
        call putdec
        la   a0, msg_id2
        call puts

        lw   s1, MTIME(s0)             # primer reporte: de inmediato
        sw   s1, MTIMECMP(s0)

main_loop:
        wfi                            # ======== durmiendo ========
        lw   t0, IRQ_PENDING(s0)
        andi t0, t0, 2
        beqz t0, check_time
        li   t0, 2
        sw   t0, IRQ_PENDING(s0)       # limpiar el flanco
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
        addi sp, sp, -16
        sw   ra, 12(sp)
        call i2c_start
        li   a0, SHT31_W
        call i2c_write
        bnez a0, sr_nodev
        li   a0, 0x24                  # medición única, alta repetibilidad,
        call i2c_write                 # sin "clock stretching"
        li   a0, 0x00
        call i2c_write
        call i2c_stop
        li   a0, 20                    # la medición toma ~15 ms: dormir 20 ms
        call wait_ms
        call i2c_start
        li   a0, SHT31_R
        call i2c_write
        sw   zero, 8(sp)               # i = 0
sr_loop:
        lw   t2, 8(sp)
        li   a0, 1                     # ACK para los 5 primeros bytes
        li   t0, 5
        blt  t2, t0, sr_ack
        li   a0, 0                     # NACK para el último
sr_ack:
        call i2c_read
        lw   t2, 8(sp)
        add  t0, sp, t2
        sb   a0, 0(t0)
        addi t2, t2, 1
        sw   t2, 8(sp)
        li   t0, 6
        blt  t2, t0, sr_loop
        call i2c_stop

        mv   a0, sp                    # CRC de la temperatura
        call crc8
        lbu  t0, 2(sp)
        bne  a0, t0, sr_crc
        addi a0, sp, 3                 # CRC de la humedad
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
        call i2c_stop
        li   a2, 1
        j    sr_end
sr_crc:
        li   a2, 2
sr_end:
        lw   ra, 12(sp)
        addi sp, sp, 16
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
#   var = Σ_ejes ( media(v²) - media(v)² )      rms = √var      (con mac e isqrt)
vib_measure:
        addi sp, sp, -52
        sw   ra, 36(sp)
        sw   zero, 0(sp)               # Σx  Σy  Σz   en 0, 4, 8
        sw   zero, 4(sp)
        sw   zero, 8(sp)
        sw   zero, 12(sp)              # Σx² Σy² Σz²  en 12, 16, 20
        sw   zero, 16(sp)
        sw   zero, 20(sp)
        addi sp, sp, 36
        call perf_begin                # contadores en 40(sp) y 44(sp) del marco
        addi sp, sp, -36
        li   a0, 0x30                  # leer INT_SOURCE: baja el pin INT1
        call adxl_rd
        li   a4, VIB_N
vm_loop:
        li   a0, VIB_ODR_MS
        call wait_ms
        addi a0, sp, 24                # 6 bytes: X0 X1 Y0 Y1 Z0 Z1
        call adxl_xyz
        li   a5, 0                     # eje: offset 0, 4, 8
vm_axis:
        add  t2, sp, a5
        srli t1, a5, 1                 # offset del dato: 0, 2, 4
        add  t1, t1, sp
        lb   t0, 25(t1)                # byte alto con signo
        slli t0, t0, 8
        lbu  t1, 24(t1)
        or   t0, t0, t1                # muestra de 16 bits con signo
        lw   t1, 0(t2)
        add  t1, t1, t0
        sw   t1, 0(t2)
        lw   t1, 12(t2)
        mac  t1, t0, t0                # Σv² += v·v   (instrucción propia)
        sw   t1, 12(t2)
        addi a5, a5, 4
        li   t0, 12
        blt  a5, t0, vm_axis
        addi a4, a4, -1
        bnez a4, vm_loop

        li   a4, 0                     # varianza total
        li   a5, 0
vm_var:
        add  t2, sp, a5
        lw   t0, 0(t2)
        srai t0, t0, VIB_SHIFT         # media
        mul  t0, t0, t0
        lw   t1, 12(t2)
        srli t1, t1, VIB_SHIFT         # media de los cuadrados
        sub  t1, t1, t0
        add  a4, a4, t1
        addi a5, a5, 4
        li   t0, 12
        blt  a5, t0, vm_var
        bgez a4, vm_pos
        li   a4, 0
vm_pos:
        mv   a0, a4
        call isqrt                     # RMS en LSB
        li   t0, 1000
        mul  a0, a0, t0
        srli a5, a0, 8                 # mg = LSB * 1000 / 256  (3,9 mg/LSB)
        addi sp, sp, 36
        call perf_end
        addi sp, sp, -36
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
        lw   a0, 44(sp)
        lw   a1, 40(sp)
        call print_perf
        mv   t0, a5                    # brillo del LED: min(mg, 255)
        li   t1, 255
        ble  t0, t1, vm_duty
        mv   t0, t1
vm_duty:
        sw   t0, PWM_DUTY0(s0)
        lw   ra, 36(sp)
        addi sp, sp, 52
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
        addi sp, sp, -12
        sw   ra, 8(sp)
        sw   a1, 4(sp)
        sw   a0, 0(sp)
        call i2c_start
        li   a0, ADXL_W
        call i2c_write
        lw   a0, 0(sp)
        call i2c_write
        lw   a0, 4(sp)
        call i2c_write
        call i2c_stop
        lw   ra, 8(sp)
        addi sp, sp, 12
        ret

# adxl_rd(a0 = registro) -> a0 = valor
adxl_rd:
        addi sp, sp, -8
        sw   ra, 4(sp)
        sw   a0, 0(sp)
        call i2c_start
        li   a0, ADXL_W
        call i2c_write
        lw   a0, 0(sp)
        call i2c_write
        call i2c_start                 # START repetido
        li   a0, ADXL_R
        call i2c_write
        li   a0, 0                     # un byte: NACK
        call i2c_read
        sw   a0, 0(sp)
        call i2c_stop
        lw   a0, 0(sp)
        lw   ra, 4(sp)
        addi sp, sp, 8
        ret

# adxl_xyz(a0 = puntero a 6 bytes): lectura en ráfaga desde DATAX0 (0x32)
adxl_xyz:
        addi sp, sp, -12
        sw   ra, 8(sp)
        sw   a0, 4(sp)
        call i2c_start
        li   a0, ADXL_W
        call i2c_write
        li   a0, 0x32
        call i2c_write
        call i2c_start
        li   a0, ADXL_R
        call i2c_write
        sw   zero, 0(sp)
ax_loop:
        lw   t2, 0(sp)
        li   a0, 1
        li   t0, 5
        blt  t2, t0, ax_ack
        li   a0, 0
ax_ack:
        call i2c_read
        lw   t2, 0(sp)
        lw   t0, 4(sp)
        add  t0, t0, t2
        sb   a0, 0(t0)
        addi t2, t2, 1
        sw   t2, 0(sp)
        li   t0, 6
        blt  t2, t0, ax_loop
        call i2c_stop
        lw   ra, 8(sp)
        addi sp, sp, 12
        ret

# =============================================================================
# I2C por software ("bit-banging"), escrito para ser RÁPIDO en este chip:
#  * rutinas hoja: no llaman a nada ni usan la pila (la pila está en memoria
#    externa: cada acceso cuesta ~60 ciclos),
#  * cada lazo de bits cabe en la caché de 128 bytes.
# t1 = copia de GPIO_OUT.  SCL = bit 0.  SDA = bit 1 (1 = tirar a 0, 0 = soltar).
# I2C_DLY alarga cada fase de SCL (a 20 MHz: >= 1,3 µs en bajo para 400 kHz).
# =============================================================================
i2c_start:                             # START: SDA baja mientras SCL está alto
        lw   t1, GPIO_OUT(s0)
        andi t1, t1, -3
        sw   t1, GPIO_OUT(s0)          # SDA suelto
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto
        li   t0, I2C_DLY
st_d1:  addi t0, t0, -1
        bgez t0, st_d1
        ori  t1, t1, 2
        sw   t1, GPIO_OUT(s0)          # SDA a 0
        li   t0, I2C_DLY
st_d2:  addi t0, t0, -1
        bgez t0, st_d2
        andi t1, t1, -2
        sw   t1, GPIO_OUT(s0)          # SCL bajo
        ret

i2c_stop:                              # STOP: SDA sube mientras SCL está alto
        lw   t1, GPIO_OUT(s0)
        ori  t1, t1, 2
        sw   t1, GPIO_OUT(s0)          # SDA a 0
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto
        li   t0, I2C_DLY
sp_d1:  addi t0, t0, -1
        bgez t0, sp_d1
        andi t1, t1, -3
        sw   t1, GPIO_OUT(s0)          # SDA suelto
        li   t0, I2C_DLY
sp_d2:  addi t0, t0, -1
        bgez t0, sp_d2
        ret

# i2c_write(a0 = byte) -> a0 = 0 si el esclavo respondió ACK
i2c_write:
        lw   t1, GPIO_OUT(s0)
        li   t2, 8
iw_bit:
        andi t1, t1, -3                # SDA suelto (= 1) ...
        andi t0, a0, 0x80
        bnez t0, iw_one
        ori  t1, t1, 2                 # ... o a 0
iw_one:
        sw   t1, GPIO_OUT(s0)          # dato, con SCL bajo
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto: el esclavo lee
        li   t0, I2C_DLY
iw_d1:  addi t0, t0, -1
        bgez t0, iw_d1
        andi t1, t1, -2
        sw   t1, GPIO_OUT(s0)          # SCL bajo
        li   t0, I2C_DLY
iw_d2:  addi t0, t0, -1
        bgez t0, iw_d2
        slli a0, a0, 1
        addi t2, t2, -1
        bnez t2, iw_bit
        andi t1, t1, -3
        sw   t1, GPIO_OUT(s0)          # soltar SDA: responde el esclavo
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto
        li   t0, I2C_DLY
iw_d3:  addi t0, t0, -1
        bgez t0, iw_d3
        lw   t0, GPIO_IN(s0)
        srli t0, t0, 1
        andi a0, t0, 1                 # 0 = ACK
        andi t1, t1, -2
        sw   t1, GPIO_OUT(s0)          # SCL bajo
        ret

# i2c_read(a0 = 1 para responder ACK, 0 para NACK) -> a0 = byte
i2c_read:
        lw   t1, GPIO_OUT(s0)
        andi t1, t1, -3
        sw   t1, GPIO_OUT(s0)          # soltar SDA: maneja el esclavo
        li   t2, 8
        li   a1, 0
ir_bit:
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto
        li   t0, I2C_DLY
ir_d1:  addi t0, t0, -1
        bgez t0, ir_d1
        lw   t0, GPIO_IN(s0)           # leer SDA
        srli t0, t0, 1
        andi t0, t0, 1
        slli a1, a1, 1
        or   a1, a1, t0
        andi t1, t1, -2
        sw   t1, GPIO_OUT(s0)          # SCL bajo
        li   t0, I2C_DLY
ir_d2:  addi t0, t0, -1
        bgez t0, ir_d2
        addi t2, t2, -1
        bnez t2, ir_bit
        beqz a0, ir_nack
        ori  t1, t1, 2                 # ACK: SDA a 0
ir_nack:
        sw   t1, GPIO_OUT(s0)
        ori  t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # SCL alto
        li   t0, I2C_DLY
ir_d3:  addi t0, t0, -1
        bgez t0, ir_d3
        andi t1, t1, -2
        sw   t1, GPIO_OUT(s0)          # SCL bajo
        andi t1, t1, -3
        sw   t1, GPIO_OUT(s0)          # soltar SDA
        mv   a0, a1
        ret

# =============================================================================
# Utilidades
# =============================================================================
# wait_ms(a0): dormir a0 milisegundos (usa el timer y restaura MTIMECMP)
wait_ms:
        li   t0, CLK_KHZ
        mul  a0, a0, t0
        lw   t1, MTIME(s0)
        add  a0, a0, t1
        lw   t2, MTIMECMP(s0)
        sw   a0, MTIMECMP(s0)
wm_loop:
        wfi
        lw   t1, MTIME(s0)
        sub  t1, t1, a0
        bltz t1, wm_loop
        sw   t2, MTIMECMP(s0)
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
