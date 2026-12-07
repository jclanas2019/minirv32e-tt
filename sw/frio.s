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

