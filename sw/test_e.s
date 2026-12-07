# =============================================================================
# test_e.s — Pruebas para mini-rv32e (versión Tiny Tapeout)
# -----------------------------------------------------------------------------
# Es test.s adaptado a RV32E (solo x0..x15: t3/t4/t6 pasan a a3/a4/a5) más
# pruebas de mul, mac, GPIO y el contador de ciclos.
# Cada prueba guarda su número en a5; si algo falla salta a "fail" con
# a0 = número de la prueba. Si todo pasa, a0 = 0.
# Al final escribe un mensaje en la "consola": una dirección especial que el
# testbench intercepta e imprime como carácter (E/S mapeada en memoria, MMIO).
# =============================================================================
        .equ CONSOLE,  0x10000000
        .equ GPIO_OUT, 0x1000000C
        .equ CYCLES,   0x10000014

        .text
_start:
        li   sp, 0x3ff0            # pila al final de la RAM de 16 KiB

# ---- Prueba 1: suma y resta ---------------------------------------------------
        li   a5, 1
        li   t0, 5
        li   t1, 7
        add  t2, t0, t1            # 12
        li   a3, 12
        bne  t2, a3, fail
        sub  t2, t0, t1            # -2
        li   a3, -2
        bne  t2, a3, fail

# ---- Prueba 2: lógica con inmediatos ------------------------------------------
        li   a5, 2
        li   t0, 0x0f0
        andi t1, t0, 0x0ff         # 0x0f0
        ori  t2, t0, 0x00f         # 0x0ff
        xori a3, t0, -1            # ~0x0f0 = 0xffffff0f
        li   a4, 0x0f0
        bne  t1, a4, fail
        li   a4, 0x0ff
        bne  t2, a4, fail
        li   a4, 0xffffff0f
        bne  a3, a4, fail

# ---- Prueba 3: desplazamientos (lógico vs aritmético) -------------------------
        li   a5, 3
        li   t0, -16               # 0xfffffff0
        srli t1, t0, 4             # 0x0fffffff (entran ceros)
        srai t2, t0, 4             # 0xffffffff = -1 (se copia el signo)
        slli a3, t0, 4             # 0xffffff00
        li   a4, 0x0fffffff
        bne  t1, a4, fail
        li   a4, -1
        bne  t2, a4, fail
        li   a4, -256
        bne  a3, a4, fail

# ---- Prueba 4: comparaciones con y sin signo ---------------------------------
        li   a5, 4
        li   t0, -1
        li   t1, 1
        slt  t2, t0, t1            # -1 < 1  -> 1 (con signo)
        sltu a3, t0, t1            # 0xffffffff < 1 -> 0 (sin signo)
        li   a4, 1
        bne  t2, a4, fail
        bnez a3, fail

# ---- Prueba 5: LUI, AUIPC y constantes grandes --------------------------------
        li   a5, 5
        lui  t0, 0x12345           # 0x12345000
        addi t0, t0, 0x678         # 0x12345678
        li   t1, 0x12345678        # el ensamblador genera LUI+ADDI
        bne  t0, t1, fail
here:   auipc t2, 0                # t2 = dirección de "here"
        la   a3, here
        bne  t2, a3, fail

# ---- Prueba 6: memoria (bytes, medias palabras y extensión de signo) ---------
        li   a5, 6
        la   s0, buffer
        li   t0, 0x8081f0f1
        sw   t0, 0(s0)
        lw   t1, 0(s0)
        bne  t0, t1, fail
        lb   t1, 0(s0)             # 0xf1 -> 0xfffffff1 (con signo)
        li   t2, -15
        bne  t1, t2, fail
        lbu  t1, 0(s0)             # 0xf1 -> 0x000000f1
        li   t2, 0xf1
        bne  t1, t2, fail
        lh   t1, 2(s0)             # 0x8081 -> 0xffff8081
        li   t2, 0xffff8081
        bne  t1, t2, fail
        lhu  t1, 2(s0)             # 0x8081 -> 0x00008081
        li   t2, 0x8081
        bne  t1, t2, fail
        li   t0, 0xaa
        sb   t0, 1(s0)             # palabra = 0x8081aaf1
        li   t0, 0x1234
        sh   t0, 6(s0)             # palabra siguiente: bits altos = 0x1234
        lw   t1, 0(s0)
        li   t2, 0x8081aaf1
        bne  t1, t2, fail
        lhu  t1, 6(s0)
        li   t2, 0x1234
        bne  t1, t2, fail

