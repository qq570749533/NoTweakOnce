TARGET := iphone:clang:16.5:16.5
ARCHS = arm64e
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = xz

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = NoTweakOnce

NoTweakOnce_FILES = Sources/NoTweakOnce.m
NoTweakOnce_FRAMEWORKS = Foundation
NoTweakOnce_PRIVATE_FRAMEWORKS = BackBoardServices
NoTweakOnce_LIBRARIES = root
NoTweakOnce_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
NoTweakOnce_CFLAGS = -fobjc-arc -Os -Wno-deprecated-declarations -Wno-incompatible-pointer-types
NoTweakOnce_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/library.mk
