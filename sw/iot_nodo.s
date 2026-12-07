# =============================================================================
# iot_nodo.s — Nodo sensor IoT de bajo consumo para mini-rv32e v2
# -----------------------------------------------------------------------------
# El patrón clásico de un sensor a batería ("duty cycling"):
#
#     dormir (WFI)  ->  despertar por el timer  ->  medir y procesar rápido
#          ^                                              |
#          +---------------- programar el próximo --------+
#
# * "Sensor": ui_in[6:0] (en la placa, los interruptores; o un ADC externo).
# * Filtro de media móvil exponencial: prom += (x - prom) / 4
# * Energía de la señal: suma de x² con la instrucción propia mac.
# * El LED en uo_out[7] (PWM) brilla según el promedio; uo_out[4] parpadea
#   en cada muestra.
# * Cada 8 muestras envía un reporte por UART. Si recibe 'e' por UART RX,
#   responde con las estadísticas de consumo: cuántos ciclos estuvo activo.
#
# No usa manejador de interrupciones: con mstatus.MIE = 0, las interrupciones
# habilitadas en mie solo DESPIERTAN a WFI. Es la forma más simple y robusta.
#
# Registros globales: s0 = periféricos, s1 = próximo despertar, a3 = muestras,
# a4 = promedio, a5 = reportes enviados, gp = energía acumulada.
# =============================================================================
        .equ P,            0x10000000
        .equ UART_DATA,    0x00
        .equ UART_STATUS,  0x04
        .equ GPIO_OUT,     0x0C
        .equ GPIO_IN,      0x10
        .equ CYCLES,       0x14
        .equ SLEEP_CYCLES, 0x18
        .equ IRQ_EN,       0x1C
        .equ MTIME,        0x24
        .equ MTIMECMP,     0x28
        .equ PWM_CTRL,     0x2C
        .equ PWM_PERIOD,   0x30
        .equ PWM_DUTY0,    0x34

        .equ PERIODO,      10000  # ciclos entre muestras (a 20 MHz = 0,5 ms;
                                  # un sensor real usaría segundos)
        .equ REPORTES,     2

_start:
        li   sp, 0x3ff0
        li   s0, P
        li   a3, 0
        li   a4, 0
        li   a5, 0
        li   gp, 0

        li   t0, 256
        sw   t0, PWM_PERIOD(s0)
        li   t0, 1
        sw   t0, PWM_CTRL(s0)          # PWM canal 0 -> LED en uo_out[7]
        sw   t0, IRQ_EN(s0)            # UART RX puede despertar al núcleo
        li   t0, 0x880
        csrw mie, t0                   # MTIE | MEIE  (MIE sigue en 0)

        la   a0, msg_inicio
        call puts

        lw   s1, MTIME(s0)
        li   t0, PERIODO
        add  s1, s1, t0
        sw   s1, MTIMECMP(s0)

main_loop:
        wfi                            # ======== durmiendo ========

        # ¿Llegó un comando por UART?
        lw   t0, UART_STATUS(s0)
        andi t0, t0, 2
        beqz t0, check_timer
        lw   t0, UART_DATA(s0)
        li   t1, 'e'
        bne  t0, t1, check_timer
        call print_stats

check_timer:
        lw   t0, MTIME(s0)
        sub  t0, t0, s1
        bltz t0, main_loop             # todavía no es hora de medir

        li   t0, PERIODO               # próximo despertar
        add  s1, s1, t0
        sw   s1, MTIMECMP(s0)

        lw   t0, GPIO_IN(s0)           # ---- medir ----
        andi t0, t0, 0x7F
        sub  t1, t0, a4                # promedio móvil
        srai t1, t1, 2
        add  a4, a4, t1
        mac  gp, t0, t0                # energía += x²
        slli t1, a4, 1
        sw   t1, PWM_DUTY0(s0)         # brillo del LED
        lw   t1, GPIO_OUT(s0)
        xori t1, t1, 1
        sw   t1, GPIO_OUT(s0)          # parpadeo en uo_out[4]

        addi a3, a3, 1
        andi t1, a3, 7
        bnez t1, main_loop             # reporta cada 8 muestras
        call report
        addi a5, a5, 1
        li   t1, REPORTES
        blt  a5, t1, main_loop

        la   a0, msg_fin
        call puts
        call print_stats
        li   a0, 0
        ecall

# -----------------------------------------------------------------------------
# report: "muestra N promedio=P energia=E"
# -----------------------------------------------------------------------------
report:
        addi sp, sp, -4
        sw   ra, 0(sp)
        la   a0, msg_muestra
        call puts
        mv   a0, a3
        call putdec
        la   a0, msg_prom
        call puts
        mv   a0, a4
        call putdec
        la   a0, msg_energia
        call puts
        mv   a0, gp
        call putdec
        la   a0, msg_nl
        call puts
        lw   ra, 0(sp)
        addi sp, sp, 4
        ret

# -----------------------------------------------------------------------------
# print_stats: "activo=A de T ciclos -> ciclo de trabajo D%"
# -----------------------------------------------------------------------------
print_stats:
        addi sp, sp, -12
        sw   ra, 8(sp)
        lw   t0, CYCLES(s0)
        lw   t1, SLEEP_CYCLES(s0)
        sw   t0, 4(sp)                 # total
        sub  t1, t0, t1
        sw   t1, 0(sp)                 # activo
        la   a0, msg_activo
        call puts
        lw   a0, 0(sp)
        call putdec
        la   a0, msg_de
        call puts
        lw   a0, 4(sp)
        call putdec
        la   a0, msg_duty
        call puts
        lw   a0, 0(sp)                 # 100 * activo / total
        li   t0, 100
        mul  a0, a0, t0
        lw   a1, 4(sp)
        call udiv
        call putdec
        la   a0, msg_pct
        call puts
        lw   ra, 8(sp)
        addi sp, sp, 12
        ret

# -----------------------------------------------------------------------------
# udiv: a0 = a0 / a1, a1 = a0 % a1   (no hay instrucción div: restas y shifts)
# usa t0, t1, t2, a2
# -----------------------------------------------------------------------------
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

# putdec: imprime a0 en decimal (usa tp, a0, a1, a2 y la pila)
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

# puts: a0 = string terminado en 0 (usa t0, t1)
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
msg_inicio:  .asciz "nodo IoT mini-rv32e: midiendo cada 10000 ciclos\n"
msg_muestra: .asciz "muestra "
msg_prom:    .asciz " promedio="
msg_energia: .asciz " energia="
msg_nl:      .asciz "\n"
msg_activo:  .asciz "activo="
msg_de:      .asciz " de "
msg_duty:    .asciz " ciclos -> ciclo de trabajo "
msg_pct:     .asciz "%\n"
msg_fin:     .asciz "listo.\n"
