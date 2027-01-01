ifneq ($(wildcard /home/tduck/theos/makefiles/common.mk),)
ifneq ($(wildcard /home/tduck/theos/makefiles/common.mk),)
export THEOS ?= /home/tduck/theos
else
export THEOS ?= /home/minhduc/theos
endif
else
export THEOS ?= /home/minhduc/theos
endif

ARCHS ?= arm64
ifneq ($(wildcard $(THEOS)/sdks/iPhoneOS18.6.sdk),)
TARGET ?= iphone:clang:18.6:15.0
else
TARGET ?= iphone:clang:16.5:15.0
endif
DEBUG = 0
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

BRAND ?= mindze
ifeq ($(BRAND),vanhdz)
APPLICATION_NAME := MINDOXVanhDz
DISPLAY_NAME := MINDO X VanhDz
IPA_NAME ?= MINDO_X_VanhDz.ipa
BRAND_DEFINE := -DMD_BRAND_VANHDZ=1
else
APPLICATION_NAME := Mindze
DISPLAY_NAME := Mindze
IPA_NAME ?= Mindze.ipa
BRAND_DEFINE := -DMD_BRAND_VANHDZ=0
endif
$(APPLICATION_NAME)_USE_MODULES := 0

# --- app UI sources ---
$(APPLICATION_NAME)_FILES += $(wildcard app/main.m)
$(APPLICATION_NAME)_FILES += $(wildcard app/sources/*.mm app/sources/*.m app/sources/*.c)
$(APPLICATION_NAME)_FILES += $(wildcard app/sources/roothide/*.mm app/sources/roothide/*.m)
$(APPLICATION_NAME)_FILES += $(wildcard app/sources/KIF/*.mm app/sources/KIF/*.m)

$(APPLICATION_NAME)_FILES += $(wildcard app/oxorany/*.cpp)

# --- KeepAlive ---
$(APPLICATION_NAME)_FILES += app/KeepAlive.m

# --- ESP stack (vẽ overlay + menu in-app) ---
$(APPLICATION_NAME)_FILES += $(wildcard esp/esp/*.mm esp/esp/*.cpp)
$(APPLICATION_NAME)_FILES += $(wildcard esp/esp/espdraw/*)
$(APPLICATION_NAME)_FILES += esp/DSMemory.mm

# --- HUD overlay process (SpringBoard-hosted) ---
$(APPLICATION_NAME)_FILES += $(wildcard esp/hud/*.mm esp/hud/*.m)
$(APPLICATION_NAME)_FILES += app/KernelBoot.mm app/BootLogPopup.m

# --- kernel exploit ---
$(APPLICATION_NAME)_FILES += kexploit/kexploit_opa334.m kexploit/terminus_bridge.m kexploit/krw.m kexploit/kutils.m kexploit/offsets.m kexploit/vnode.m
$(APPLICATION_NAME)_FILES += $(wildcard kexploit/terminus/krw/*.m kexploit/terminus/kaslr/*.c)
$(APPLICATION_NAME)_FILES += $(wildcard kexploit/terminus/libgrabkernel2/src/*.m kexploit/terminus/partial/src/*.m)
$(APPLICATION_NAME)_FILES += remote/RemoteCall.m remote/Thread.m remote/VM.m remote/PAC.m remote/MigFilterBypassThread.m remote/Exception.m remote/remote_objc.m remote/SpringBoardOverlay.m remote/SpringBoardMenu.m
$(APPLICATION_NAME)_FILES += platformize.m
$(APPLICATION_NAME)_FILES += utils/file.c utils/hexdump.c utils/process.c
$(APPLICATION_NAME)_FILES += kpf/patchfinder.m
$(APPLICATION_NAME)_FILES += XPF/src/xpf.c XPF/src/common.c XPF/src/decompress.c XPF/src/bad_recovery.c XPF/src/non_ppl.c XPF/src/ppl.c
$(APPLICATION_NAME)_FILES += XPF/external/ChOma/src/arm64.c XPF/external/ChOma/src/Base64.c XPF/external/ChOma/src/BufferedStream.c XPF/external/ChOma/src/CodeDirectory.c XPF/external/ChOma/src/CSBlob.c XPF/external/ChOma/src/DER.c XPF/external/ChOma/src/DyldSharedCache.c XPF/external/ChOma/src/Entitlements.c XPF/external/ChOma/src/Fat.c XPF/external/ChOma/src/FileStream.c XPF/external/ChOma/src/Host.c XPF/external/ChOma/src/MachO.c XPF/external/ChOma/src/MachOLoadCommand.c XPF/external/ChOma/src/MemoryStream.c XPF/external/ChOma/src/PatchFinder.c XPF/external/ChOma/src/PatchFinder_arm64.c XPF/external/ChOma/src/Util.c

# --- Flags ---
$(APPLICATION_NAME)_CFLAGS += -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-unused-variable -Wno-unused-value -Wno-module-import-in-extern-c -Wno-unknown-warning-option -Wno-unguarded-availability-new -Wno-return-type -Wno-macro-redefined -Wno-incompatible-pointer-types-discards-qualifiers -Wno-incompatible-pointer-types -Wno-format -Wno-unused-but-set-variable -Wno-delete-incomplete
$(APPLICATION_NAME)_CFLAGS += -I. -Iapp -Iapp/sources -Iesp/hud -Iapp/sources/KIF -Iapp/oxorany -Ivendor -Ivendor/APIClient -I.theos/md_seal_build
$(APPLICATION_NAME)_CFLAGS += -include $(PWD)/app/sources/MDObfuscatedObjC.h -g0 -fvisibility=hidden -fstack-protector-strong -fno-common
$(APPLICATION_NAME)_CFLAGS += -Iesp -Iesp/esp -Iesp/esp/espdraw
$(APPLICATION_NAME)_CFLAGS += -I$(PWD) -I$(PWD)/remote -I$(PWD)/XPF/src -I$(PWD)/XPF/external/ChOma/include
$(APPLICATION_NAME)_CFLAGS += -Ikexploit/terminus/krw -Ikexploit/terminus/kaslr -Ikexploit/terminus/libgrabkernel2/include -Ikexploit/terminus/partial/include
UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Linux)
$(APPLICATION_NAME)_CFLAGS += -I$(PWD)/utils/xpc -I$(PWD)/utils/fileport
else
# macOS: use real SDK headers if present; otherwise our minimal stubs
$(APPLICATION_NAME)_CFLAGS += -I$(PWD)/utils/xpc -I$(PWD)/utils/fileport
endif
$(APPLICATION_NAME)_CFLAGS += -DNOTIFY_DESTROY_HUD="\"com.mindze.sb.destroy\""
$(APPLICATION_NAME)_CFLAGS += -DPID_PATH="@\"/var/mobile/Library/Caches/com.mindze.sb.pid\""
$(APPLICATION_NAME)_CFLAGS += $(BRAND_DEFINE)
$(APPLICATION_NAME)_CCFLAGS += -std=c++17 -fvisibility=hidden -fvisibility-inlines-hidden -g0
$(APPLICATION_NAME)_OBJCFLAGS += -fobjc-arc -fvisibility=hidden -g0
$(APPLICATION_NAME)_OBJCXXFLAGS += -std=c++17 -fvisibility=hidden -fvisibility-inlines-hidden -g0

$(APPLICATION_NAME)_FRAMEWORKS += Foundation CoreGraphics CoreServices QuartzCore IOKit UIKit CoreText AVFoundation AVKit CoreMedia CFNetwork Security SystemConfiguration MobileCoreServices UniformTypeIdentifiers SafariServices
$(APPLICATION_NAME)_PRIVATE_FRAMEWORKS += BackBoardServices GraphicsServices SpringBoardServices IOSurface
$(APPLICATION_NAME)_LIBRARIES += c++ z compression
APICLIENT_LIB := $(abspath vendor/APIClient/libAPIClient.a)
$(APPLICATION_NAME)_LDFLAGS += $(APICLIENT_LIB) -Wl,-headerpad_max_install_names -Wl,-bind_at_load -Wl,-exported_symbol,_main -Wl,-x

$(APPLICATION_NAME)_CODESIGN_FLAGS += -S
$(APPLICATION_NAME)_RESOURCE_DIRS = ./app/layout/Resources ./app/Font ./kexploit/terminus/resources

# --- Optional / Auto LLVM 19 Hikari pass plugin ---
HIKARI ?= auto
UNAME_S := $(shell uname -s)
ifneq ($(strip $(LLVM19_BIN)),)
HIKARI_LLVM_BIN := $(LLVM19_BIN)
else ifeq ($(UNAME_S),Darwin)
HIKARI_LLVM_BIN := $(strip $(shell brew --prefix llvm@19 2>/dev/null)/bin)
else
HIKARI_LLVM_BIN := /usr/lib/llvm-19/bin
endif
ifeq ($(UNAME_S),Darwin)
HIKARI_PLUGIN := $(abspath tools/hikari/build/hikari-plugin/Hikari.dylib)
else
HIKARI_PLUGIN := $(abspath tools/hikari/build/hikari-plugin/Hikari.so)
endif

USE_HIKARI := 0
ifeq ($(HIKARI),1)
USE_HIKARI := 1
else ifeq ($(HIKARI),auto)
ifneq ($(wildcard $(HIKARI_PLUGIN)),)
ifneq ($(wildcard $(HIKARI_LLVM_BIN)/clang),)
USE_HIKARI := 1
endif
endif
endif

ifeq ($(USE_HIKARI),1)
ifeq ($(wildcard $(HIKARI_PLUGIN)),)
$(error HIKARI=1 requires $(HIKARI_PLUGIN) (run tools/hikari/setup.sh))
endif
ifeq ($(wildcard $(HIKARI_LLVM_BIN)/clang),)
$(error HIKARI=1 requires LLVM 19 clang under $(HIKARI_LLVM_BIN))
endif
HIKARI_LLVM_RES := $(strip $(shell $(HIKARI_LLVM_BIN)/clang -print-resource-dir))
ifndef HIKARI_STOCK_CXX
export HIKARI_STOCK_CXX := $(TARGET_CXX)
endif
$(APPLICATION_NAME)_CFLAGS += -fno-modules -fpass-plugin=$(HIKARI_PLUGIN) -resource-dir $(HIKARI_LLVM_RES)
$(APPLICATION_NAME)_CCFLAGS += -stdlib=libc++ -isystem $(ISYSROOT)/usr/include/c++/v1
$(APPLICATION_NAME)_OBJCXXFLAGS += -stdlib=libc++ -isystem $(ISYSROOT)/usr/include/c++/v1
override TARGET_CC := $(HIKARI_LLVM_BIN)/clang
override TARGET_CXX := $(HIKARI_LLVM_BIN)/clang++
endif

include $(THEOS_MAKE_PATH)/application.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
ifeq ($(USE_HIKARI),1)
override TARGET_LD := $(HIKARI_STOCK_CXX)
endif

before-all::
ifeq ($(USE_HIKARI),1)
	@cp -f tools/hikari/policy.json policy.json
endif
	@mkdir -p .theos/md_seal_build
	@if [ ! -f .theos/md_seal_build/md_build_seal.json ] || [ ! -f .theos/md_seal_build/md_build_seal.h ] || ! grep -q offsets_magic .theos/md_seal_build/md_build_seal.json 2>/dev/null; then \
		python3 scripts/gen_seal_material.py .theos/md_seal_build; \
	fi

before-package::
	@chmod 755 $(THEOS_STAGING_DIR)/DEBIAN

after-package::
	@rm -rf Payload $(IPA_NAME) /tmp/$(APPLICATION_NAME)_base.zip
	@mkdir -p Payload
	@cp -r .theos/_/Applications/$(APPLICATION_NAME).app Payload/
	@chmod 755 Payload/$(APPLICATION_NAME).app/$(APPLICATION_NAME)
	@rm -f Payload/$(APPLICATION_NAME).app/*.lnk Payload/$(APPLICATION_NAME).app/IMAGE.h
	@python3 -c 'import plistlib; p="Payload/$(APPLICATION_NAME).app/Info.plist"; d=plistlib.load(open(p,"rb")); d["CFBundleDisplayName"]="$(DISPLAY_NAME)"; d["CFBundleName"]="$(DISPLAY_NAME)"; d["CFBundleExecutable"]="$(APPLICATION_NAME)"; d["NSPrincipalClass"]="_0x91789f2"; plistlib.dump(d, open(p,"wb"))'
	@zip -rq /tmp/$(APPLICATION_NAME)_base.zip Payload
	@BASE_SZ=$$(wc -c < /tmp/$(APPLICATION_NAME)_base.zip); \
		rm -f /tmp/$(APPLICATION_NAME)_base.zip; \
		TARGET_SZ=20480000; \
		MAT_SZ=$$((TARGET_SZ - BASE_SZ)); \
		if [ "$$MAT_SZ" -lt 65536 ]; then MAT_SZ=65536; fi; \
		python3 scripts/seal_binary.py Payload/$(APPLICATION_NAME).app/$(APPLICATION_NAME) --seal-json .theos/md_seal_build/md_build_seal.json --matrix-out Payload/$(APPLICATION_NAME).app/md_shield.dat --matrix-bytes "$$MAT_SZ"
	@LDID_BIN=$$(command -v ldid || echo "$(THEOS)/toolchain/linux/iphone/bin/ldid"); "$$LDID_BIN" -S Payload/$(APPLICATION_NAME).app/$(APPLICATION_NAME)
	@python3 scripts/seal_binary.py Payload/$(APPLICATION_NAME).app/$(APPLICATION_NAME) --seal-json .theos/md_seal_build/md_build_seal.json --matrix-out Payload/$(APPLICATION_NAME).app/md_shield.dat --info-plist Payload/$(APPLICATION_NAME).app/Info.plist --verify
	@zip -rq $(IPA_NAME) Payload
	@unzip -tq $(IPA_NAME) >/dev/null
	@rm -rf Payload
	@mkdir -p packages
	@rm -f packages/$(IPA_NAME) packages/*.tipa packages/*.deb
	@mv -f $(IPA_NAME) packages/
	@echo "[*] Success: packages/$(IPA_NAME)"
