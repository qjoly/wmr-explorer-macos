# WMR (Lenovo Explorer) runtime and apps for macOS
BREW    := /opt/homebrew
INCS    := -I runtime -I . -I$(BREW)/include/hidapi -I$(BREW)/include/libusb-1.0
LIBS    := -L$(BREW)/lib -lhidapi -lusb-1.0
# Oldest macOS the binaries run on: left out, they demand the version of the Mac that built them.
MACOS_MIN := 27.0
CFLAGS  := -O2 -Wall -Wextra -mmacosx-version-min=$(MACOS_MIN) $(INCS)

RT_OBJS := build/wmr_rt.o build/wmr_device.o build/wmr_calib.o build/wmr_fusion.o build/wmr_compass.o
RT_HDRS := $(wildcard runtime/*.h)

DESK_SRCS := $(wildcard apps/desk/*.mm)
DESK_FRAMEWORKS := -framework AppKit -framework Metal -framework QuartzCore -framework ScreenCaptureKit \
                   -framework CoreMedia -framework CoreVideo -framework IOSurface -framework Carbon \
                   -framework IOKit -framework ApplicationServices -framework AVFoundation

all: build/wmr_desk build/rt_console build/pose_server build/eye_view \
     build/test_calib build/test_fusion build/test_compass build/test_render

build/test_render: apps/test_render.m build/wmr_calib.o
	clang -fobjc-arc $(CFLAGS) $^ -framework Foundation -framework CoreGraphics -framework ImageIO -o $@

build/eye_view: apps/eye_view.m build/wmr_calib.o
	clang -fobjc-arc $(CFLAGS) $^ -framework Foundation -framework CoreGraphics -framework ImageIO -o $@

# Linked aside then renamed: the binary is usually running while it gets rebuilt.
build/wmr_desk: $(DESK_SRCS) $(wildcard apps/desk/*.h) $(RT_OBJS)
	clang++ -std=c++17 -fobjc-arc -O2 -Wall -mmacosx-version-min=$(MACOS_MIN) -Wl,-headerpad_max_install_names \
		$(INCS) $(DESK_SRCS) $(RT_OBJS) $(LIBS) $(DESK_FRAMEWORKS) -o $@.new
	mv -f $@.new $@

build:
	mkdir -p build

build/%.o: runtime/%.c $(RT_HDRS) | build
	clang $(CFLAGS) -c $< -o $@

build/rt_console: apps/rt_console.c $(RT_OBJS)
	clang $(CFLAGS) $^ $(LIBS) -o $@

build/pose_server: apps/pose_server.c $(RT_OBJS)
	clang $(CFLAGS) $^ $(LIBS) -o $@

build/test_calib: apps/test_calib.c build/wmr_calib.o
	clang $(CFLAGS) $^ -o $@

build/test_fusion: apps/test_fusion.c build/wmr_fusion.o
	clang $(CFLAGS) $^ -o $@

build/test_compass: apps/test_compass.c build/wmr_compass.o build/wmr_calib.o build/wmr_fusion.o
	clang $(CFLAGS) $^ -o $@

# Offline tests: no headset needed.
test: build/test_calib build/test_fusion build/test_compass
	./build/test_calib wmr_config.json
	./build/test_fusion
	./build/test_compass wmr_config.json

# End-to-end check of the renderer against an independent projection (headset required,
# works off screen, even with the session locked).
test-render: build/wmr_desk build/test_render
	./build/wmr_desk --source test --screens 1 --pose 0,0,0 --passthrough 0 --duration 14 > /dev/null 2>&1 &
	sleep 8 && ./build/wmr_desk ctl snapshot:/tmp/wmr_render_check.png && sleep 2 && ./build/wmr_desk ctl quit && sleep 2
	./build/test_render wmr_config.json /tmp/wmr_render_check.png

run: build/wmr_desk
	./build/wmr_desk

# Background start/stop, handy over ssh.
start: build/wmr_desk
	nohup ./build/wmr_desk > /tmp/wmr_desk.log 2>&1 &
	@echo "started, log in /tmp/wmr_desk.log, stop with: make stop"

stop:
	-./build/wmr_desk ctl quit

status:
	@./build/wmr_desk ctl status

# 12 s on the headset with a test chart: prints the frame statistics (expect fps close to 90).
check: build/wmr_desk
	./build/wmr_desk --source test --screens 1 --passthrough 0 --duration 12 --stats 2>&1 | tail -3

# A few free (CC0) 360° photos from polyhaven.com to use as backdrops.
SCENES_DIR := $(HOME)/Library/Application Support/WMRDesk/scenes
SCENES     := dikhololo_night fireplace belfast_sunset
scenes:
	mkdir -p "$(SCENES_DIR)"
	for s in $(SCENES); do [ -f "$(SCENES_DIR)/$$s.jpg" ] || curl -fL --progress-bar -o "$(SCENES_DIR)/$$s.jpg" \
		"https://dl.polyhaven.org/file/ph-assets/HDRIs/extra/Tonemapped%20JPG/$$s.jpg"; done

# Ready-made buttons for a Stream Deck: one small app per command ("System > Open" action) and its key image.
BUTTONS_DIR := $(HOME)/Applications/WMRDesk Buttons
BUTTON       = ./build/wmr_desk --make-button $(1) "$(BUTTONS_DIR)" "$(HOME)/Applications/WMRDesk.app/Contents/MacOS/wmr_desk"
buttons: build/wmr_desk
	$(call BUTTON,Menu menu command)
	$(call BUTTON,Recenter recenter scope)
	$(call BUTTON,Float float macwindow.on.rectangle)
	$(call BUTTON,Next_screen send arrow.left.arrow.right)
	$(call BUTTON,Backdrop scene photo)
	$(call BUTTON,Layout layout rectangle.3.group)
	$(call BUTTON,Standby standby power)
	$(call BUTTON,Wake wake sun.max)

# App bundle: gives the desktop its own identity for the privacy permissions.
# SIGN_ID="Apple Development: ..." keeps those permissions across rebuilds; a line
# "SIGN_ID := ..." in .signing.mk makes that choice last.
APP       := build/WMRDesk.app
-include .signing.mk
SIGN_ID   ?= -
BUNDLE_ID := io.github.wmr-explorer.desk
AGENT     := $(HOME)/Library/LaunchAgents/$(BUNDLE_ID).plist
INSTALL   := $(HOME)/Applications/WMRDesk.app
PERMS     := /tmp/wmr_desk.permissions

# The two Homebrew libraries travel inside the app, which then runs on a Mac without Homebrew.
# Each is signed before the app that holds it.
EMBEDDED := hidapi/lib/libhidapi.0.dylib libusb/lib/libusb-1.0.0.dylib

# The licenses travel with it too: its own, and those of the two libraries.
LICENSES := $(APP)/Contents/Resources/licenses

app: build/wmr_desk
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Frameworks $(LICENSES)
	cp apps/desk/Info.plist $(APP)/Contents/Info.plist
	cp build/wmr_desk $(APP)/Contents/MacOS/wmr_desk
	cp -f LICENSE THIRD_PARTY_NOTICES.md $(LICENSES)/
	cp -f $(BREW)/opt/hidapi/LICENSE-bsd.txt $(LICENSES)/hidapi-LICENSE-bsd.txt
	cp -f $(BREW)/opt/libusb/COPYING $(LICENSES)/libusb-COPYING.txt
	@for lib in $(EMBEDDED); do \
		inside=$(APP)/Contents/Frameworks/$$(basename $$lib); \
		cp -f $(BREW)/opt/$$lib $$inside && chmod u+w $$inside && \
		install_name_tool -id @executable_path/../Frameworks/$$(basename $$lib) $$inside && \
		install_name_tool -change $(BREW)/opt/$$lib @executable_path/../Frameworks/$$(basename $$lib) $(APP)/Contents/MacOS/wmr_desk && \
		codesign --force --sign "$(SIGN_ID)" $$inside || exit 1; \
	done
	codesign --force --sign "$(SIGN_ID)" $(APP)

# The app and what installs it on another Mac, which needs neither Homebrew nor a compiler.
DIST := build/WMRDesk
# No resource forks nor extended attributes in the archive: plain unzip would turn them into stray
# files inside the app, which breaks its signature.
dist: app
	rm -rf $(DIST) $(DIST).zip
	mkdir -p $(DIST)
	ditto $(APP) $(DIST)/WMRDesk.app
	cp apps/desk/install.sh $(DIST)/
	ditto -c -k --norsrc --noextattr --keepParent $(DIST) $(DIST).zip
	@echo "$(DIST).zip: unzip it on the other Mac, then: sh WMRDesk/install.sh"

# An ad-hoc signature changes with every build, which strands the privacy grants of the
# previous one: they are dropped so that macOS asks again.
install: app
	mkdir -p $(HOME)/Applications
	@if [ "$(SIGN_ID)" = "-" ] && ! cmp -s $(APP)/Contents/MacOS/wmr_desk $(INSTALL)/Contents/MacOS/wmr_desk; then \
		tccutil reset ScreenCapture $(BUNDLE_ID); tccutil reset Accessibility $(BUNDLE_ID); fi || true
	ditto $(APP) $(INSTALL)

# Starts the VR desktop at login, as soon as the headset is plugged in, and makes macOS show the
# privacy prompts of the installed app (Screen Recording, Accessibility).
install-agent: install
	$(INSTALL)/Contents/MacOS/wmr_desk --install-agent

# Tells whether the installed app holds its permissions, without asking for them.
check-agent:
	@open -n -W --stdout $(PERMS) $(INSTALL) --args --check-permissions; cat $(PERMS)

# Hands a desktop started by hand over to the agent, without logging out.
restart-agent: check-agent
	@grep -q "screen recording: granted" $(PERMS) || { echo "grant Screen Recording to WMRDesk first"; exit 1; }
	-./build/wmr_desk ctl quit
	sleep 3
	launchctl kickstart -k gui/$$(id -u)/$(BUNDLE_ID)

uninstall-agent:
	launchctl bootout gui/$$(id -u) $(AGENT) 2>/dev/null || true
	rm -f $(AGENT)

clean:
	rm -rf build

.PHONY: all test test-render run start stop status check scenes buttons app dist install install-agent check-agent restart-agent uninstall-agent clean
