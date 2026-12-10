TARGET := iphone:clang:latest:15.0
ARCHS = arm64
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = HomeClockIdle

HomeClockIdle_FILES = Tweak.xm
HomeClockIdle_CFLAGS = -fobjc-arc
HomeClockIdle_FRAMEWORKS = Foundation UIKit CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk
