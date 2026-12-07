# =============================================================================
# frio.s — Mantenimiento predictivo de cámaras de frío (TinyML, mini-rv32e v5)
# -----------------------------------------------------------------------------
# Para cada ventana de 64 minutos de lecturas (T, HR y vibración del compresor):
#
#   1. features  calcula 16 rasgos enteros (ciclo de trabajo del compresor,
#                velocidad de subida/bajada de T, humedad, vibración...)
#   2. infer     la red int8 16 -> 16 -> 3 con dot4 (sw/nn_lib.s)
#   3. informa   "rasgos=..." (para juntar datos y reentrenar) y la clase:
#                normal | burlete | compresor
#
# Los rasgos y los logits deben ser IDÉNTICOS a ml/train_frio.py.
#
# Ventana en memoria (384 bytes): T[64] (décimas de °C), HR[64] (décimas de %),
# V[64] (mg RMS), int16. Aquí vienen de sw/frio_model.s (generado). En el nodo
# real se llenan minuto a minuto: 64 minutos x 6 bytes no caben en los 64 B de
# RAM interna, así que esta aplicación necesita la PSRAM del QSPI Pmod. Por lo
# mismo la pila va en memoria externa (la cadena de impresión usa 40 bytes).
# =============================================================================
        .equ P,         0x10000000
        .equ CYCLES,    0x14
        .equ INPUT,     0x20000000
        .equ LOGITS,    0x20000010
        .equ STACK_TOP, 0x3ff0
        .equ WIN_BYTES, 384
        # SP_DECI, VIB_ON, DOOR_JUMP, H_REF, N_VEC: en sw/frio_model.s

_start:
        li   sp, STACK_TOP
        li   s0, P
        la   a0, msg_hola
        call puts
        li   s1, 0                     # s1 = número de ventana

win_loop:
        addi sp, sp, -8                # [0] = clase, [4] = ciclos
        la   a0, msg_vec
        call puts
        mv   a0, s1
        call putdec
        la   a0, msg_nl
        call puts

        li   t0, WIN_BYTES
        mul  a0, s1, t0
        la   t0, ventanas
        add  a0, a0, t0
        lw   t0, CYCLES(s0)
        sw   t0, 4(sp)
        call features                  # ---- 16 rasgos -> INPUT ----
        lw   t0, CYCLES(s0)
        lw   t1, 4(sp)
        sub  t0, t0, t1
        sw   t0, 4(sp)
        call print_feats

        lw   t0, CYCLES(s0)
        sw   t0, 4(sp)
        call infer                     # ---- red neuronal ----
        sw   a0, 0(sp)
        lw   t0, CYCLES(s0)
        lw   t1, 4(sp)
        sub  t0, t0, t1
        sw   t0, 4(sp)
        la   a0, msg_res
        call print_result

        addi sp, sp, 8
        addi s1, s1, 1
        li   t0, N_VEC
        blt  s1, t0, win_loop

        la   a0, msg_fin
        call puts
        li   a0, 0
        ecall

# -----------------------------------------------------------------------------
# features(a0 = ventana): 16 rasgos int8 en INPUT. Varias pasadas simples por
# la ventana (es una vez por hora: se prefiere claridad a velocidad).
# -----------------------------------------------------------------------------
features:
        addi sp, sp, -16
        sw   ra, 0(sp)
        sw   s1, 4(sp)
        sw   gp, 8(sp)
        sw   tp, 12(sp)
        mv   s1, a0                    # s1 = T[0]; HR en +128; V en +256

        # ---- temperatura: f2, f3, f14, f13 ----
        call stats                     # a3 = suma, a4 = mín, a5 = máx
        srai a0, a3, 6
        li   t0, SP_DECI
        sub  a0, a0, t0
        li   a1, 2
        call fput                      # f2 = T media - consigna
        sub  a0, a5, a4
        li   a1, 3
        call fput                      # f3 = T máx - mín
        li   t0, SP_DECI
        sub  a0, a4, t0
        li   a1, 14
        call fput                      # f14 = T mín - consigna
        lh   a0, 126(s1)
        lh   t0, 0(s1)
        sub  a0, a0, t0
        li   a1, 13
        call fput                      # f13 = T[63] - T[0]

        # ---- humedad: f6, f7 ----
        addi a0, s1, 128
        call stats
        srai a0, a3, 6
        li   t0, H_REF
        sub  a0, a0, t0
        srai a0, a0, 1
        li   a1, 6
        call fput                      # f6 = (HR media - 85 %) / 2
        sub  a0, a5, a4
        srai a0, a0, 1
        li   a1, 7
        call fput                      # f7 = (HR máx - mín) / 2

        # ---- vibración, pasada 1: encendido, arranques, media, máximo ----
        addi a0, s1, 256
        li   a3, 0                     # minutos encendido
        li   a4, 0                     # arranques
        li   a5, 0                     # suma de V encendido
        li   gp, 0                     # V máxima
        li   tp, 1                     # ¿encendido el minuto anterior? (el 0 no cuenta como arranque)
        li   t2, 64
