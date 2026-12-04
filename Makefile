# WraithOS build wrapper — always passes BR2_EXTERNAL= so defconfigs with
# $(BR2_EXTERNAL_WRAITHOS_PATH) resolve correctly on any host.
BUILDROOT ?= $(HOME)/buildroot-2024.02.9
EXT_X86   ?= $(HOME)/wraithos-br2-ext
EXT_ARM   ?= $(HOME)/wraithos-aarch64-br2-ext
OUT_X86   ?= output
OUT_ARM   ?= output-arm-m31
NPROC     ?= $(shell nproc)

.PHONY: defconfig-x86 defconfig-arm build-x86 build-arm clean-x86 clean-arm help

help:
	@echo "Usage:"
	@echo "  make defconfig-x86    # regen .config from defconfig (x86)"
	@echo "  make defconfig-arm    # regen .config from defconfig (ARM)"
	@echo "  make build-x86        # rebuild x86 image"
	@echo "  make build-arm        # rebuild ARM image"
	@echo "  make clean-x86        # rm x86 target/images, force full rebuild next"
	@echo "  make clean-arm        # rm ARM target/images"
	@echo ""
	@echo "Override: BUILDROOT= EXT_X86= EXT_ARM= OUT_X86= OUT_ARM= NPROC="

defconfig-x86:
	cp deploy/wraithos/wraithos_x86_64_defconfig $(BUILDROOT)/configs/
	$(MAKE) -C $(BUILDROOT) O=$(OUT_X86) BR2_EXTERNAL=$(EXT_X86) \
	    defconfig BR2_DEFCONFIG=$(BUILDROOT)/configs/wraithos_x86_64_defconfig

defconfig-arm:
	cp deploy/wraithos/wraithos_aarch64_defconfig $(BUILDROOT)/configs/
	$(MAKE) -C $(BUILDROOT) O=$(OUT_ARM) BR2_EXTERNAL=$(EXT_ARM) \
	    defconfig BR2_DEFCONFIG=$(BUILDROOT)/configs/wraithos_aarch64_defconfig

build-x86:
	$(MAKE) -C $(BUILDROOT) O=$(OUT_X86) BR2_EXTERNAL=$(EXT_X86) -j$(NPROC)

build-arm:
	$(MAKE) -C $(BUILDROOT) O=$(OUT_ARM) BR2_EXTERNAL=$(EXT_ARM) -j$(NPROC)

clean-x86:
	rm -f $(BUILDROOT)/$(OUT_X86)/images/rootfs.squashfs \
	      $(BUILDROOT)/$(OUT_X86)/images/rootfs-verity.squashfs \
	      $(BUILDROOT)/$(OUT_X86)/images/wraithos.img \
	      $(BUILDROOT)/$(OUT_X86)/images/.stamp_*

clean-arm:
	rm -f $(BUILDROOT)/$(OUT_ARM)/images/rootfs.squashfs \
	      $(BUILDROOT)/$(OUT_ARM)/images/rootfs-verity.squashfs \
	      $(BUILDROOT)/$(OUT_ARM)/images/wraithos-arm.img \
	      $(BUILDROOT)/$(OUT_ARM)/images/.stamp_*
