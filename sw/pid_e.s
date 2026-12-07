# =============================================================================
# pid_e.s — Lazo PID (100 iteraciones, Q8.8) para medir la v1 contra la v2
# -----------------------------------------------------------------------------
# Mismo algoritmo y mismo resultado que sw/pid_mac.s del núcleo monociclo,
# reescrito para RV32E (solo x0..x15). Mide el lazo con el contador CYCLES y
# lo imprime por UART. CFG se escribe en QSPI_CFG (la v1 lo ignora):
#   0x60 SPI sin caché | 0x62 SPI + caché | 0x61 QSPI sin caché | 0x63 QSPI + caché
# =============================================================================
        .equ P,        0x10000000
        .equ CYCLES,   0x14
        .equ QSPI_CFG, 0x3C
        .equ CFG,      0x63
        .equ KP,       0x0180
        .equ KI,       0x0010
        .equ KD,       0x0040

_start:
        li   sp, 0x3ff0
        li   tp, P
        li   t0, CFG
        sw   t0, QSPI_CFG(tp)
        li   s0, 1000                 # setpoint
        li   s1, 0                    # y
        li   a0, 0                    # integral
        li   a1, 0                    # error anterior
        li   a2, KP
        li   a3, KI
        li   a4, KD
        li   a5, 0                    # suma de u
        li   gp, 100                  # iteraciones
        lw   t0, CYCLES(tp)
        addi sp, sp, -4
        sw   t0, 0(sp)
loop:
        sub  t0, s0, s1               # e
        add  a0, a0, t0               # I += e
        sub  t1, t0, a1               # D
        mv   a1, t0
        li   t2, 0
        mac  t2, a2, t0
        mac  t2, a3, a0
        mac  t2, a4, t1
        srai t2, t2, 8                # u
        add  a5, a5, t2
        sub  t0, t2, s1               # planta: y += (u - y) >> 3
        srai t0, t0, 3
        add  s1, s1, t0
        addi gp, gp, -1
        bnez gp, loop
        lw   t0, CYCLES(tp)
        lw   t1, 0(sp)
        sub  gp, t0, t1               # gp = ciclos del lazo

        li   t0, 976
        bne  s1, t0, fail
        li   t0, 93087
        bne  a5, t0, fail
        la   a0, msg_ciclos
        call puts
        mv   a0, gp
        call puthex
        la   a0, msg_nl
        call puts
        li   a0, 0
        ecall
fail:
        la   a0, msg_fail
        call puts
        li   a0, 1
        ecall

puts:
        li   t0, P
puts_loop:
        lbu  t1, 0(a0)
        beqz t1, puts_end
        sw   t1, 0(t0)
        addi a0, a0, 1
        j    puts_loop
puts_end:
        ret

puthex:
        li   t0, P
        li   t2, 8
puthex_loop:
        srli t1, a0, 28
        li   a5, 10
        blt  t1, a5, puthex_digit
        addi t1, t1, 39
puthex_digit:
        addi t1, t1, 48
        sw   t1, 0(t0)
        slli a0, a0, 4
        addi t2, t2, -1
        bnez t2, puthex_loop
        ret

        .align 2
msg_ciclos: .asciz "ciclos=0x"
msg_nl:     .asciz "\n"
msg_fail:   .asciz "PID: resultado INCORRECTO\n"
