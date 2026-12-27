TARGET := iphone:clang:latest:15.0

# 架构策略：主 dylib 与设置包都出 arm64 + arm64e 双切片。
# 这里用的是 macOS Xcode 工具链，arm64e 切片是苹果原生 ABI，
# SpringBoard（arm64e 进程）与设置进程都能直接加载。
ARCHS = arm64 arm64e

THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LastScreen

LastScreen_FILES = Tweak.xm
LastScreen_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable -Wno-unused-function
LastScreen_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
LastScreen_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                      -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LastScreenPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk

before-package::
	find "$(THEOS_STAGING_DIR)" -type d -exec chmod 755 {} +
	find "$(THEOS_STAGING_DIR)" -type f -exec chmod 644 {} +
	find "$(THEOS_STAGING_DIR)" -type f -name "LastScreen.dylib" -exec chmod 755 {} +
	find "$(THEOS_STAGING_DIR)" -type f -name "LastScreenPrefs" -exec chmod 755 {} +