v1_loop:
        lh   t0, 0(a0)
        ble  t0, gp, v1_nmax
        mv   gp, t0
v1_nmax:
        li   t1, VIB_ON
        ble  t0, t1, v1_off
        addi a3, a3, 1
        add  a5, a5, t0
        bnez tp, v1_was
        addi a4, a4, 1
v1_was:
        li   tp, 1
        j    v1_next
v1_off:
        li   tp, 0
v1_next:
        addi a0, a0, 2
        addi t2, t2, -1
        bnez t2, v1_loop
        slli a0, a3, 1
        li   a1, 0
        call fput                      # f0 = ciclo de trabajo
        slli a0, a4, 4
        li   a1, 1
        call fput                      # f1 = arranques
        srai a0, gp, 2
        li   a1, 9
        call fput                      # f9 = V máx / 4
        mv   a0, a5
        mv   a1, a3
        call sdiv
        srai a0, a0, 1
        li   a1, 8
        call fput                      # f8 = V media encendido / 2

        # ---- vibración, pasada 2: encendido más largo y aspereza ----
        addi a0, s1, 256
        li   a3, 0                     # racha actual
        li   a4, 0                     # racha más larga
        li   a5, 0                     # Σ |V[i] - V[i-1]| con ambos encendidos
        li   gp, 0                     # cuántos pares
        li   tp, -1                    # V anterior, o -1 si estaba apagado
        li   t2, 64
v2_loop:
        lh   t0, 0(a0)
        li   t1, VIB_ON
        bgt  t0, t1, v2_on
        li   a3, 0
        li   tp, -1
        j    v2_next
v2_on:
        addi a3, a3, 1
        ble  a3, a4, v2_nb
        mv   a4, a3
v2_nb:
        bltz tp, v2_first
        sub  t1, t0, tp
        bgez t1, v2_abs
        neg  t1, t1
v2_abs:
        add  a5, a5, t1
        addi gp, gp, 1
v2_first:
        mv   tp, t0
v2_next:
        addi a0, a0, 2
        addi t2, t2, -1
        bnez t2, v2_loop
        slli a0, a4, 1
        li   a1, 12
        call fput                      # f12 = encendido más largo
        slli a0, a5, 2
        mv   a1, gp
        call sdiv
        li   a1, 10
        call fput                      # f10 = aspereza

        # ---- T minuto a minuto, separada por compresor encendido/apagado ----
        lh   tp, 0(s1)                 # T anterior
        addi a0, s1, 2
        li   a3, 0                     # Σ dT encendido
        li   a4, 0                     # minutos encendido
        li   a5, 0                     # Σ dT apagado
        li   gp, 0                     # aperturas de puerta
        li   t2, 63
td_loop:
        lh   t0, 0(a0)
        sub  t1, t0, tp                # dT
        mv   tp, t0
        li   t0, DOOR_JUMP
        ble  t1, t0, td_nd
        addi gp, gp, 1
td_nd:
        lh   t0, 256(a0)               # V del mismo minuto
        li   a2, VIB_ON
        ble  t0, a2, td_off
        add  a3, a3, t1
        addi a4, a4, 1
        j    td_next
td_off:
        add  a5, a5, t1
