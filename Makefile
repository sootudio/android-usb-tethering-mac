BIN := build/tetherbar
SRC := $(wildcard Sources/*.swift)
APP := build/TetherBar.app
APP_SRC := $(wildcard App/*.swift)
ICON := build/AppIcon.icns
INSTALL_DIR := $(HOME)/Applications
HELPER_DIR := /Library/PrivilegedHelperTools
HELPER := $(HELPER_DIR)/tetherbar

$(BIN): $(SRC)
	mkdir -p build
	swiftc -O -swift-version 5 -o $(BIN).new $(SRC)
	mv -f $(BIN).new $(BIN)

$(ICON): tools/make-icon.swift
	mkdir -p build/AppIcon.iconset
	swift tools/make-icon.swift build/icon-1024.png
	for s in 16 32 128 256 512; do \
		sips -z $$s $$s build/icon-1024.png --out build/AppIcon.iconset/icon_$${s}x$${s}.png >/dev/null; \
		d=$$((s * 2)); \
		sips -z $$d $$d build/icon-1024.png --out build/AppIcon.iconset/icon_$${s}x$${s}@2x.png >/dev/null; \
	done
	iconutil -c icns build/AppIcon.iconset -o $(ICON)

app: $(BIN) $(ICON) $(APP_SRC) App/Info.plist
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	swiftc -O -swift-version 5 -o $(APP)/Contents/MacOS/TetherBar $(APP_SRC)
	cp App/Info.plist $(APP)/Contents/Info.plist
	cp $(ICON) $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --deep -s - $(APP)

install: app
	mkdir -p $(INSTALL_DIR)
	rm -rf $(INSTALL_DIR)/TetherBar.app
	cp -R $(APP) $(INSTALL_DIR)/
	sudo install -d -o root -g wheel -m 755 $(HELPER_DIR)
	sudo install -o root -g wheel -m 755 $(BIN) $(HELPER)

uninstall:
	rm -rf $(INSTALL_DIR)/TetherBar.app
	rm -rf "$(HOME)/Library/Application Support/TetherBar"
	sudo rm -f $(HELPER) /var/run/tetherbar.log

probe: $(BIN)
	$(BIN) --probe --verbose

clean:
	rm -rf build

.PHONY: app install uninstall probe clean
