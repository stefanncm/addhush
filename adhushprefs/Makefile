TARGET := iphone:clang:16.5:15.0
# The Settings app is arm64e on A12+. Build on macOS (Xcode 12+) for the new
# arm64e ABI that iOS 15 and later expect; Linux toolchains only make the old one.
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AdHushPrefs
AdHushPrefs_FILES = AHRootListController.m
AdHushPrefs_FRAMEWORKS = UIKit
AdHushPrefs_PRIVATE_FRAMEWORKS = Preferences
AdHushPrefs_INSTALL_PATH = /Library/PreferenceBundles
AdHushPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