td_next:
        addi a0, a0, 2
        addi t2, t2, -1
        bnez t2, td_loop
        slli a0, gp, 4
        li   a1, 11
        call fput                      # f11 = aperturas de puerta
        slli a0, a5, 4
        li   a1, 63
        sub  a1, a1, a4
        call sdiv
        li   a1, 4
        call fput                      # f4 = subida de T por minuto apagado (x16)
        slli a0, a3, 4
        neg  a0, a0
        mv   a1, a4
        call sdiv
        li   a1, 5
        call fput                      # f5 = bajada de T por minuto encendido (x16)

        # ---- actividad de la humedad: f15 ----
        addi a0, s1, 128
        lh   tp, 0(a0)
        addi a0, a0, 2
        li   a3, 0
        li   t2, 63
hd_loop:
        lh   t0, 0(a0)
        sub  t1, t0, tp
        mv   tp, t0
        bgez t1, hd_abs
        neg  t1, t1
hd_abs:
        add  a3, a3, t1
        addi a0, a0, 2
        addi t2, t2, -1
        bnez t2, hd_loop
        srai a0, a3, 2
        li   a1, 15
        call fput                      # f15 = Σ |dHR| / 4

        lw   ra, 0(sp)
        lw   s1, 4(sp)
        lw   gp, 8(sp)
        lw   tp, 12(sp)
        addi sp, sp, 16
        ret

# stats(a0 = 64 x int16) -> a3 = suma, a4 = mínimo, a5 = máximo   (usa t0, t2)
stats:
        lh   a4, 0(a0)
        mv   a5, a4
        li   a3, 0
        li   t2, 64
st_loop:
        lh   t0, 0(a0)
        add  a3, a3, t0
        bge  t0, a4, st_nmin
        mv   a4, t0
st_nmin:
        ble  t0, a5, st_nmax
        mv   a5, t0
st_nmax:
        addi a0, a0, 2
        addi t2, t2, -1
        bnez t2, st_loop
        ret

# fput(a0 = valor, a1 = número de rasgo): satura a int8 y guarda en INPUT  (usa t0)
fput:
        li   t0, 127
        ble  a0, t0, fp_hi
        mv   a0, t0
fp_hi:
        li   t0, -128
        bge  a0, t0, fp_lo
        mv   a0, t0
fp_lo:
        li   t0, INPUT
        add  t0, t0, a1
        sb   a0, 0(t0)
        ret

# sdiv: a0 = a0 / a1 truncando hacia 0 (a1 >= 0; si a1 = 0 da 0). Usa udiv.
sdiv:
        beqz a1, sd_zero
        bgez a0, udiv                  # positivo: división sin signo directa
        addi sp, sp, -4
        sw   ra, 0(sp)
        neg  a0, a0
        call udiv
        neg  a0, a0
        lw   ra, 0(sp)
        addi sp, sp, 4
        ret
sd_zero:
        li   a0, 0
        ret

# print_feats: "  rasgos=a,b,...,p ciclos=N"  (ciclos en 12(sp) al entrar)
print_feats:
        addi sp, sp, -8
        sw   ra, 0(sp)
        la   a0, msg_rasgos
        call puts
        li   t0, 0
        sw   t0, 4(sp)
pf_loop:
        lw   t0, 4(sp)
        li   t1, INPUT
        add  t1, t1, t0
        lb   a0, 0(t1)
        call print_int
        lw   t0, 4(sp)
        addi t0, t0, 1
        sw   t0, 4(sp)
        li   t1, 16
        bge  t0, t1, pf_end
        li   a0, ','
        call putc
        j    pf_loop
pf_end:
        la   a0, msg_ciclos
        call puts
        lw   a0, 12(sp)
        call putdec
        la   a0, msg_nl
        call puts
        lw   ra, 0(sp)
        addi sp, sp, 8
        ret

        .align 2
