# =============================================================================
# nn_lib.s — Rutinas comunes de TinyML para mini-rv32e v5
# -----------------------------------------------------------------------------
# infer / infer_scalar (red int8 16 -> 16 -> 3), impresión de resultados y
# utilidades (udiv, putdec, puts...). La usan sw/tinyml.s y sw/frio.s.
# El programa que la incluye define: INPUT, LOGITS, P, M1, SH1, layer1,
# layer1_end, y los textos msg_c0..msg_c2, msg_logits, msg_ciclos, msg_nl.
# =============================================================================
        .align 2

# -----------------------------------------------------------------------------
# infer: red 16 -> 16 -> 3 con dot4.   -> a0 = clase; logits en LOGITS
#   a0..a3 = entrada (4 palabras = 16 × int8)
#   s0, s1, gp, tp = capa oculta (16 × int8), armada byte a byte en t2
#   a5 = puntero a los pesos (registros de 20 B: 16 pesos + sesgo)
# -----------------------------------------------------------------------------
infer:
        addi sp, sp, -16
        sw   s0, 0(sp)
        sw   s1, 4(sp)
        sw   gp, 8(sp)
        sw   tp, 12(sp)
        li   t0, INPUT
        lw   a0, 0(t0)
        lw   a1, 4(t0)
        lw   a2, 8(t0)
        lw   a3, 12(t0)
        la   a5, layer1
        li   tp, 0
il_group:                              # 4 grupos de 4 neuronas
        li   a4, 4
        li   t2, 0
il_neuron:
        li   t0, 0
        lw   t1, 0(a5)                 # pesos en orden: 0, 4, 8, 12 y luego el sesgo
        dot4 t0, a0, t1                # 4 multiplicaciones-acumulaciones int8
        lw   t1, 4(a5)
        dot4 t0, a1, t1
        lw   t1, 8(a5)
        dot4 t0, a2, t1
        lw   t1, 12(a5)
        dot4 t0, a3, t1
        lw   t1, 16(a5)
        add  t0, t0, t1                # + sesgo
        addi a5, a5, 20
        li   t1, M1                    # recuantizar: (acc · M1) >> SH1
        mul  t0, t0, t1
        srai t0, t0, SH1
        bgez t0, il_pos                # ReLU
        li   t0, 0
il_pos:
        li   t1, 127
        ble  t0, t1, il_sat
        mv   t0, t1
il_sat:
        srli t2, t2, 8                 # meter el byte en la palabra de la capa oculta
        slli t0, t0, 24
        or   t2, t2, t0
        addi a4, a4, -1
        bnez a4, il_neuron
        mv   s0, s1                    # rotar: al final s0..tp = h[0..15]
        mv   s1, gp
        mv   gp, tp
        mv   tp, t2
        la   t1, layer1_end
        bltu a5, t1, il_group

        li   a0, 0x80000000            # capa de salida + argmax
        li   a1, 0
        li   a2, 0
        li   a3, LOGITS
il2:
        li   t0, 0
        lw   t1, 0(a5)
        dot4 t0, s0, t1
        lw   t1, 4(a5)
        dot4 t0, s1, t1
        lw   t1, 8(a5)
        dot4 t0, gp, t1
        lw   t1, 12(a5)
        dot4 t0, tp, t1
        lw   t1, 16(a5)
        add  t0, t0, t1
        addi a5, a5, 20
        sw   t0, 0(a3)
        addi a3, a3, 4
        ble  t0, a0, il2_next          # en empate gana la primera
        mv   a0, t0
        mv   a1, a2
il2_next:
        addi a2, a2, 1
        li   t1, 3
        blt  a2, t1, il2
        mv   a0, a1
        lw   s0, 0(sp)
        lw   s1, 4(sp)
        lw   gp, 8(sp)
        lw   tp, 12(sp)
        addi sp, sp, 16
        ret

