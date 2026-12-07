# Makefile de cocotb (misma estructura que la plantilla de Tiny Tapeout)
#   make                 pruebas RTL con cocotb (usa micropython/minirv_emu.py)
#   make fast            simulación rápida en Verilog puro (tb_fast.v)
#   make GATES=yes       pruebas sobre la netlist (la genera GitHub Actions)

SIM ?= icarus
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(CURDIR)/../src
PROJECT_SOURCES = project.v minirv5_core.v qspi_mem.v icache.v periph.v i2c_master.v scratchpad.v sbuf.v uart_tx.v uart_rx.v \
                  alu.v decoder.v imm_gen.v branch_unit.v lsu.v regfile.v

ifneq ($(GATES),yes)
SIM_BUILD = sim_build/rtl
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
else
SIM_BUILD = sim_build/gl
COMPILE_ARGS += -DGL_TEST -DFUNCTIONAL -DUSE_POWER_PINS -DSIM -DUNIT_DELAY=\#1
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/primitives.v
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/sky130_fd_sc_hd.v
VERILOG_SOURCES += $(CURDIR)/gate_level_netlist.v
endif

COMPILE_ARGS += -I$(SRC_DIR)
VERILOG_SOURCES += $(CURDIR)/tb.v
TOPLEVEL = tb
COCOTB_TOPLEVEL = tb
MODULE = test
COCOTB_TEST_MODULES = test

include $(shell cocotb-config --makefiles)/Makefile.sim

.PHONY: fast
FASTCFG ?= 0x6F
fast:
	iverilog -g2012 -Wno-timescale -I$(SRC_DIR) -o fast.vvp \
	    $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES)) qspi_ram_model.v tb_fast.v
	@echo "=== SCK lento (por defecto) ==="
	vvp -n fast.vvp +hex=../sw/test_e.hex
	vvp -n fast.vvp +hex=../sw/test_v2.hex
	vvp -n fast.vvp +hex=../sw/test_v4.hex
	vvp -n fast.vvp +hex=../sw/tinyml_full.hex
	vvp -n fast.vvp +hex=../sw/frio_full.hex
	vvp -n fast.vvp +hex=../sw/iot_nodo.hex +ui=42 +rx_at=40000 +rx_byte=101 +edge_at=999999999
	@echo "=== SCK rápido (QSPI_CFG = $(FASTCFG)): solo con memoria real o este modelo ==="
	@mkdir -p fastsck
	@for p in test_e test_v2 test_v4 tinyml_full frio_full; do \
	    python3 ../sw/fastvariant.py ../sw/$$p.s fastsck/$$p.s $(FASTCFG) && \
	    python3 ../sw/asm.py fastsck/$$p.s -o fastsck/$$p.hex --rv32e 2>/dev/null && \
	    vvp -n fast.vvp +hex=fastsck/$$p.hex; done