msg_hola:   .asciz "Mantenimiento predictivo de camara de frio (TinyML 16-16-3)\n"
msg_vec:    .asciz "ventana "
msg_rasgos: .asciz "  rasgos="
msg_res:    .asciz "  clase="
msg_c0:     .asciz "normal"
msg_c1:     .asciz "burlete"
msg_c2:     .asciz "compresor"
msg_logits: .asciz " logits="
msg_ciclos: .asciz " ciclos="
msg_nl:     .asciz "\n"
msg_fin:    .asciz "listo.\n"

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
# frio_model.s — GENERADO por ml/train_frio.py (no editar a mano)
# Red 16 -> 16 (ReLU) -> 3 int8 (mismo formato que tinyml_model.s) y
# ventanas de prueba de 64 minutos: T[64], HR[64], vib[64] (int16).
# =============================================================================
        .equ M1,  195
        .equ SH1, 14
        .equ N_VEC, 6
        .equ SP_DECI,   30      # consigna (décimas de °C)
        .equ VIB_ON,    20      # mg: compresor encendido
        .equ DOOR_JUMP, 8       # décimas de °C en un minuto
        .equ H_REF,     850     # décimas de %HR

        .align 4
layer1:
        .byte -12, -16, -7, -1, 4, -4, 1, 4, 5, 11, -10, -11, -5, 6, -5, -1
        .word 0
        .byte 57, 10, -11, 5, -2, -16, 55, 1, 18, -1, 21, -17, -2, 45, 24, -18
        .word -1948
        .byte -18, 6, 23, 12, 1, 42, -21, 1, -29, 34, -8, 12, 1, -12, -12, 16
        .word 934
        .byte 10, 21, 57, -20, 7, -127, -51, 13, 32, -7, 13, -19, 14, 4, -86, -41
        .word 4115
        .byte 2, 10, -1, -11, 1, -15, 6, -5, -8, -7, -6, 5, -1, -4, 0, -9
        .word -103
        .byte -4, -5, -10, -4, 0, -13, -3, -2, -9, -1, -6, 5, -2, 5, 2, -8
        .word 0
        .byte 11, 12, -9, 3, 8, 35, 31, 0, -1, 9, -6, -21, -5, -1, 0, 11
        .word -198
        .byte 43, 1, -27, -20, 17, -15, 62, -3, 43, -36, 21, -21, 23, 25, 18, -14
        .word -1994
        .byte -5, 2, -3, -1, 12, -8, -1, -7, 6, 4, -12, -7, -2, 13, -12, -18
        .word 0
        .byte -8, 3, 10, -13, -3, -41, -22, 10, 33, -23, 14, 34, 12, -20, -15, 18
        .word 698
        .byte 53, 22, -37, 13, -2, 6, 30, -2, 4, 0, -109, 5, -5, 31, 26, -13
        .word 1517
        .byte -55, -10, 46, -32, -2, -96, -30, 28, 31, -16, 27, 50, -6, -39, -21, 45
        .word 5207
        .byte -16, 7, -2, -6, -3, 1, -6, -7, -5, -1, -7, -4, -11, 9, 6, 8
        .word -218
        .byte 8, 1, -16, 39, -4, 40, 16, -7, -55, 61, -18, 3, 12, 18, -4, 5
        .word 382
        .byte -11, -4, 0, 8, -20, -1, 7, -5, 2, 2, 3, 2, 1, 5, 9, -9
        .word 0
        .byte 51, 26, -21, 15, -2, 4, 39, -8, -20, 13, -10, -29, 8, 27, 10, -4
        .word -1898
layer1_end:
layer2:
        .byte -7, -49, 67, 29, 11, 24, 9, -40, -7, -2, 49, 6, -6, 65, 0, -24
        .word 87
        .byte 5, 108, -39, -115, 7, 16, 39, 47, -16, -23, 70, -92, -10, 85, -11, 80
        .word -516
        .byte 7, 17, -65, 74, 5, -1, -16, 20, -4, 16, -127, 64, -14, -102, -4, -40
        .word 85
layer2_end:

        .align 2