# ---- Prueba 7: bucle -> suma 1..10 = 55 ---------------------------------------
        li   a5, 7
        li   t0, 0                 # acumulador
        li   t1, 1                 # i
        li   t2, 11                # límite
loop:   add  t0, t0, t1
        addi t1, t1, 1
        blt  t1, t2, loop
        li   a3, 55
        bne  t0, a3, fail

# ---- Prueba 8: llamada a función recursiva (factorial) -----------------------
        li   a5, 8
        li   a0, 5
        call factorial             # a0 = 5! = 120
        li   a3, 120
        bne  a0, a3, fail

# ---- Prueba 9: branches sin signo y x0 inmutable ------------------------------
        li   a5, 9
        li   t0, -1
        li   t1, 1
        bgeu t1, t0, fail          # 1 >= 0xffffffff ? no (sin signo)
        bge  t0, t1, fail          # -1 >= 1 ? no (con signo)
        addi x0, x0, 123           # escribir x0 no debe tener efecto
        bnez x0, fail

# ---- Prueba 10: mul y mac (multiplicador secuencial) ------------------------
        li   a5, 10
        li   t0, -7
        li   t1, 6
        mul  t2, t0, t1            # -42
        li   a3, -42
        bne  t2, a3, fail
        li   t2, 100
        li   t0, 3
        li   t1, 4
        mac  t2, t0, t1            # 112
        li   a3, 112
        bne  t2, a3, fail
        li   t0, 0x12345678
        li   t1, 0x100
        mul  t2, t0, t1            # 0x34567800
        li   a3, 0x34567800
        bne  t2, a3, fail

# ---- Prueba 11: periféricos (GPIO y contador de ciclos) ---------------------
        li   a5, 11
        li   t0, GPIO_OUT
        li   t1, 0x5                 # la v2 tiene 4 bits de GPIO_OUT
        sw   t1, 0(t0)
        lw   t2, 0(t0)
        bne  t1, t2, fail
        li   t0, CYCLES
        lw   t1, 0(t0)
        lw   t2, 0(t0)
        bgeu t1, t2, fail          # el contador debe avanzar

# ---- Todo bien: imprimir mensaje y terminar ----------------------------------
pass:
        la   a0, msg_ok
        call puts
        li   a0, 0
        ecall

fail:
        la   a0, msg_fail
        call puts
        mv   a0, a5                # código de error = número de prueba
        ecall

# =============================================================================
# Subrutinas
# =============================================================================

# factorial(a0) -> a0     (recursiva: usa la pila para guardar ra y n)
factorial:
        li   t0, 2
        blt  a0, t0, fact_base     # n < 2 -> 1
        addi sp, sp, -8
        sw   ra, 4(sp)
        sw   a0, 0(sp)
        addi a0, a0, -1
        call factorial             # a0 = (n-1)!
        lw   t1, 0(sp)             # t1 = n
        lw   ra, 4(sp)
        addi sp, sp, 8
        # No hay instrucción MUL en RV32I: multiplicamos con sumas y shifts
        mv   t2, a0                # multiplicando
        li   a0, 0                 # resultado
mul_loop:
        andi a3, t1, 1
        beqz a3, mul_skip
        add  a0, a0, t2
mul_skip:
        slli t2, t2, 1
        srli t1, t1, 1
        bnez t1, mul_loop
        ret
fact_base:
        li   a0, 1
        ret

# puts(a0 = puntero a string terminado en 0)
puts:
        li   t0, CONSOLE
puts_loop:
        lbu  t1, 0(a0)
        beqz t1, puts_end
        sw   t1, 0(t0)             # escribir en la consola (MMIO)
        addi a0, a0, 1
        j    puts_loop
puts_end:
        ret

# =============================================================================
# Datos
# =============================================================================
        .data
        .align 2
buffer:   .space 16
msg_ok:   .asciz "mini-rv32e: todas las pruebas pasaron.\n"
msg_fail: .asciz "FALLO en una prueba.\n"
