# FLUID FPGA Build System
# Target: Tang Primer 20K (Gowin GW2A-LV18PG256C8/I7)
# Toolchain: Gowin IDE Education Edition (gw_sh)

# Default demo
DEMO ?= blink

BITSTREAM = build/project.fs

.PHONY: all build flash flash-persistent detect clean help blink demo-add

all: build

# Build blink demo (toolchain validation)
blink:
	@$(MAKE) build DEMO=blink

# Build FLUID add.json demo
demo-add:
	@$(MAKE) build DEMO=add

# Build using Gowin IDE
build:
	@chmod +x scripts/gowin_build.sh
	@scripts/gowin_build.sh $(DEMO)

# Flash to SRAM (volatile - for testing)
flash: $(BITSTREAM)
	openFPGALoader -b tangprimer20k $(BITSTREAM)

# Flash to NOR Flash (persistent)
flash-persistent: $(BITSTREAM)
	openFPGALoader -b tangprimer20k -f $(BITSTREAM)

# Detect connected FPGA
detect:
	openFPGALoader --detect

# Read UART output (for add demo validation)
uart-read:
	@echo "Reading 32 bytes from UART (Ctrl+C to stop)..."
	head -c 32 /dev/ttyUSB1 | xxd

# Clean build artifacts
clean:
	rm -rf scripts/impl build

help:
	@echo "FLUID FPGA Build System"
	@echo ""
	@echo "Demos:"
	@echo "  make blink         - Build LED blink demo (toolchain validation)"
	@echo "  make demo-add      - Build FLUID add.json demo (2 + 3 = 5)"
	@echo ""
	@echo "Targets:"
	@echo "  make build         - Build current demo (default: blink)"
	@echo "  make flash         - Program FPGA (SRAM, volatile)"
	@echo "  make flash-persistent - Program FPGA (NOR Flash, persistent)"
	@echo "  make detect        - Detect connected FPGA"
	@echo "  make uart-read     - Read UART output (for add demo)"
	@echo "  make clean         - Remove build artifacts"
	@echo ""
	@echo "Requirements:"
	@echo "  - Gowin IDE Education Edition (~/.gowin/IDE/)"
	@echo "  - openFPGALoader"
	@echo ""
	@echo "See README.md for setup instructions."
