# =============================================================================
# test_v4.s — Pruebas de la RAM interna (scratchpad) de mini-rv32e v4
# -----------------------------------------------------------------------------
#  1. Bytes, medias palabras y palabras (con extensión de signo)
#  2. Reflejo: 0x2000_0040 es la misma celda que 0x2000_0000 (64 bytes)
#  3. Pila interna: recursión con sp = 0x2000_0040
#  4. Ejecutar código copiado a la RAM interna
#  5. Velocidad: 16 load+store en RAM interna vs memoria QSPI externa
# =============================================================================
        .equ P,      0x10000000
        .equ CYCLES, 0x14
        .equ SPAD,   0x20000000

_start:
        li   sp, 0x3ff0                # (la pila parte en memoria externa)
        li   s0, SPAD

# ---- 1. Anchos de acceso -----------------------------------------------------
        li   a5, 1
        li   t0, 0x8081f0f1
        sw   t0, 0(s0)
        lw   t1, 0(s0)
        bne  t0, t1, fail
        lb   t1, 0(s0)                 # 0xf1 -> -15
        li   t2, -15
        bne  t1, t2, fail
        lhu  t1, 2(s0)                 # 0x8081
        li   t2, 0x8081
        bne  t1, t2, fail
        li   t0, 0xaa
        sb   t0, 1(s0)
        li   t0, 0x1234
        sh   t0, 6(s0)
        lw   t1, 0(s0)
        li   t2, 0x8081aaf1
        bne  t1, t2, fail
        lhu  t1, 6(s0)
        li   t2, 0x1234
        bne  t1, t2, fail

# ---- 2. Reflejo de direcciones ------------------------------------------------
        li   a5, 2
        li   t0, 0x5a5a
        sw   t0, 0x40(s0)              # 0x2000_0040 ...
        lw   t1, 0(s0)                 # ... es 0x2000_0000
        bne  t0, t1, fail

# ---- 3. Pila en la RAM interna: suma recursiva 1+2+3+4+5 = 15 ------------------
        li   a5, 3
        li   sp, 0x20000040            # tope de la RAM interna
        li   a0, 5
        call suma
        li   t0, 15
        bne  a0, t0, fail
        li   t0, 0x20000040
        bne  sp, t0, fail              # la pila debe quedar equilibrada

# ---- 4. Ejecutar desde la RAM interna -------------------------------------------
        li   a5, 4
        li   t0, 0x02a00513            # addi a0, x0, 42
        sw   t0, 0x10(s0)
        li   t0, 0x00008067            # ret
        sw   t0, 0x14(s0)
        li   a0, 0
        addi t1, s0, 0x10
        jalr ra, 0(t1)                 # llamar al código en 0x2000_0010
        li   t0, 42
        bne  a0, t0, fail

# ---- 5. Velocidad: RAM interna vs memoria externa -------------------------------
        li   a5, 5
        mv   a0, s0
        call mem_loop                  # calienta la caché de instrucciones
        mv   a0, s0
        call mem_loop                  # a0 = ciclos con RAM interna
        mv   a3, a0
        li   a0, 0x3000                # memoria QSPI externa
        call mem_loop
        mv   a4, a0
        slli t0, a3, 1
        bge  t0, a4, fail              # interna debe ser > 2 veces más rápida
                                       # (en v5 el búfer de datos acelera los loads
                                       #  externos: los stores siguen siendo lentos)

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

# suma(a0 = n) -> a0 = 1 + 2 + ... + n   (recursiva: usa la pila)
suma:
        beqz a0, suma_fin
        addi sp, sp, -8
        sw   ra, 4(sp)
        sw   a0, 0(sp)
        addi a0, a0, -1
        call suma
        lw   t0, 0(sp)
        add  a0, a0, t0
        lw   ra, 4(sp)
        addi sp, sp, 8
suma_fin:
        ret

# mem_loop(a0 = dirección base) -> a0 = ciclos de 16 load + store
mem_loop:
        li   t0, P
        lw   t1, CYCLES(t0)
        li   t2, 16
ml_loop:
        lw   a1, 0(a0)
        addi a1, a1, 1
        sw   a1, 0(a0)
        addi t2, t2, -1
        bnez t2, ml_loop
        lw   a0, CYCLES(t0)
        sub  a0, a0, t1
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
msg_ok:   .asciz "mini-rv32e v4: RAM interna OK.\n"
msg_fail: .asciz "FALLO en las pruebas de la RAM interna.\n"
