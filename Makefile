# Original Makefile from YTLite
DEBUG = 0
FINALPACKAGE = 1
ARCHS = arm64
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouMod
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation AVFoundation AVKit AudioToolbox MediaPlayer LocalAuthentication PhotosUI
# Build stamp shown in settings: when it was built (seconds since 1970) and the
# commit, both as plain numbers so they need no quoting.
YOUMOD_BUILD_EPOCH := $(shell date +%s)
YOUMOD_COMMIT := $(or $(shell git rev-parse --short=7 HEAD 2>/dev/null),0)
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Wno-unguarded-availability-new -DYOUMOD_BUILD_EPOCH=$(YOUMOD_BUILD_EPOCH) -DYOUMOD_COMMIT=0x$(YOUMOD_COMMIT)
$(TWEAK_NAME)_FILES = $(wildcard Files/*.x)

include $(THEOS_MAKE_PATH)/tweak.mk

after-stage::
	@tools/stage-ffmpeg.sh "$(THEOS_STAGING_DIR)"
