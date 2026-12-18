TARGET := iphone:clang:16.5:15.0
# App Store apps and games always run as arm64 processes (also on A12+),
# and AdHush only acts inside them, so the tweak needs no arm64e slice.
ARCHS = arm64
INSTALL_TARGET_PROCESSES = SpringBoard
THEOS_PACKAGE_SCHEME ?= rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AdHush
AdHush_FILES = Tweak.x
AdHush_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
AdHush_FRAMEWORKS = UIKit AVFoundation AudioToolbox WebKit

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += adhushprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
