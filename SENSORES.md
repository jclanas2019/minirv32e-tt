# Nodo de monitoreo: temperatura, humedad y vibración

Firmware para el chip mini-rv32e v5. Hay dos versiones con el **mismo circuito** y la misma salida:

| Firmware | I2C | Cuándo usarlo |
|---|---|---|
| **`sw/sensores_hw.s`** | **de hardware**: el procesador duerme durante cada transacción; la pila va en la RAM interna | **Recomendado** (4,7 a 12,3 veces menos CPU) |
| `sw/sensores.s` | por software (*bit-banging*) | Para comparar |

Pensado para **monitorear el estado de máquinas** (bombas, motores, ventiladores, correas transportadoras):

- **Cada 2 s** mide temperatura y humedad (SHT31) y las reporta por UART.
- **Si la máquina vibra**, el acelerómetro (ADXL345) despierta al chip por interrupción. El chip toma 16 muestras de X/Y/Z, calcula la intensidad de la vibración (RMS, en mili-g) y, si pasa el umbral, **enciende la alarma**.
- **Entre medición y medición, duerme** (`wfi`).

```
nodo T/HR/vibracion mini-rv32e
ADXL345 id=229 (esperado 229)
T=23.49 C  HR=54.99 %
vibracion: rms=167 mg  eventos=1  ** ALARMA **
T=23.49 C  HR=54.99 %
```

*(Salida real de la simulación, con modelos de los dos sensores.)*

---

## 1. Componentes

| # | Componente | Para qué | Notas |
|---|---|---|---|
| 1 | Placa de demostración de Tiny Tapeout con tu chip | — | |
| 1 | Módulo **SHT31** (p. ej. GY-SHT31-D) | Temperatura ±0,3 °C, humedad ±2 % | I2C, 3,3 V, dirección 0x44 (pin ADDR a GND) |
| 1 | Módulo **ADXL345** (p. ej. GY-291) | Acelerómetro de 3 ejes, ±2 g | I2C, 3,3 V, dirección 0x53 (SDO a GND, **CS a 3,3 V**) |
| 1 | MOSFET N de nivel lógico: **2N7000** o **BSS138** | Hace que SDA sea de colector abierto (ver §3) | |
| 1 | Resistencia 4,7 kΩ | Pull-up de SDA a 3,3 V | Si los módulos ya traen pull-up, igual sirve |
| 2 | Resistencias 1 kΩ | Gate del MOSFET y protección de `ui_in[1]` | |
| 2 | Resistencias 330 Ω + 2 LEDs | Alarma y brillo proporcional a la vibración | |
| — | Protoboard y cables Dupont | | |
| — | *(Opcional)* Adaptador USB-UART de 3,3 V (CP2102 o similar) | Leer los reportes con el chip a 20 MHz | |

Todos son módulos comunes y baratos, fáciles de conseguir en tiendas de electrónica en Chile o por AliExpress.

## 2. Conexiones

```
            Placa Tiny Tapeout                          Sensores (bus I2C a 3,3 V)
          ┌────────────────────┐
          │ uo_out[4]  (SCL) ──┼──────────────┬──────────────── SCL  SHT31
          │                    │              └──────────────── SCL  ADXL345
          │                    │
          │                    │        3,3V
          │                    │         │
          │                    │       [4,7k]
          │                    │         │
          │                    │  SDA ───┼──────┬───────────── SDA  SHT31
          │                    │         │      └───────────── SDA  ADXL345
          │ ui_in[1]  (lee) ───┼──[1k]───┤
          │                    │         │ D
          │ uo_out[5] (tira) ──┼──[1k]── G  2N7000 / BSS138
          │                    │           S
          │                    │           │
          │                    │          GND
          │                    │
          │ ui_in[0]  (INT) ───┼──────────────────────────── INT1 ADXL345
          │                    │
          │ uo_out[6] ─────────┼──[330]──▶|── GND    LED de ALARMA
          │ uo_out[7] ─────────┼──[330]──▶|── GND    LED: brillo ∝ vibración (PWM)
          │ uo_out[0]  (TX) ───┼──── (opcional) RX del adaptador USB-UART
          │ 3,3V / GND ────────┼──── VCC / GND de ambos módulos
          └────────────────────┘
   ADXL345: CS → 3,3 V (modo I2C), SDO → GND (dirección 0x53)
   SHT31:   ADDR → GND (dirección 0x44)
```

**Antes de conectar:**

- Deja **en OFF los interruptores DIP** de `ui_in[0]` y `ui_in[1]` de la placa, y revisa en el esquemático de la placa que no fuercen esas entradas.
- **No conectes nada al Pmod bidireccional (`uio`):** ahí el RP2 emula la memoria del chip.
- Todo funciona a **3,3 V**. Nunca uses 5 V, y confirma el voltaje de E/S del shuttle de tu chip.

## 3. ¿Por qué un MOSFET en SDA?

*(Vale igual para el I2C de hardware de la v3: usa los mismos pines.)*

En I2C, la línea SDA la manejan **todos**: el chip para enviar y los sensores para responder (ACK y datos). Por eso nadie la lleva a 1: solo se puede **tirar a 0**, y una resistencia pull-up la sube cuando nadie tira. Se le llama **colector abierto**.

