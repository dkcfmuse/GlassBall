THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GlassBall
GlassBall_FILES = Tweak.x
GlassBall_CFLAGS = -fobjc-arc
GlassBall_FRAMEWORKS = UIKit QuartzCore MobileCoreServices

include $(THEOS_MAKE_PATH)/tweak.mk
