<!---
Este archivo se usa para generar la hoja de datos de Tiny Tapeout.
-->

## How it works

mini-rv32e v5 is a small RISC-V microcontroller (RV32E, multi-cycle) designed for low-power IoT sensor nodes. It is also a learning project. It has a transaction-based I2C master, so the CPU writes one command and sleeps while the hardware does the whole transfer. It also has 64 bytes of single-cycle internal RAM for the stack, which lets the sensor firmware run from a read-only flash alone. v5 adds three things for TinyML: an optional SCK equal to the system clock (twice as fast), a one-line data read buffer for streaming weights, and a custom `dot4` instruction (4 signed int8 multiply-accumulates) that runs an int8 vibration classifier 8 times faster.

- **Memory:** instructions and data live in external memory over QSPI (`0xEB` read with 6 dummy cycles, `0x38` write) or plain SPI (`0x03`/`0x02`). A 128-byte direct-mapped instruction cache (8 lines × 16 bytes) runs tight loops without touching the bus. `FENCE` flushes it.
- **Interrupts:** machine-mode CSRs `mstatus`, `mie`, `mtvec`, `mepc`, `mcause` and `mip`, plus `mret` and `wfi`. The sources are a 32-bit timer (`mtime`/`mtimecmp`) and an external interrupt (UART RX byte, or a rising edge on `ui_in[0]`).
- **Low power:** `wfi` stops the core and the memory bus (SCK idle) until an enabled interrupt arrives. `SLEEP_CYCLES` counts sleeping cycles, so software can measure its own duty cycle. `uo_out[3]` is high while sleeping.
- **Peripherals:** UART TX/RX (8N1, programmable divider), 2 PWM channels, 4 GPIO outputs, 7 GPIO inputs, cycle counter.
- **I2C master:** one write to `I2C_CMD` runs the whole transaction: START, address+W, `wlen` bytes from an 8-byte buffer, repeated START, address+R, `rlen` bytes into the buffer, then STOP. NACK aborts the transfer and is reported. SCL is on `uo_out[4]`. For SDA, `uo_out[5]` drives an external N-MOSFET (open drain) and `ui_in[1]` reads the line. Completion raises an interrupt, so `wfi` sleeps through the transfer.
- **TinyML:** `dot4 rd, rs1, rs2` (custom-0, funct3 = 1) computes `rd += Σ int8(rs1[i])·int8(rs2[i])` over 4 bytes in 4 cycles. `sw/tinyml_full.s` runs a 16-16-3 int8 network. The results match the Python reference bit for bit.
- **Instructions:** `mul` and a custom `mac rd, rs1, rs2` (`rd += rs1*rs2`, opcode custom-0), both computed with a sequential multiplier.

| Address | Register |
|---|---|
| `0x0000000-0x0FFFFFF` | CS0 memory (program) |
| `0x20000000-0x2000003F` | Internal RAM, 64 bytes, single cycle, executable (aliases above `0x3F`) |
| `0x1000000-0x1FFFFFF` | CS1 memory (RAM A) |
| `0x10000000` | UART_DATA (W: send, R: received byte) |
| `0x10000004` | UART_STATUS (tx_busy, rx_valid, rx_overrun) |
| `0x10000008` | UART_DIV (cycles per bit, reset 4) |
| `0x1000000C` | GPIO_OUT (4 bits, `uo_out[7:4]`) |
| `0x10000010` | GPIO_IN (`ui_in`) |
| `0x10000014` | CYCLES |
| `0x10000018` | SLEEP_CYCLES |
| `0x1000001C` | IRQ_EN (bit0 UART RX, bit1 `ui_in[0]` edge, bit2 I2C done) |
| `0x10000020` | IRQ_PENDING (write 1 to bit1 to clear the edge flag) |
| `0x10000024` | MTIME |
| `0x10000028` | MTIMECMP (timer IRQ when `MTIME - MTIMECMP >= 0`, signed) |
| `0x1000002C` | PWM_CTRL (bit0 ch0 on `uo_out[7]`, bit1 ch1 on `uo_out[6]`) |
| `0x10000030` | PWM_PERIOD |
| `0x10000034` | PWM_DUTY0 |
| `0x10000038` | PWM_DUTY1 |
| `0x1000003C` | QSPI_CFG (bit0 QSPI, bit1 cache, bit2 fast SCK = clk, bit3 data buffer, bits 7:4 dummy cycles; reset `0x6B`) |
| `0x10000040` | I2C_CMD (W: start; `[6:0]` address, `[11:8]` write count, `[15:12]` read count) |
| `0x10000044` | I2C_STATUS (bit0 busy, bit1 done, bit2 NACK; write 1 to bit1 to clear done) |
| `0x10000048` | I2C_CFG (`[15:0]` clocks per quarter bit; 25 = 200 kHz at 20 MHz; bit31 enable) |
| `0x1000004C` | I2C_BUF0 (buffer bytes 0..3) |
| `0x10000050` | I2C_BUF1 (buffer bytes 4..7) |

## How to test

With no extra hardware, the RP2 on the demo board clocks the chip cycle by cycle, emulates the QSPI memory, and talks to the UART in both directions. Copy `micropython/minirv_emu.py`, `micropython/minirv_run.py` and the `sw/*.hex` files to the board, then run:

```python
import minirv_run
minirv_run.run("iot_nodo.hex", inputs=42, events=[(40000, "send:e")])
```

The sensor-node demo samples `ui_in[6:0]` every 10000 cycles, sleeps in between, reports averages over UART, and answers `e` with its active/sleep statistics. `test_v2.hex` runs the self-checking test suite. `test_v4.hex` tests the internal RAM. `tinyml_full.hex` runs the int8 vibration classifier with and without `dot4`. `frio_full.hex` runs a predictive-maintenance model for cold rooms (worn door gasket or compressor) from temperature, humidity and compressor vibration. Fast SCK cannot be emulated cycle by cycle, so the RP2 mode always uses the default slow SCK. `sensores_hw.hex` is a temperature, humidity and vibration node: an SHT31 and an ADXL345 on I2C, with the ADXL345 INT1 on `ui_in[0]` (see `SENSORES.md`). Run it with `minirv_run.run("sensores_hw.hex", sensores=True)`.

## External hardware

None for RP2-emulated mode. For the sensor node: an SHT31 and an ADXL345 module, a 2N7000/BSS138 N-MOSFET, and a 4.7 kΩ pull-up on SDA. Optional: QSPI Pmod (PSRAM/flash), a 3.3 V USB-UART adapter on `uo_out[0]`/`ui_in[7]`, and LEDs or a motor driver on the PWM outputs.
