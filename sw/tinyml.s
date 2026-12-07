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
