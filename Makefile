export THEOS ?= $(HOME)/theos
TARGET := iphone:clang:12.4:12.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = RingtoneRoute

RingtoneRoute_FILES = Tweak.xm
RingtoneRoute_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
RingtoneRoute_FRAMEWORKS = AVFoundation Foundation AudioToolbox UIKit CoreFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