# -----------------------------------------------------------------------------
# infer_scalar: la misma red, peso por peso con lb + mac (sin dot4). La capa
# oculta va a memoria externa (hidden_buf): así se haría sin la v5.
# -----------------------------------------------------------------------------
infer_scalar:
        addi sp, sp, -4
        sw   s1, 0(sp)
        la   a5, layer1
        la   s1, hidden_buf
        li   a2, 16                    # neuronas
is_neuron:
        li   t0, 0
        li   a3, INPUT
        li   a4, 16
is_mac:
        lb   t1, 0(a5)
        lb   t2, 0(a3)
        mac  t0, t2, t1                # acc += x · w
        addi a5, a5, 1
        addi a3, a3, 1
        addi a4, a4, -1
        bnez a4, is_mac
        lw   t1, 0(a5)                 # sesgo (los 16 pesos ya se recorrieron)
        add  t0, t0, t1
        addi a5, a5, 4
        li   t1, M1
        mul  t0, t0, t1
        srai t0, t0, SH1
        bgez t0, is_pos
        li   t0, 0
is_pos:
        li   t1, 127
        ble  t0, t1, is_sat
        mv   t0, t1
is_sat:
        sb   t0, 0(s1)
        addi s1, s1, 1
        addi a2, a2, -1
        bnez a2, is_neuron

        li   a0, 0x80000000
        li   a1, 0
        li   a2, 0
is_out:
        li   t0, 0
        la   a3, hidden_buf
        li   a4, 16
is_mac2:
        lb   t1, 0(a5)
        lbu  t2, 0(a3)                 # la capa oculta es 0..127
        mac  t0, t2, t1
        addi a5, a5, 1
        addi a3, a3, 1
        addi a4, a4, -1
        bnez a4, is_mac2
        lw   t1, 0(a5)
        add  t0, t0, t1
        addi a5, a5, 4
        li   t1, LOGITS
        slli t2, a2, 2
        add  t1, t1, t2
        sw   t0, 0(t1)
        ble  t0, a0, is_next
        mv   a0, t0
        mv   a1, a2
is_next:
        addi a2, a2, 1
        li   t1, 3
        blt  a2, t1, is_out
        mv   a0, a1
        lw   s1, 0(sp)
        addi sp, sp, 4
        ret

# -----------------------------------------------------------------------------
# print_result(a0 = prefijo). Clase y ciclos en 8(sp)/12(sp) del que llama
# (porque esta rutina usa 8 bytes de pila propios).
#   "  dot4:    clase=golpeteo logits=23,-4530,484 ciclos=1234"
# -----------------------------------------------------------------------------
print_result:
        addi sp, sp, -8
        sw   ra, 0(sp)
        call puts
        lw   t0, 8(sp)                 # clase
        la   a0, msg_c0
        beqz t0, pr_name
        la   a0, msg_c1
        li   t1, 1
        beq  t0, t1, pr_name
        la   a0, msg_c2
pr_name:
        call puts
        la   a0, msg_logits
        call puts
        li   t0, 0
        sw   t0, 4(sp)                 # índice del logit
pr_lg:
        lw   t0, 4(sp)
        slli t0, t0, 2
        li   t1, LOGITS
        add  t1, t1, t0
        lw   a0, 0(t1)
        call print_int
        lw   t0, 4(sp)
        addi t0, t0, 1
        sw   t0, 4(sp)
        li   t1, 3
        bge  t0, t1, pr_cyc
        li   a0, ','
        call putc
        j    pr_lg
pr_cyc:
        la   a0, msg_ciclos
        call puts
        lw   a0, 12(sp)
        call putdec
        la   a0, msg_nl
        call puts
        lw   ra, 0(sp)
        addi sp, sp, 8
        ret

# print_int(a0): entero con signo
print_int:
        bgez a0, putdec
        addi sp, sp, -8
        sw   ra, 4(sp)
        sw   a0, 0(sp)
        li   a0, '-'
        call putc
        lw   a0, 0(sp)
        neg  a0, a0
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

# putdec(a0): decimal sin signo (usa tp, a0, a1, a2 y 16 bytes de pila)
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
        sw   a0, 0(t0)
        ret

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

        .align 2
hidden_buf: .space 16
