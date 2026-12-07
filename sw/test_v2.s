# =============================================================================
# test_v2.s — Pruebas de lo nuevo en mini-rv32e v2
# -----------------------------------------------------------------------------
#  1. CSRs (csrw/csrr/csrsi/csrci)
#  2. Interrupción de timer + WFI (y que el núcleo realmente durmió)
#  3. Interrupción por UART RX   (el testbench envía 'K')
#  4. Interrupción por flanco en ui_in[0] (el testbench lo sube)
#  5. Caché: el 2º recorrido de un lazo es mucho más rápido; FENCE la vacía
#  6. Deja el PWM configurado (25% y 50%): el testbench mide los ciclos en alto
#
# Patrón para dormir sin perder interrupciones (importante en IoT):
#     MIE = 0  ->  habilitar la fuente  ->  wfi  ->  MIE = 1 (se atiende aquí)
# WFI despierta con la interrupción pendiente aunque MIE esté apagado; así no
# hay carrera entre "revisar si llegó algo" y "dormir".
#
# Registros globales que usa el manejador: s1 = nº de interrupciones,
# tp = último mcause, gp = último byte recibido por UART.
# =============================================================================
        .equ P,            0x10000000
        .equ UART_DATA,    0x00
        .equ SLEEP_CYCLES, 0x18
        .equ CYCLES,       0x14
        .equ IRQ_EN,       0x1C
        .equ IRQ_PENDING,  0x20
        .equ MTIME,        0x24
        .equ MTIMECMP,     0x28
        .equ PWM_CTRL,     0x2C
        .equ PWM_PERIOD,   0x30
        .equ PWM_DUTY0,    0x34
        .equ PWM_DUTY1,    0x38
        .equ QSPI_CFG,     0x3C

_start:
        li   sp, 0x3ff0
        li   s1, 0
        li   tp, 0
        li   gp, 0

# ---- 1. CSRs ------------------------------------------------------------------
        li   a5, 1
        la   t0, handler
        csrw mtvec, t0
        csrr t1, mtvec
        bne  t0, t1, fail
        csrwi mstatus, 0
        csrsi mstatus, 8               # MIE = 1
        csrr t1, mstatus
        li   t2, 8
        bne  t1, t2, fail
        csrci mstatus, 8               # MIE = 0
        csrr t1, mstatus
        bnez t1, fail
        li   t1, 0x1234
        csrw mepc, t1
        csrr t2, mepc
        bne  t1, t2, fail

# ---- 2. Timer + WFI -----------------------------------------------------------
        li   a5, 2
        li   s0, P
        lw   a1, SLEEP_CYCLES(s0)      # ciclos dormidos antes
        lw   t1, MTIME(s0)
        li   t2, 3000
        add  t1, t1, t2
        sw   t1, MTIMECMP(s0)          # interrupción en 3000 ciclos
        li   t1, 0x80
        csrw mie, t1                   # MTIE
        wfi                            # ... a dormir ...
        csrsi mstatus, 8               # MIE = 1: aquí entra el manejador
        csrci mstatus, 8
        li   t1, 1
        bne  s1, t1, fail
        li   t1, 0x80000007
        bne  tp, t1, fail
        lw   a2, SLEEP_CYCLES(s0)
        sub  a2, a2, a1
        li   t1, 1000
        blt  a2, t1, fail              # debió dormir más de 1000 ciclos

# ---- 3. UART RX ---------------------------------------------------------------
        li   a5, 3
        li   t1, 1
        sw   t1, IRQ_EN(s0)            # fuente: UART RX
        li   t1, 0x800
        csrw mie, t1                   # MEIE
        wfi
        csrsi mstatus, 8
        csrci mstatus, 8
        li   t1, 2
        bne  s1, t1, fail
        li   t1, 0x8000000B
        bne  tp, t1, fail
        li   t1, 0x4B                  # 'K'
        bne  gp, t1, fail

