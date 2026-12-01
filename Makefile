# DuoShanTab - 多闪纯聊天 tweak（探针版 v0.1）
# 注入目标：my.maya.iphone (AwemeDS)
# 当前版本只做运行时探针：dump TabBar 视图层级 + 关键类方法表到多闪沙盒日志
export TARGET = iphone:clang:latest:14.0
export ARCHS = arm64 arm64e

THEOS_PACKAGE_SCHEME ?= roothide
export THEOS_PACKAGE_SCHEME
export _THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip

TWEAK_NAME = DuoShanTab
DuoShanTab_FILES = Tweak.xm
DuoShanTab_CFLAGS = -fobjc-arc -w
DuoShanTab_FRAMEWORKS = UIKit Foundation

ERROR_ON_WARNINGS = 0
export THEOS_STRICT_LOGOS = 0

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