Las salidas de tu chip son *push-pull*: siempre manejan 0 o 1. Si el chip pusiera un 1 en SDA mientras el sensor tira a 0, se produciría un cortocircuito. El MOSFET lo convierte en colector abierto:

- `uo_out[5] = 1` → el MOSFET conduce → SDA baja a 0
- `uo_out[5] = 0` → el MOSFET se abre → SDA queda libre (1 por el pull-up, o lo que maneje el sensor)
- `ui_in[1]` lee lo que realmente hay en la línea

SCL se maneja directamente (*push-pull*): ninguno de los dos sensores estira el reloj con los comandos que usa el firmware.

En este chip el truco no hace falta si usas `sw/sensores_hw.s`: el periférico I2C de hardware maneja SDA.

## 4. Probarlo en simulación

```bash
make test          # incluye test_sensores (~30 s)
```

La prueba usa **modelos de los dos sensores** (`test/sensor_models.py`): un esclavo I2C completo (START, START repetido, ACK/NACK, STOP), el SHT31 con su CRC-8 real y el ADXL345 con registros, ID e interrupción de actividad. Verifica que:

- el chip imprima **exactamente** los valores que calcula `reference_th` y `reference_vib_mg`, que repiten la aritmética entera del firmware;
- ningún sensor responda NACK;
- la alarma (`uo_out[6]`) quede encendida si el RMS supera el umbral;
- el emulador nunca choque con el chip en el bus de memoria.

## 5. En la placa

1. Arma el circuito de la sección 2.
2. Copia los archivos y ejecuta:

   ```bash
   mpremote cp micropython/minirv_emu.py micropython/minirv_run.py sw/sensores_hw.hex :
   ```

   ```python
   >>> import minirv_run
   >>> minirv_run.run("sensores_hw.hex", sensores=True)
   ```

3. Golpea suavemente la protoboard o pon el ADXL345 sobre algo que vibre (un ventilador, un celular vibrando). Debería aparecer la línea de `vibracion`.

Con `sensores=True`, el RP2 deja de manejar las entradas `ui_in`, para que las manejen los sensores. El I2C funciona aunque el chip vaya lentísimo, porque en I2C el reloj lo pone el chip y los sensores simplemente esperan.

**Tiempo:** el programa completo son unos 470.000 ciclos. A la velocidad del modo paso a paso (miles de ciclos por segundo), cuenta con **algunos minutos**. Es lento, pero suficiente para comprobar que el chip, el I2C y los sensores funcionan.

## 6. Cuánto cuesta cada operación

El firmware mide cada operación con los contadores del chip (`CYCLES` y `SLEEP_CYCLES`) e imprime una línea `[medicion: activo=... de ... ciclos]`. Resultados en simulación:

| Operación | Software (`sensores.s`) | Hardware (`sensores_hw.s`) |
|---|---:|---:|
| Leer T/HR (SHT31 + CRC) | 22.817 ciclos activos | **4.863** (4,7× menos) |
| Medir vibración (16 muestras × 3 ejes) | 330.034 | **26.918** (12,3× menos) |

A 20 MHz, leer T/HR mantiene al procesador activo **0,24 ms** con I2C de hardware (1,14 ms por software). Con la pila en la RAM interna, este firmware no escribe nunca en la memoria externa: a 20 MHz basta una **flash** con el programa, sin PSRAM. Con un reporte cada 2 s, el chip duerme más del **99,98% del tiempo**. Eso es lo que permite que un nodo funcione meses con batería.

## 7. Ajustes

| Constante en `sensores.s` | Qué cambia |
|---|---|
| `PERIODO_MS` | Cada cuánto reporta T/HR |
| `ALARMA_MG` | Umbral de alarma de vibración (mg RMS) |
| `VIB_N` / `VIB_SHIFT` | Muestras por medición (potencia de 2) |
| ADXL345 registro `0x24` en `adxl_init` | Sensibilidad del "despertador" (×62,5 mg) |
| `REPORTES` | 0 = funcionar para siempre |

`make` genera dos variantes de cada firmware:

- **`sensores_hw.hex`** / **`sensores.hex`:** para la placa en modo paso a paso (`CLK_KHZ=20`).
- **`sensores_hw_20mhz.hex`** / **`sensores_20mhz.hex`:** para el chip a 20 MHz con memoria QSPI real. Tienen tiempos reales, UART a 115.200 baud, I2C a 200 kHz (hardware) o ~180 kHz (software) y funcionan para siempre.

## 8. Limitaciones honestas

- **Con I2C de hardware**, el búfer es de 8 bytes. Para leer el FIFO del ADXL345 de una vez haría falta uno mayor (ver `README.md`).

- **Frecuencia de vibración:** a 100 muestras por segundo se detectan vibraciones de hasta ~50 Hz. Alcanza para desbalance y desalineación de motores lentos, pero no para fallas de rodamientos, que están en los kHz. Con I2C por software, el máximo práctico ronda las 1.000 muestras por segundo a 20 MHz.
- **La versión de 20 MHz necesita memoria QSPI real** con el programa cargado. Falta un script que, con el chip en reset, programe la flash o la PSRAM del QSPI Pmod.
- **Montaje:** para medir vibración de verdad, el ADXL345 debe ir **firmemente** atornillado o pegado a la máquina. Sobre la protoboard medirás sobre todo los golpes a la mesa.
- **No probado con sensores reales:** está verificado contra modelos que siguen las hojas de datos, no contra el hardware.