# ---- 4. Flanco en ui_in[0] ----------------------------------------------------
        li   a5, 4
        li   t1, 2
        sw   t1, IRQ_EN(s0)            # fuente: flanco en ui_in[0]
        wfi
        csrsi mstatus, 8
        csrci mstatus, 8
        li   t1, 3
        bne  s1, t1, fail
        lw   t1, IRQ_PENDING(s0)
        andi t1, t1, 2
        bnez t1, fail                  # el manejador debió limpiar el flag
        csrw mie, zero
        sw   zero, IRQ_EN(s0)

# ---- 5. Caché de instrucciones ------------------------------------------------
        li   a5, 5
        call timed_loop                # calienta la caché
        call timed_loop
        mv   a2, a0                    # a2 = ciclos con caché
        lw   t1, QSPI_CFG(s0)
        andi t1, t1, -3                # apaga el bit 1 (caché)
        sw   t1, QSPI_CFG(s0)
        call timed_loop
        mv   a1, a0                    # a1 = ciclos sin caché
        lw   t1, QSPI_CFG(s0)          # (timed_loop usa t1: hay que releer)
        ori  t1, t1, 2
        sw   t1, QSPI_CFG(s0)          # caché encendida otra vez
        li   t1, 10
        mul  t1, a2, t1
        bge  t1, a1, fail              # con caché debe ser > 10 veces más rápido
        call timed_loop                # calienta
        fence                          # vacía la caché
        call timed_loop
        mv   a3, a0
        addi t1, a2, 50
        blt  a3, t1, fail              # después de FENCE hay que volver a llenarla

# ---- 6. PWM -------------------------------------------------------------------
        li   a5, 6
        li   t1, 100
        sw   t1, PWM_PERIOD(s0)
        li   t1, 25
        sw   t1, PWM_DUTY0(s0)
        li   t1, 50
        sw   t1, PWM_DUTY1(s0)
        li   t1, 3
        sw   t1, PWM_CTRL(s0)

pass:
        la   a0, msg_ok
        call puts
        li   a0, 0
        ecall
fail:
        la   a0, msg_fail
        call puts
        mv   a0, a5
        ecall

# a0 = ciclos que toma un lazo de 20 iteraciones
timed_loop:
        li   t0, P
        lw   t1, CYCLES(t0)
        li   t2, 20
tl_loop:
        addi t2, t2, -1
        bnez t2, tl_loop
        lw   a0, CYCLES(t0)
        sub  a0, a0, t1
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

# =============================================================================
# Manejador de interrupciones (mtvec apunta aquí)
# =============================================================================
        .align 2
handler:
        addi sp, sp, -8
        sw   t0, 0(sp)
        sw   t1, 4(sp)
        csrr tp, mcause
        addi s1, s1, 1
        li   t0, P
        andi t1, tp, 0xF
        li   a4, 7
        bne  t1, a4, h_ext
        # timer: mover MTIMECMP lejos (si no, vuelve a interrumpir al tiro)
        lw   t1, MTIME(t0)
        li   a4, 0x40000000
        add  t1, t1, a4
        sw   t1, MTIMECMP(t0)
        j    h_end
h_ext:
        lw   t1, IRQ_PENDING(t0)
        andi a4, t1, 1
        beqz a4, h_gpio
        lw   gp, UART_DATA(t0)         # leer el byte limpia rx_valid
h_gpio:
        andi a4, t1, 2
        beqz a4, h_end
        li   a4, 2
        sw   a4, IRQ_PENDING(t0)       # limpiar el flag del flanco
h_end:
        lw   t0, 0(sp)
        lw   t1, 4(sp)
        addi sp, sp, 8
        mret

        .align 2
msg_ok:   .asciz "mini-rv32e v2: todas las pruebas pasaron.\n"
msg_fail: .asciz "FALLO en las pruebas v2.\n"
