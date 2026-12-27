TARGET := iphone:clang:latest:15.0

# 设置包必须双切片：Preferences 进程在 arm64e 设备上只接受 arm64e 切片
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = LastScreenPrefs

LastScreenPrefs_FILES = LastScreenPrefsController.m
LastScreenPrefs_INSTALL_PATH = /Library/PreferenceBundles
LastScreenPrefs_FRAMEWORKS = UIKit Foundation
LastScreenPrefs_PRIVATE_FRAMEWORKS = Preferences
LastScreenPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
LastScreenPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
LastScreenPrefs_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                           -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/bundle.mk
