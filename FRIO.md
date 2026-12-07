# Mantenimiento predictivo de cámaras de frío con mini-rv32e v5

**Objetivo:** cambiar el **burlete** de la puerta o hacerle **mantención al compresor** *antes* de que la cámara pierda temperatura y se arruine la mercadería.

El nodo de sensores (SHT31 + ADXL345) toma una lectura por minuto. Cada 64 minutos el chip calcula 16 rasgos y una red neuronal int8 decide:

| Clase | Qué significa | Qué se nota |
|---|---|---|
| `normal` | todo bien | |
| `burlete` | goma de la puerta gastada | entra aire tibio y húmedo: la temperatura sube más rápido con el compresor apagado, el compresor trabaja más y la humedad sube y varía más |
| `compresor` | compresor o chiller perdiendo capacidad (válvulas, falta de refrigerante, rodamientos) | la temperatura baja más lento con el compresor encendido, los ciclos se alargan y la vibración sube y se vuelve irregular |

El acelerómetro va **sobre el compresor**: su vibración indica si está encendido. Así se obtiene el ciclo de trabajo sin cablear nada al tablero.

## Resultados (simulación)

**Precisión** en 1.200 ventanas de prueba: **96,8% en int8** (97,0% en float).

| Real \ Predicho | normal | burlete | compresor |
|---|---:|---:|---:|
| normal | 386 | 6 | 10 |
| burlete | 9 | 387 | 2 |
| compresor | 11 | 1 | 388 |

**Anticipación.** Simulé 120 días en 30 cámaras distintas (aislación, compresor, temperatura del galpón, aperturas de puerta y vibración de montaje diferentes). El desgaste avanza de 0 a 100% en 120 días. El modelo avisa cuando al menos 18 de las últimas 24 ventanas (~1 día) indican la falla. La *alarma clásica* salta cuando la temperatura media de una hora llega a 8 °C.

| | Aviso del modelo | Alarma clásica (≥ 8 °C) | Anticipación |
|---|---|---|---|
| **Burlete** | día 40 (desgaste ~33%), 30 de 30 cámaras | día 74, solo 18 de 30 cámaras | **mediana 37 días** (mínimo 3) |
| **Compresor** | día 38 (desgaste ~32%), 30 de 30 cámaras | día 95, solo 22 de 30 cámaras | **mediana 58 días** (mínimo 24) |
| **Sin desgaste** | 0 falsas alarmas en 3.600 días-cámara | 0 | |

En las cámaras donde la alarma clásica nunca saltó, el equipo igual estaba gastado: compensaba trabajando más horas, lo que significa más energía y más desgaste. Solo el modelo lo detectó.

> **Cuidado con leer "33%" como algo físico.** El modelo avisa cerca de 1/3 de desgaste porque en el entrenamiento etiqueté como falla los casos con desgaste de 35% o más. Con datos reales, **el punto de aviso lo decide cómo etiquetes**: por ejemplo, "las 4 semanas antes de cada cambio de burlete".

**En el chip:** los rasgos y los logits coinciden **bit a bit** con Python (prueba `test_frio`).

| Paso (una vez por hora) | SCK lento | SCK rápido |
|---|---:|---:|
| 16 rasgos | 41.700 ciclos | 26.600 ciclos |
| Red neuronal (`dot4`) | 7.800 ciclos | 4.800 ciclos |
| **Total a 20 MHz** | **2,5 ms** | **1,6 ms** |

Es menos de una millonésima del tiempo: el procesador pasa la hora durmiendo.

## Los 16 rasgos

Se calculan con enteros, de la misma forma en `ml/train_frio.py` (`rasgos()`) y en `sw/frio.s` (`features`):

| # | Rasgo | # | Rasgo |
|---|---|---|---|
| 0 | minutos con el compresor encendido | 8 | vibración media encendido |
| 1 | arranques del compresor | 9 | vibración máxima |
| 2 | T media − consigna | 10 | aspereza de la vibración (cambio minuto a minuto) |
| 3 | T máxima − mínima | 11 | aperturas de puerta (T sube ≥ 0,8 °C en 1 minuto) |
| 4 | velocidad de subida de T con el compresor apagado | 12 | encendido continuo más largo |
| 5 | velocidad de bajada de T con el compresor encendido | 13 | tendencia de T en la hora |
| 6 | HR media | 14 | T mínima − consigna |
| 7 | HR máxima − mínima | 15 | actividad de la HR |

Las constantes (consigna 3,0 °C, umbral de compresor encendido 20 mg, etc.) están al principio de `ml/train_frio.py`. Para cada cámara, ajusta la **consigna** ahí y vuelve a generar el modelo.

## Cómo pasar a datos reales (lo importante)

1. **Instalar:**
   - El SHT31 va dentro de la cámara, en el retorno de aire al evaporador. No lo pongas junto a la puerta ni en la descarga del evaporador.
   - El ADXL345 va firme sobre la carcasa del compresor (tornillo o imán).
2. **Registrar** un mes o más, una fila por minuto. Hay que adaptar el firmware de sensores (`sw/sensores_hw.s`):
   - Hoy reporta T/HR cada `PERIODO_MS` (pon `PERIODO_MS=60000` con `sw/config.py`).
   - Pero mide la vibración **solo cuando el ADXL345 detecta actividad**. Para el registro hay que llamar a `vib_measure` también cada minuto, junto con T/HR. Es el mismo cambio que necesita el lazo de la sección de limitaciones.

   Guarda la salida de la UART y conviértela a CSV:
   ```
   T_C,HR_pct,vib_mg,clase
   3.2,86.5,62,normal
   ```
3. **Etiquetar** con la bitácora de mantención. Por ejemplo, las semanas antes de un cambio de burlete son `burlete`, las semanas después son `normal`, y las semanas antes de una mantención del compresor son `compresor`.
4. **Reentrenar:**
   ```bash
   make modelo-frio CSV=datos.csv     # escribe sw/frio_model.s
   make sw/frio_full.hex
   ```
   El chip no cambia: solo cambian los pesos (380 bytes).

Con pocos ejemplos de falla, que es lo normal al principio, conviene usar la línea `rasgos=` del firmware para revisar a mano qué cambia antes de cada mantención.

## Limitaciones (honestas)

- **El simulador es simple.** Tiene una sola masa térmica y no incluye **ciclos de deshielo** (el compresor se apaga y la temperatura sube a propósito), ventiladores ni la carga de mercadería caliente. Los deshielos, en especial, se parecen a una falla de burlete. Los datos reales deben incluirlos, y quizás convenga marcar esas horas para que no cuenten.
- **Todavía no está integrado en el lazo de sensores.** `sw/frio.s` calcula los rasgos y la clase a partir de ventanas guardadas en memoria: está verificado con datos simulados. Falta el lazo que lee los sensores cada minuto, llena la ventana y clasifica cada hora. Ese lazo necesita la **PSRAM** del QSPI Pmod, porque la ventana (384 B) no cabe en los 64 B de RAM interna.
- **Chillers de agua:** el mismo método sirve usando la temperatura del agua de salida en vez de la del aire, sin humedad. Pero hay que reentrenarlo con esos datos: este modelo es para cámaras.
- **No probado en silicio ni en una cámara real.**