ventanas:                              # 384 bytes cada una
        # ---- normal ----
        .half 35, 37, 38, 37, 35, 33, 31, 29, 27, 25, 23, 24, 24, 25, 26, 27, 28, 30, 31, 32, 33, 34, 36, 37, 38, 36, 34, 32, 30, 28, 26, 24, 22, 23, 24, 24, 26, 27, 28, 29, 29, 31, 31, 32, 34, 35, 36, 37, 35, 33, 31, 29, 27, 36, 34, 32, 30, 28, 26, 24, 22, 23, 24, 24
        .half 868, 875, 871, 864, 861, 855, 851, 848, 842, 841, 836, 841, 845, 845, 849, 850, 855, 858, 856, 861, 861, 863, 861, 865, 868, 863, 853, 848, 837, 833, 823, 827, 821, 832, 834, 839, 837, 841, 842, 845, 850, 856, 860, 866, 873, 874, 877, 879, 873, 864, 858, 851, 845, 905, 893, 887, 877, 865, 863, 859, 847, 844, 849, 858
        .half 3, 2, 4, 69, 63, 62, 58, 62, 65, 63, 67, 6, 8, 8, 5, 6, 2, 6, 5, 6, 7, 4, 5, 5, 7, 63, 58, 63, 69, 65, 65, 64, 70, 5, 3, 6, 5, 6, 6, 3, 4, 5, 3, 5, 7, 4, 4, 5, 62, 68, 68, 59, 62, 68, 64, 60, 65, 73, 65, 68, 68, 4, 3, 6
        # ---- normal ----
        .half 33, 33, 34, 35, 36, 37, 37, 38, 37, 35, 33, 31, 29, 28, 26, 25, 24, 22, 23, 24, 24, 25, 25, 27, 27, 28, 30, 30, 31, 31, 33, 33, 34, 35, 37, 37, 38, 39, 38, 36, 34, 33, 31, 29, 28, 26, 24, 23, 27, 26, 25, 23, 21, 22, 23, 24, 25, 26, 27, 27, 28, 28, 30, 30
        .half 859, 865, 865, 868, 874, 875, 875, 881, 880, 872, 863, 860, 854, 846, 845, 846, 841, 835, 837, 841, 842, 842, 846, 850, 855, 858, 860, 860, 864, 870, 875, 878, 882, 887, 890, 890, 888, 894, 883, 873, 864, 854, 849, 836, 834, 830, 833, 828, 932, 927, 918, 908, 896, 900, 900, 900, 903, 902, 903, 905, 909, 906, 908, 909
        .half 3, 6, 2, 4, 5, 6, 2, 5, 99, 103, 99, 100, 98, 94, 102, 94, 99, 104, 4, 5, 1, 5, 2, 4, 5, 6, 4, 4, 4, 7, 5, 7, 4, 3, 4, 2, 3, 4, 105, 97, 107, 95, 95, 99, 92, 96, 93, 110, 96, 93, 101, 97, 98, 2, 4, 5, 4, 4, 2, 3, 3, 1, 6, 6
        # ---- burlete ----
        .half 35, 34, 34, 35, 35, 34, 34, 34, 34, 34, 34, 33, 33, 33, 33, 33, 33, 32, 32, 33, 33, 33, 33, 33, 32, 33, 32, 32, 32, 32, 32, 32, 31, 31, 31, 31, 31, 31, 30, 30, 29, 29, 29, 46, 46, 46, 61, 61, 61, 60, 60, 59, 58, 57, 57, 57, 57, 57, 56, 57, 57, 57, 57, 57
        .half 876, 877, 868, 868, 870, 872, 870, 873, 872, 877, 881, 881, 879, 879, 878, 879, 878, 879, 881, 883, 880, 878, 879, 881, 882, 880, 880, 883, 885, 884, 882, 881, 883, 882, 883, 881, 886, 888, 885, 880, 880, 879, 879, 951, 941, 926, 1000, 979, 960, 951, 939, 931, 927, 923, 917, 910, 903, 902, 902, 899, 904, 906, 904, 896
        .half 51, 56, 62, 64, 57, 56, 54, 56, 46, 61, 55, 43, 60, 55, 50, 50, 62, 51, 49, 54, 58, 48, 57, 59, 47, 53, 57, 51, 59, 60, 48, 64, 52, 55, 48, 59, 51, 54, 57, 57, 54, 54, 56, 60, 58, 54, 58, 52, 66, 55, 50, 51, 129, 66, 51, 61, 54, 56, 56, 61, 55, 54, 57, 63
        # ---- burlete ----
        .half 128, 128, 128, 128, 128, 128, 128, 128, 128, 128, 127, 127, 127, 127, 127, 126, 127, 126, 127, 126, 127, 127, 127, 127, 127, 127, 127, 139, 139, 138, 138, 139, 139, 138, 138, 138, 138, 137, 138, 137, 137, 137, 136, 136, 136, 136, 136, 135, 134, 134, 134, 133, 133, 133, 132, 132, 132, 132, 132, 132, 131, 131, 130, 130
        .half 885, 880, 888, 888, 886, 887, 885, 883, 884, 881, 878, 879, 882, 887, 890, 889, 885, 882, 884, 885, 883, 888, 891, 892, 889, 888, 891, 930, 918, 915, 914, 909, 906, 901, 897, 901, 895, 896, 892, 887, 892, 893, 890, 889, 891, 890, 887, 889, 888, 885, 887, 886, 880, 882, 880, 880, 877, 878, 876, 880, 879, 880, 881, 881
        .half 47, 43, 44, 51, 52, 52, 45, 49, 51, 55, 54, 45, 52, 43, 34, 51, 51, 46, 43, 39, 50, 46, 42, 57, 46, 48, 49, 49, 49, 53, 57, 50, 55, 49, 51, 50, 54, 44, 43, 53, 48, 44, 50, 47, 45, 44, 45, 125, 44, 51, 46, 49, 48, 48, 52, 44, 57, 43, 42, 41, 38, 50, 50, 41
        # ---- compresor ----
        .half 31, 32, 32, 32, 32, 31, 32, 32, 32, 32, 33, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 31, 31, 32, 31, 31, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 31, 31, 31, 32, 32, 31, 31, 32, 32, 32, 32, 32, 32, 32, 33, 32, 33, 33, 33, 33, 33, 33, 32, 32
        .half 794, 795, 800, 803, 808, 811, 806, 803, 802, 807, 810, 808, 803, 802, 800, 795, 797, 791, 796, 801, 799, 797, 792, 789, 789, 789, 791, 794, 793, 788, 782, 785, 783, 783, 790, 790, 794, 798, 798, 796, 792, 793, 790, 794, 794, 795, 792, 790, 788, 789, 784, 786, 794, 795, 799, 801, 804, 806, 805, 798, 802, 802, 798, 799
        .half 175, 182, 201, 187, 176, 254, 193, 194, 197, 178, 168, 164, 167, 172, 178, 183, 169, 224, 178, 186, 185, 172, 159, 154, 170, 226, 167, 158, 161, 186, 163, 167, 179, 141, 176, 172, 248, 166, 182, 169, 190, 189, 180, 186, 202, 163, 175, 163, 175, 174, 227, 265, 183, 180, 170, 180, 167, 163, 153, 194, 170, 168, 174, 205
        # ---- burlete ----
        .half 30, 28, 27, 26, 23, 25, 26, 27, 29, 30, 32, 33, 34, 36, 34, 32, 31, 29, 28, 26, 25, 23, 24, 26, 27, 28, 29, 30, 31, 32, 33, 40, 38, 37, 35, 33, 31, 29, 28, 26, 25, 24, 25, 26, 28, 29, 30, 31, 33, 34, 35, 36, 35, 33, 31, 30, 28, 27, 26, 24, 25, 26, 27, 28
        .half 904, 898, 888, 880, 874, 880, 891, 897, 898, 908, 911, 919, 922, 925, 914, 910, 901, 893, 890, 886, 880, 875, 882, 886, 888, 889, 893, 898, 906, 908, 911, 1000, 982, 964, 944, 929, 922, 914, 911, 905, 897, 895, 904, 917, 927, 933, 937, 937, 942, 943, 950, 952, 938, 921, 910, 900, 890, 888, 881, 877, 881, 885, 888, 896
        .half 100, 93, 100, 92, 91, 3, 4, 6, 5, 3, 2, 2, 0, 6, 92, 93, 91, 92, 93, 77, 89, 96, 5, 4, 4, 4, 3, 4, 1, 7, 4, 4, 93, 87, 84, 92, 93, 83, 91, 137, 97, 107, 7, 3, 1, 4, 4, 3, 1, 5, 4, 5, 95, 88, 90, 91, 99, 93, 87, 88, 4, 5, 5, 6
