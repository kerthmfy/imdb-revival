TARGET = iphone:clang:6.1:6.0
ARCHS = armv7

include $(THEOS)/makefiles/common.mk

# Settings > IMDb Revival > Run check: the install self-test page.
BUNDLE_NAME = IMDbRevivalPrefs
IMDbRevivalPrefs_FILES = IMDbRevivalCheckController.m
IMDbRevivalPrefs_INSTALL_PATH = /Library/PreferenceBundles
IMDbRevivalPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
IMDbRevivalPrefs_PRIVATE_FRAMEWORKS = Preferences
IMDbRevivalPrefs_CFLAGS = -fobjc-arc -marm -DIMDB_VERSION=\"$(shell sed -n 's/^Version: //p' ../control)\"

include $(THEOS_MAKE_PATH)/bundle.mk

after-all::
	ldid -S $(THEOS_OBJ_DIR)/IMDbRevivalPrefs.bundle/IMDbRevivalPrefs
	otool -l $(THEOS_OBJ_DIR)/IMDbRevivalPrefs.bundle/IMDbRevivalPrefs | grep -q LC_CODE_SIGNATURE
