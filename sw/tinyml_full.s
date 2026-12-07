# =============================================================================
# tinyml.s — Clasificador de vibración con una red neuronal int8 (TinyML)
# -----------------------------------------------------------------------------
# Para mini-rv32e v5. Ejecuta la red de ml/train_tinyml.py sobre 6 ventanas de
# prueba, de DOS formas, y compara resultados y ciclos:
#
#   infer        con dot4 (4 MACs int8 por instrucción); entradas y capa oculta
#                viven en REGISTROS; pesos leídos en orden (búfer de datos)
#   infer_scalar sin dot4: lb + lb + mac por cada peso (lo que haría la v4)
#
# Ambas deben dar EXACTAMENTE los mismos logits que la referencia en Python.
# Las rutinas comunes (infer, impresión...) están en sw/nn_lib.s.
#
# Memoria interna (64 B):  0x00-0x0F entrada int8 | 0x10-0x1B logits | pila
# =============================================================================
        .equ P,       0x10000000
        .equ CYCLES,  0x14
        .equ INPUT,   0x20000000
        .equ LOGITS,  0x20000010

_start:
        li   sp, 0x20000040
        li   s0, P
        la   a0, msg_hola
        call puts
        li   s1, 0                     # s1 = número de vector

vec_loop:
        addi sp, sp, -8                # [0] = clase, [4] = ciclos
        la   a0, msg_vec
        call puts
        mv   a0, s1
        call putdec
        la   a0, msg_nl
        call puts

        slli a0, s1, 5                 # 16 muestras int16 = 32 bytes por vector
        la   t0, vectors
        add  a0, a0, t0
        call prep                      # -> entrada int8 en INPUT

        lw   gp, CYCLES(s0)
        call infer                     # ---- con dot4 ----
        sw   a0, 0(sp)
        lw   t0, CYCLES(s0)
        sub  t0, t0, gp
        sw   t0, 4(sp)
        la   a0, msg_dot
        call print_result

        lw   gp, CYCLES(s0)
        call infer_scalar              # ---- sin dot4 ----
        sw   a0, 0(sp)
        lw   t0, CYCLES(s0)
        sub  t0, t0, gp
        sw   t0, 4(sp)
        la   a0, msg_esc
        call print_result

        addi sp, sp, 8
        addi s1, s1, 1
        li   t0, N_VEC
        blt  s1, t0, vec_loop

        la   a0, msg_fin
        call puts
        li   a0, 0
        ecall

# -----------------------------------------------------------------------------
# prep(a0 = 16 muestras int16): x_i = sat8(s_i - media), media = Σ >> 4
# -----------------------------------------------------------------------------
prep:
        mv   a1, a0
        li   t0, 0
        li   t2, 16
pr_sum:
        lh   t1, 0(a1)
        add  t0, t0, t1
        addi a1, a1, 2
        addi t2, t2, -1
        bnez t2, pr_sum
        srai a2, t0, 4                 # media
        li   a1, INPUT
        li   t2, 16
pr_loop:
        lh   t1, 0(a0)
        sub  t1, t1, a2
        li   t0, 127
        ble  t1, t0, pr_hi
        mv   t1, t0
pr_hi:
        li   t0, -128
        bge  t1, t0, pr_lo
        mv   t1, t0
pr_lo:
        sb   t1, 0(a1)
        addi a0, a0, 2
        addi a1, a1, 1
        addi t2, t2, -1
        bnez t2, pr_loop
        ret


        .align 2
msg_hola:   .asciz "TinyML en mini-rv32e: clasificador de vibracion int8 (16-16-3)\n"
msg_vec:    .asciz "vector "
msg_dot:    .asciz "  dot4:    clase="
msg_esc:    .asciz "  escalar: clase="
msg_c0:     .asciz "normal"
msg_c1:     .asciz "desbalance"
msg_c2:     .asciz "golpeteo"
msg_logits: .asciz " logits="
msg_ciclos: .asciz " ciclos="
msg_nl:     .asciz "\n"
msg_fin:    .asciz "listo.\n"


