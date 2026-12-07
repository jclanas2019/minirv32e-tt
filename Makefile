# =============================================================================
# Makefile — mini-rv32e v5
#   make hex     ensambla sw/*.s (RV32E)
#   make fast    simulación rápida en Verilog (con detector de contención)
#   make test    pruebas cocotb con el MISMO emulador que corre en la placa
#                (incluye el nodo de sensores con modelos de SHT31 y ADXL345)
#   make bench   lazo PID y TinyML: v1 contra la v5 en sus configuraciones de memoria
#   make model   reentrena la red TinyML (numpy) y regenera sw/tinyml_model.s
#   make modelo-frio [CSV=datos.csv]  reentrena el modelo de cámaras de frío
#   make lint    Verilator -Wall
#   make area    área con celdas SKY130 (make area LIB=ruta/sky130_fd_sc_hd__tt_025C_1v80.lib)
# =============================================================================
PYTHON ?= python3
SRCS   := project.v minirv5_core.v qspi_mem.v icache.v periph.v i2c_master.v scratchpad.v sbuf.v uart_tx.v uart_rx.v \
          alu.v decoder.v imm_gen.v branch_unit.v lsu.v regfile.v
PROGS  := sw/test_e.hex sw/test_v2.hex sw/iot_nodo.hex sw/pid_e.hex \
          sw/sensores.hex sw/sensores_20mhz.hex sw/sensores_hw.hex sw/sensores_hw_20mhz.hex sw/sensores_hw_ext.hex sw/test_v4.hex sw/tinyml_full.hex sw/frio_full.hex

.PHONY: hex fast test bench lint area clean

hex: $(PROGS)

sw/%.hex: sw/%.s sw/asm.py
	$(PYTHON) sw/asm.py $< -o $@ --rv32e

# Variante del nodo de sensores para el chip a 20 MHz con memoria QSPI real:
# tiempos reales, UART a 115200 baud, I2C a ~180 kHz y funcionamiento continuo.
sw/sensores_20mhz.s: sw/sensores.s sw/config.py
	$(PYTHON) sw/config.py $< $@ CLK_KHZ=20000 UART_CFG=174 I2C_DLY=10 REPORTES=0

# TinyML: programa + modelo generado por ml/train_tinyml.py
sw/tinyml_full.s: sw/tinyml.s sw/nn_lib.s sw/tinyml_model.s
	cat $^ > $@

# Mantenimiento predictivo de cámaras de frío: programa + biblioteca + modelo
sw/frio_full.s: sw/frio.s sw/nn_lib.s sw/frio_model.s
	cat $^ > $@

# Reentrenar el modelo de cámaras de frío (datos simulados, o CSV=datos.csv reales)
.PHONY: modelo-frio
modelo-frio:
	$(PYTHON) ml/train_frio.py $(if $(CSV),--csv $(CSV))

# Reentrenar el modelo (regenera sw/tinyml_model.s y ml/tinyml_ref.json)
.PHONY: model
model:
	$(PYTHON) ml/train_tinyml.py

# Misma firmware con la pila en memoria EXTERNA (como en la v3), para comparar
sw/sensores_hw_ext.s: sw/sensores_hw.s sw/config.py
	$(PYTHON) sw/config.py $< $@ STACK_TOP=0x3ff0

sw/sensores_hw_20mhz.s: sw/sensores_hw.s sw/config.py sw/fastvariant.py
	$(PYTHON) sw/config.py $< $@.tmp CLK_KHZ=20000 UART_CFG=174 I2C_DIV_CFG=25 REPORTES=0
	$(PYTHON) sw/fastvariant.py $@.tmp $@ 0x6F      # v5: SCK rápido con memoria real
	rm -f $@.tmp

fast: hex
	$(MAKE) -C test fast

test: hex
	$(MAKE) -C test

bench: hex
	$(PYTHON) bench.py

lint:
	cd src && verilator --lint-only -Wall -Wno-DECLFILENAME -I. $(SRCS) --top-module tt_um_jclanas2019_minirv32e_v5
	@echo "Lint OK"

area:
	@test -n "$(LIB)" || (echo "uso: make area LIB=sky130_fd_sc_hd__tt_025C_1v80.lib"; exit 1)
	cd src && yosys -q -p "read_verilog -I. $(SRCS); synth -top tt_um_jclanas2019_minirv32e_v5 -flatten; \
	    dfflibmap -liberty $(LIB); abc -liberty $(LIB); opt_clean; tee -o ../area.txt stat -liberty $(LIB)"
	@grep -E "Number of cells|Chip area" area.txt

clean:
	rm -rf test/sim_build test/results.xml test/*.vcd test/*.vvp test/__pycache__ \
	       test/pid_*.s test/pid_*.hex test/fastsck micropython/__pycache__ area.txt
