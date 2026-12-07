# mini-rv32e v5 — Reloj de memoria rápido y TinyML

La v5 es la v4 (QSPI, caché, RAM interna, interrupciones, `wfi`, UART, PWM, I2C de hardware) más tres piezas nuevas:

1. **SCK rápido:** la memoria externa funciona a la misma frecuencia que el chip, el doble que antes.
2. **`dot4`:** una instrucción para redes neuronales int8, que hace 4 multiplicaciones-acumulaciones por instrucción.
3. **Búfer de datos:** los loads a la memoria externa traen 16 bytes en ráfaga, ideal para leer los pesos de una red.

Todos los programas de la v1 a la v4 corren sin cambios. Con la configuración por defecto, el comportamiento es compatible con la placa.

## Contenido del proyecto

| Carpeta o archivo | Qué hay |
|---|---|
| `src/` | RTL en Verilog. El top es `tt_um_jclanas2019_minirv32e_v5` (`project.v`). |
| `sw/` | firmware RISC-V (RV32E) y el ensamblador `asm.py` |
| `ml/` | entrenamiento de los modelos TinyML (numpy) |
| `test/` | pruebas cocotb y el banco de pruebas Verilog rápido |
| `micropython/` | emulador de memoria y script para usar el chip con la placa de Tiny Tapeout |
| `docs/info.md`, `info.yaml` | hoja de datos y configuración para Tiny Tapeout |
| [`SENSORES.md`](SENSORES.md) | nodo de temperatura, humedad y vibración (circuito, BOM y firmware) |
| [`FRIO.md`](FRIO.md) | mantenimiento predictivo de cámaras de frío |

## Requisitos (Mac con Apple Silicon)

```bash
brew install icarus-verilog verilator yosys python
pip3 install cocotb numpy
```

---

## 1. SCK rápido

| | SCK lento (por defecto) | SCK rápido (`QSPI_CFG` bit 2) |
|---|---|---|
| Frecuencia | clk/2 | **clk** |
| Duración promedio de una transacción QSPI (nodo IoT) | 88,8 ciclos | **44,6 ciclos** (medido) |
| ¿Se puede emular con el RP2 ciclo a ciclo? | **Sí** | **No:** requiere memoria real (QSPI Pmod) |

**Cómo funciona:** SCK = `~clk` mientras hay transferencia (una compuerta AND sin glitches, porque la habilitación cambia cuando `~clk` vale 0). Los datos salen en el flanco de subida de `clk`, la memoria los lee medio ciclo después y lo que devuelve se captura en el flanco de **bajada** de `clk`. Es el modo 0 de SPI, al doble de velocidad.

**Medido en el nodo IoT:** el tiempo de bus QSPI bajó de 29.529 a 15.017 ciclos (exactamente la mitad), y los ciclos activos bajaron un **25%** (de 47.620 a 35.751). El resto del tiempo activo es cálculo y UART.

**Dónde no ayuda:** en lazos que ya están en la caché. El PID pasa de 91,3 a 88,5 ciclos por iteración. El SCK rápido sirve para **código frío, datos y pesos**, no para lazos calientes.

> **Corrección:** en la v4 estimé que esperar a la memoria era ~95% del tiempo activo del nodo IoT. Medido en simulación es **~70%**.

## 2. TinyML: clasificador de vibración int8

### El modelo (`ml/train_tinyml.py`)

- **Problema:** con 16 muestras del eje X del ADXL345 (100 Hz), decidir si la máquina está **normal**, en **desbalance** (oscilación lenta y fuerte) o con **golpeteo** (oscilación rápida).
- **Red:** 16 entradas int8 → 16 neuronas ReLU → 3 salidas. Son 323 parámetros, 380 bytes en flash.
- **Entrenamiento** en numpy (sin frameworks) con datos **sintéticos** cuyas clases se solapan a propósito. Cuantización int8 con recuantización `(acc · M1) >> SH1`, como TensorFlow Lite Micro.
- **Precisión** en 900 ventanas de prueba: **88,7% en float y 88,1% en int8.** La cuantización cuesta 0,6 puntos.

```bash
make model      # reentrena y regenera sw/tinyml_model.s y ml/tinyml_ref.json
```

> Los datos son sintéticos. Para una máquina real hay que reentrenar con mediciones de esa máquina; el flujo es el mismo.

### La instrucción `dot4`

```
dot4 rd, rs1, rs2     rd = rd + Σ int8(rs1.byte[i]) × int8(rs2.byte[i]),  i = 0..3
                      (custom-0, funct3 = 001)        en GCC: .insn r 0x0B, 1, 0, rd, rs1, rs2
```

Usa un solo multiplicador de 8×8 con signo, un byte por ciclo (4 ciclos). Con 4 multiplicadores en paralelo sería 1 ciclo, pero costaba **9.700 µm² más** y la inferencia solo mejoraba un 7%, porque está limitada por la memoria.

### El firmware (`sw/tinyml.s`)