# ---- Modelo y vectores de prueba (generados) ----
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
# =============================================================================
# tinyml_model.s — GENERADO por ml/train_tinyml.py (no editar a mano)
# Red 16 -> 16 (ReLU) -> 3, pesos int8. Cada neurona es un registro de 20
# bytes: 16 pesos (4 palabras, para dot4) + sesgo int32. Así los pesos se
# leen en orden y el búfer de datos de 1 línea los entrega en ráfagas.
# =============================================================================
        .equ M1,  216
        .equ SH1, 15
        .equ N_VEC, 6

        .align 4
layer1:
        .byte 8, 71, -38, -48, -33, -50, -58, 4, 53, 31, 81, -16, -19, 35, 32, 43
        .word -474
        .byte 47, 13, -54, 50, -31, 5, 33, -52, -15, 23, 21, -15, -12, 47, -21, 10
        .word -88
        .byte -79, -21, -9, -52, 2, -17, 48, 16, -31, 25, 74, 4, -17, 67, -76, 20
        .word -322
        .byte -82, -41, -38, -19, 46, 54, 17, 3, 7, -10, 24, -9, -27, -14, 8, -21
        .word -272
        .byte 49, -9, 16, 40, 0, -25, -86, -58, -40, 3, -36, 10, -36, -36, -28, 14
        .word -852
        .byte 13, 80, -66, -51, -16, 57, -21, 100, -101, -21, 73, -127, 38, -95, 63, -42
        .word -2670
        .byte -31, -45, -34, -42, -2, -10, -8, -74, -46, -62, 5, 52, 36, 54, 18, -32
        .word -1034
        .byte 25, -8, 41, -38, 39, 9, 1, 52, 47, 2, 50, 93, -64, 16, 100, -22
        .word 351
        .byte -89, 52, -77, -30, -33, 59, -84, -91, 73, -56, -17, -21, 11, 19, -52, -50
        .word -1725
        .byte 8, -9, -9, 1, 5, -5, -6, -8, 0, 5, 14, -3, -8, -1, 2, -1
        .word -493
        .byte 48, -74, -6, -3, -57, 10, -62, 69, 35, -57, -30, -26, 47, -74, -61, -42
        .word -524
        .byte 19, -27, 1, -16, 12, 80, 35, 18, -22, -22, -58, -73, -11, -14, 38, -36
        .word -863
        .byte -107, -51, 68, 63, 5, 39, 40, 48, 39, 20, 48, 67, 4, -50, -36, -48
        .word -2688
        .byte -22, -11, 34, -30, 26, -42, 70, -23, -39, 0, -108, 17, 8, -40, 29, 22
        .word -330
        .byte 76, 23, 57, -22, 28, 42, 83, 76, 1, -47, -97, -38, 2, -9, 57, 7
        .word -800
        .byte 12, -30, -64, -97, -45, 73, 37, 102, 86, 70, 79, 19, 40, -9, -26, -31
        .word -2246
layer1_end:
layer2:
        .byte -47, 12, -29, 41, -80, 6, -40, -12, -50, 1, -15, -51, -61, -31, -4, -24
        .word 1293
        .byte 61, -110, -108, 48, 74, -105, 80, -92, -121, 6, -113, 32, 84, -78, 63, 78
        .word -1002
        .byte -85, 70, 87, -108, -35, 83, -109, 82, 72, 26, 79, 113, -66, 89, -127, -124
        .word -1673
layer2_end:

        .align 2
vectors:                               # ventanas de prueba: 16 muestras int16
        .half 7, 17, -1, -10, 13, -4, -14, 13, -1, -5, 26, -7, -4, 7, 0, -22   # normal
        .half -33, -37, -33, -36, -30, -36, -26, -43, -38, -35, -33, -34, -46, -33, -42, -39   # normal
        .half -5, 13, 19, 10, -36, -67, -74, -48, -22, 5, 14, 19, -14, -37, -61, -65   # desbalance
        .half 38, 46, 38, 27, -2, -13, -25, -21, 3, 25, 33, 51, 27, 8, -4, -11   # desbalance
        .half 23, 56, 25, 9, 21, 47, 43, 7, 0, 41, 46, 21, -2, 12, 42, 30   # golpeteo
        .half -27, -9, -32, -11, -25, -24, -6, -37, -11, -37, -16, -29, -15, 2, -31, -8   # golpeteo
