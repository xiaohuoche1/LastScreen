TARGET := iphone:clang:latest:15.0

# 架构策略：
#  - SpringBoard 注入侧主 dylib 只编 arm64（arm64e 进程可以正常加载 arm64 切片，
#    避免任何 arm64e 切片在加载期的问题）；
#  - 设置包（Preferences 进程）要 arm64+arm64e 双切片，见 LastScreenPrefs/Makefile。
ARCHS = arm64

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