- Las 16 entradas viven en **4 registros** y la capa oculta en **otros 4**: no se toca la memoria para las activaciones.
- Cada neurona se guarda como 16 pesos + sesgo, y los pesos se leen **en orden estricto**. Así el búfer de datos de 1 línea entrega 16 bytes por ráfaga.
- Incluye la misma red **sin `dot4`** (`lb` + `lb` + `mac` por peso) para comparar.

### Resultados (medidos)

**Exactitud:** los logits del chip coinciden **bit a bit** con la referencia de Python en los 6 vectores de prueba, con y sin `dot4`. Eso incluye un vector que el modelo clasifica mal: el chip se equivoca igual que Python, como debe ser.

**Velocidad**, una inferencia (304 MACs):

| Configuración | Sin `dot4` (`lb`+`mac`) | Con `dot4` |
|---|---:|---:|
| SCK lento, sin búfer de datos (como la v4) | 35.900 ciclos | 10.096 |
| SCK lento + búfer de datos | 27.018 | 7.178 |
| SCK rápido, sin búfer | 24.268 | 5.980 |
| **SCK rápido + búfer de datos** | 19.690 | **4.474** |

**De 35.900 a 4.474 ciclos: 8 veces más rápido.** A 20 MHz son **0,22 ms por inferencia** (~4.500 por segundo). Clasificar la vibración cada segundo ocupa al procesador el 0,02% del tiempo.

### Aplicación: mantenimiento predictivo de cámaras de frío

La misma red, con otros pesos, avisa con semanas de anticipación que **el burlete de la puerta** o **el compresor** se están gastando. Usa temperatura, humedad y la vibración del compresor. Ver **[FRIO.md](FRIO.md)**.

## 3. Búfer de datos (`src/sbuf.v`)

Es una línea de 16 bytes para loads a la memoria externa. Un fallo trae la línea completa en ráfaga, y los siguientes loads a esa línea salen en 1 ciclo. Las escrituras van a la memoria (*write-through*) y **actualizan** la línea si coincide, así nunca se lee un dato viejo. Está separado de la caché de instrucciones para que los pesos de la red no la "ensucien".

## 4. Registros

`QSPI_CFG` (`0x1000_003C`):

| Bit | Función | Reset |
|---|---|---|
| 0 | QSPI (1) / SPI (0) | 1 |
| 1 | Caché de instrucciones | 1 |
| 2 | **SCK rápido** (v5) | **0** (compatible con la placa) |
| 3 | **Búfer de datos** (v5) | **1** |
| 7:4 | Ciclos dummy de lectura QSPI | 6 |

`0x6F` = todo activado (para el chip con memoria real). `sw/fastvariant.py` genera la variante de cualquier programa que lo escribe al arrancar. Las variantes `*_20mhz` del firmware de sensores ya lo hacen.

## 5. Área (SKY130, Yosys)

| Módulo | µm² |
|---|---:|
| Caché de instrucciones | 47.100 |
| Banco de registros | 27.400 |
| Núcleo (control, CSRs, `mac`, `dot4`) | 21.400 |
| RAM interna (64 B) | 19.900 |
| Periféricos | 12.600 |
| **Búfer de datos (nuevo)** | **8.200** |
| Controlador QSPI | 8.100 |
| I2C, ALU, UARTs, resto | 15.900 |
| **Total** | **160.600** |

Son **56% de 8×2 tiles**: se acerca al límite. La v4 tenía 148.100 µm² (51%). Si GitHub Actions no logra rutearlo en 8×2, las opciones son, en orden: quitar el búfer de datos (–8.200; TinyML pierde ~30%), quitar un canal de PWM o volver a la v4 (está en el respaldo `mini-rv32i-completo-v1-a-v5.zip`).

## 6. Uso

```bash
make fast     # 6 programas con SCK lento + 5 con SCK rápido (modelo de memoria Verilog)
make test     # 9 pruebas cocotb, incluye TinyML y cámaras de frío idénticos a Python (~2 min)
make bench    # PID y TinyML en todas las configuraciones de memoria
make lint
```

En la placa (SCK lento):

```python
>>> minirv_run.run("tinyml_full.hex")
```

## 7. Limitaciones y próximos pasos

- **El SCK rápido no se verificó con memoria real ni con los retardos de los pines de Tiny Tapeout.** Captura los datos medio ciclo después (25 ns a 20 MHz). Si en silicio falla, el chip sigue funcionando con SCK lento (el valor por defecto).
- **TinyML todavía no está integrado en el nodo de sensores:** con 64 bytes de RAM interna, la pila (48 B), la entrada de la red (16 B) y los registros que guarda `infer` no caben a la vez. Hay dos caminos: 128 bytes de RAM interna (+20.000 µm²) o reorganizar el firmware para medir y clasificar en fases separadas.
- **Modelo entrenado con datos sintéticos.** Hace falta reentrenarlo con datos reales.
- **No probado en silicio.** Verificado en simulación (Verilog con SCK lento y rápido, cocotb con el emulador), con lint y síntesis SKY130.
