# SlapperSkeleton — build, test, assemble and ad-hoc sign Slapper.app with Command Line Tools only.
#
#   make test          swift test (Swift Testing; XCTest is not available without Xcode)
#   make app           swift build -c release + assemble dist/Slapper.app + codesign + verify
#   make run           open dist/Slapper.app (LaunchServices launch: the .app is the TCC "responsible process")
#   make stop          terminate the running dist build (exact executable path match)
#   make probe-app     same as `make app` but the app quits itself after AUTOQUIT seconds (default 45)
#   make launch-check  probe-app + open it, verify it stays up >= 5 s, print its startup log, stop it
#   make clean
#
# Variables: VERSION, BUILD_NUMBER, AUTOQUIT (seconds, 0 = never), LOG_DIR (where the app writes slapper-startup.log)
#            HERMETIC=1 keeps SwiftPM's shared cache/config/security dirs and temp files inside .build/
#            (otherwise SwiftPM creates ~/.swiftpm, ~/Library/Caches/org.swift.swiftpm, ~/Library/org.swift.swiftpm)

APP_NAME     := Slapper
BUNDLE_ID    := com.biomotion.slapper-skeleton
VERSION      ?= 0.0.1
BUILD_NUMBER ?= 1
MIN_MACOS    := 14.6
AUTOQUIT     ?= 0
LOG_DIR      ?= $(CURDIR)/dist

SDK_VERSION  := $(shell xcrun --show-sdk-version)
DIST         := dist
APP          := $(DIST)/$(APP_NAME).app
CONTENTS     := $(APP)/Contents
EXE          := $(CONTENTS)/MacOS/$(APP_NAME)
SOUNDS       := Resources/Sounds
DR           := =designated => identifier "$(BUNDLE_ID)"

ifeq ($(HERMETIC),1)
SPM_FLAGS    := --cache-path $(CURDIR)/.build/spm/cache --config-path $(CURDIR)/.build/spm/config \
                --security-path $(CURDIR)/.build/spm/security --manifest-cache local
export TMPDIR := $(CURDIR)/.build/tmp/
$(shell mkdir -p $(CURDIR)/.build/tmp $(CURDIR)/.build/spm)
endif
SWIFT_BUILD  := swift build $(SPM_FLAGS)
SWIFT_TEST   := swift test $(SPM_FLAGS)

.PHONY: all build test app probe-app launch-check sign verify run stop clean sounds

all: app

build:
	$(SWIFT_BUILD) -c release --product $(APP_NAME)

test:
	$(SWIFT_TEST)

# Placeholder clips generated locally and silently (say -o only writes a file).
sounds: $(SOUNDS)/ouch.caf $(SOUNDS)/ow.m4a
$(SOUNDS)/ouch.caf:
	@mkdir -p $(SOUNDS) .build/tmp
	say -o .build/tmp/ouch.aiff "ouch"
	afconvert -f caff -d LEI16 .build/tmp/ouch.aiff $@
$(SOUNDS)/ow.m4a:
	@mkdir -p $(SOUNDS) .build/tmp
	say -o .build/tmp/ow.aiff "ow, that hurts"
	afconvert -f m4af -d aac .build/tmp/ow.aiff $@

app: build sounds
	rm -rf $(APP)
	mkdir -p $(CONTENTS)/MacOS $(CONTENTS)/Resources
	cp "$$($(SWIFT_BUILD) -c release --show-bin-path)/$(APP_NAME)" $(EXE)
	@# SwiftPM's default (swiftbuild) engine stamps LC_BUILD_VERSION sdk = deployment target (14.6);
	@# restore the real SDK version so AppKit/SwiftUI use current (not compatibility) behaviour.
	vtool -set-build-version macos $(MIN_MACOS) $(SDK_VERSION) -replace -output $(EXE).tmp $(EXE) && mv $(EXE).tmp $(EXE)
	cp Resources/Info.plist $(CONTENTS)/Info.plist
	plutil -replace CFBundleShortVersionString -string "$(VERSION)" $(CONTENTS)/Info.plist
	plutil -replace CFBundleVersion -string "$(BUILD_NUMBER)" $(CONTENTS)/Info.plist
	plutil -replace LSMinimumSystemVersion -string "$(MIN_MACOS)" $(CONTENTS)/Info.plist
	@if [ "$(AUTOQUIT)" != "0" ]; then plutil -replace SlapperAutoQuitSeconds -integer $(AUTOQUIT) $(CONTENTS)/Info.plist; fi
	plutil -lint $(CONTENTS)/Info.plist
	printf 'APPL????' > $(CONTENTS)/PkgInfo
	cp -R $(SOUNDS) $(CONTENTS)/Resources/Sounds
	$(MAKE) sign verify

probe-app:
	$(MAKE) app AUTOQUIT=$(if $(filter 0,$(AUTOQUIT)),45,$(AUTOQUIT))

launch-check: probe-app
	./scripts/launch_check.sh $(APP) $(LOG_DIR)

sign:
	codesign --force --sign - --timestamp=none --requirements '$(DR)' $(APP)

verify:
	codesign --verify --strict --verbose=2 $(APP)
	codesign -dv --verbose=4 $(APP)
	codesign -d -r- $(APP)
	vtool -show-build $(EXE) | grep -E 'minos|sdk'

run:
	open --env SLAPPER_LOG_DIR="$(LOG_DIR)" $(APP)

stop:
	-pkill -TERM -f "^$(abspath $(EXE))$$"

clean:
	rm -rf .build $(DIST)
