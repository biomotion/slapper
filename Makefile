# Slapper — build, test, assemble, ad-hoc sign and install Slapper.app with Command Line Tools only (no Xcode).
#
# For everyone (see README.md):
#   make setup           install or update: build, quit the running Slapper, copy to ~/Applications/Slapper.app,
#                        re-sign, open it (settings are kept)
#   make uninstall       quit Slapper and remove the app (settings, logs and intruder photos stay)
#   make purge           uninstall + delete settings, logs and support files (refuses while restore-journal.json
#                        still lists something to restore, unless FORCE=1)
#   make package         build and zip Slapper.app into dist/Slapper-<VERSION>-<BUILD_NUMBER>.zip (another Mac)
#
# For development (see docs/DEVELOPMENT.md):
#   make build           swift build -c release --product Slapper
#   make test            swift test $(TEST_ARGS) (Swift Testing; XCTest is not available without Xcode),
#                        e.g. make test TEST_ARGS="--filter UX"
#   make app             build + assemble $(DIST)/Slapper.app + validate every pack (the app's own validator)
#                        + vtool + codesign (pinned DR) + verify
#   make icon            redraw Resources/AppIcon.icns (tools/make-icon.swift, off-screen) — only when the icon changes
#   make validate-packs  run the app's pack validator over Resources/Packs (manifest, v2 rules, every file decodes)
#   make run             open dist/Slapper.app (LaunchServices launch: the .app is the responsible process)
#   make run-muted       same, with SLAPPER_MUTE=1 (bit-exact silence for this run)
#   make stop            SIGTERM the running app (exact executable path; never the sentinel child)
#   make dmg             build a drag-to-install disk image in dist/ (for other Macs)
#   make install         copy dist/Slapper.app to ~/Applications/Slapper.app and re-sign (only while neither copy runs)
#   make calibrate       tools/calibrate.sh $(ARGS)
#   make replay          swift run -c release slapper-replay $(ARGS)
#   make hwcheck         swift run -c release slapper-hwcheck $(ARGS)     (e.g. ARGS=status, ARGS=stop)
#   make clean           remove .build and dist
#
# Variables: VERSION, BUILD_NUMBER (default: the build time, yyyyMMddHHmm), DIST (default dist; e.g.
#            DIST=.build/check-dist for a separate check bundle), INSTALL_DIR (default ~/Applications), TEST_ARGS,
#            FORCE=1 (purge), HERMETIC (default 1: SwiftPM's shared cache/config/security dirs and temp files stay
#            inside .build/; HERMETIC=0 lets SwiftPM use ~/.swiftpm, ~/Library/Caches/org.swift.swiftpm and
#            ~/Library/org.swift.swiftpm).
# run / run-muted pass these to the app (open --env):
#            LOG_DIR → SLAPPER_LOG_DIR, AUTOQUIT → SLAPPER_AUTOQUIT_SECONDS, SAFE=1 → SLAPPER_SAFE_MODE=1,
#            SUITE → SLAPPER_DEFAULTS_SUITE, SUPPORT_DIR → SLAPPER_SUPPORT_DIR, NO_SENSORS=1 → SLAPPER_NO_SENSORS=1,
#            SKIP_ONBOARDING=1 → SLAPPER_SKIP_ONBOARDING=1, EVENTS → SLAPPER_DEBUG_EVENTS,
#            ACTIONS → SLAPPER_DEBUG_ACTIONS, PACKS_DIR → SLAPPER_PACKS_DIR, FLASH_DRY_RUN=1 → SLAPPER_FLASH_DRY_RUN=1;
#            SYSTEM_DRY_RUN=1 → SLAPPER_SYSTEM_DRY_RUN=1 (Anti-Theft on simulated volume / desktop),
#            MOTIONCUES_DRY_RUN=1 / LIDFX_DRY_RUN=1 (overlays off-screen), SELFIE_DRY_RUN=1 (generated photos),
#            INTRUDER_DIR → SLAPPER_INTRUDER_DIR, ICLOUD_DIR → SLAPPER_ICLOUD_DIR, RESTORE_JOURNAL → SLAPPER_RESTORE_JOURNAL;
#            NEW_INSTANCE=1 launches with `open -n` even if another Slapper runs (automated checks of a separate
#            DIST bundle; use it with NO_SENSORS=1 unless you mean to share the accelerometer).
# The project path must not contain spaces.

APP_NAME     := Slapper
BUNDLE_ID    := com.biomotion.slapper
VERSION      ?= 0.2.0
# The build time (12 digits), so 關於 shows which build runs; fixed once and passed on to sub-makes.
ifeq ($(origin BUILD_NUMBER),undefined)
BUILD_NUMBER := $(shell date +%Y%m%d%H%M)
endif
export BUILD_NUMBER
HERMETIC     ?= 1
TEST_ARGS    ?=
MIN_MACOS    := 14.6
LOG_DIR      ?=
AUTOQUIT     ?=
ARGS         ?=

SDK_VERSION  := $(shell xcrun --show-sdk-version)
DIST         ?= dist
APP          := $(DIST)/$(APP_NAME).app
CONTENTS     := $(APP)/Contents
EXE          := $(CONTENTS)/MacOS/$(APP_NAME)
DR           := =designated => identifier "$(BUNDLE_ID)"
INSTALL_DIR  ?= $(HOME)/Applications
INSTALLED_APP := $(INSTALL_DIR)/$(APP_NAME).app
INSTALLED_EXE := $(INSTALLED_APP)/Contents/MacOS/$(APP_NAME)
# The development copy (make run) — setup / uninstall / purge also stop and remove it, so only one app with this
# bundle ID is left (the one in ~/Applications).
DEV_APP      := $(CURDIR)/dist/$(APP_NAME).app
DEV_EXE      := $(DEV_APP)/Contents/MacOS/$(APP_NAME)
STAGE_DIST   := .build/stage
STAGE_APP    := $(STAGE_DIST)/$(APP_NAME).app
SUPPORT_HOME := $(HOME)/Library/Application Support/Slapper
LOGS_HOME    := $(HOME)/Library/Logs/Slapper
RESTORE_JOURNAL_FILE := $(SUPPORT_HOME)/restore-journal.json
PACKAGE_ZIP  := dist/$(APP_NAME)-$(VERSION)-$(BUILD_NUMBER).zip
PACKAGE_DMG  := dist/$(APP_NAME)-$(VERSION)-$(BUILD_NUMBER).dmg
DMG_ROOT     := .build/dmg-root

ifeq ($(HERMETIC),1)
SPM_FLAGS    := --cache-path $(CURDIR)/.build/spm/cache --config-path $(CURDIR)/.build/spm/config \
                --security-path $(CURDIR)/.build/spm/security --manifest-cache local
export TMPDIR := $(CURDIR)/.build/tmp/
$(shell mkdir -p $(CURDIR)/.build/tmp $(CURDIR)/.build/spm)
endif
SWIFT_BUILD  := swift build $(SPM_FLAGS)
# CLT's SwiftPM (swiftbuild backend) intermittently drops `-external-plugin-path <toolchain>/lib/swift/
# host/plugins/testing` from test-target compiles ("plugin for module 'TestingMacros' not found"),
# typically on incremental rebuilds. Passing the directory explicitly makes `make test` deterministic.
TESTING_PLUGINS := $(shell d="$$(dirname "$$(xcrun --find swift 2>/dev/null)")/../lib/swift/host/plugins/testing"; \
                           test -d "$$d" && cd "$$d" && pwd -P)
SWIFT_TEST   := swift test $(SPM_FLAGS) $(if $(TESTING_PLUGINS),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGINS))
SWIFT_RUN    := swift run $(SPM_FLAGS)

.PHONY: all setup uninstall purge package dmg icon build test validate-packs app sign verify run run-muted stop install \
        calibrate replay hwcheck clean

all: app

build:
	$(SWIFT_BUILD) -c release --product $(APP_NAME)

test:
	$(SWIFT_TEST) $(TEST_ARGS)

# The app binary doubles as the pack validator (Slapper --slapper-validate-packs <dir>): PackLibrary scan, v1 file
# checks, v2 rules (SoundPack.validateV2), and every listed file must decode to non-silent audio.
validate-packs: build
	"$$($(SWIFT_BUILD) -c release --show-bin-path)/$(APP_NAME)" --slapper-validate-packs Resources/Packs

# ---------------------------------------------------------------------------------------------- bundle
app: build
	rm -rf $(APP)
	mkdir -p $(CONTENTS)/MacOS $(CONTENTS)/Resources
	cp "$$($(SWIFT_BUILD) -c release --show-bin-path)/$(APP_NAME)" $(EXE)
	@# Drop the debug map: it holds the absolute source paths of the Mac that built the app.
	strip -S $(EXE)
	@# SwiftPM stamps LC_BUILD_VERSION sdk = deployment target (14.6); restore the real SDK version so
	@# AppKit/SwiftUI use current (not compatibility) behaviour.
	vtool -set-build-version macos $(MIN_MACOS) $(SDK_VERSION) -replace -output $(EXE).tmp $(EXE) && mv $(EXE).tmp $(EXE)
	cp Resources/Info.plist $(CONTENTS)/Info.plist
	cp Resources/AppIcon.icns $(CONTENTS)/Resources/AppIcon.icns
	@# The licences of the ported code travel with every copy of the app (each pack has its own CREDITS.md).
	cp LICENSE THIRD_PARTY_NOTICES.md $(CONTENTS)/Resources/
	cp -R LICENSES $(CONTENTS)/Resources/LICENSES
	plutil -replace CFBundleShortVersionString -string "$(VERSION)" $(CONTENTS)/Info.plist
	plutil -replace CFBundleVersion -string "$(BUILD_NUMBER)" $(CONTENTS)/Info.plist
	plutil -replace LSMinimumSystemVersion -string "$(MIN_MACOS)" $(CONTENTS)/Info.plist
	plutil -lint $(CONTENTS)/Info.plist
	@test "$$(plutil -extract CFBundleIdentifier raw $(CONTENTS)/Info.plist)" = "$(BUNDLE_ID)" \
		|| { echo "Info.plist CFBundleIdentifier != $(BUNDLE_ID)"; exit 1; }
	printf 'APPL????' > $(CONTENTS)/PkgInfo
	mkdir -p $(CONTENTS)/Resources/Packs
	cp -R Resources/Packs/ $(CONTENTS)/Resources/Packs/
	find $(CONTENTS)/Resources -name '.DS_Store' -delete
	@# Every pack, as bundled: the app's own validator (manifest, v2 rules, every file present and decodable).
	$(EXE) --slapper-validate-packs $(CONTENTS)/Resources/Packs
	$(MAKE) sign verify
	@echo "完成：$(abspath $(APP))"

sign:
	codesign --force --sign - --timestamp=none --requirements '$(DR)' $(APP)

verify:
	codesign --verify --strict --verbose=2 $(APP)
	codesign -dv --verbose=4 $(APP) 2>&1 | grep -E '^(Identifier|Format|CodeDirectory|Signature|Info.plist|Sealed Resources)'
	@codesign -d -r- $(APP) 2>&1 | tee /dev/stderr | grep -q 'designated => identifier "$(BUNDLE_ID)"' \
		|| { echo "designated requirement is not pinned to $(BUNDLE_ID)"; exit 1; }
	@vtool -show-build $(EXE) | grep -E 'minos|sdk'
	@vtool -show-build $(EXE) | grep -q "sdk $(SDK_VERSION)" || { echo "LC_BUILD_VERSION sdk != $(SDK_VERSION)"; exit 1; }

# ---------------------------------------------------------------------------------------------- run
# An already-running instance (dist or installed: same bundle ID) would be activated instead of launched,
# ignoring the new environment (run-muted would not be muted), or two instances would share the sensor.
# So these refuse to launch while either is running — unless NEW_INSTANCE=1, which launches a separate instance
# with `open -n` (automated checks of a DIST=… bundle with its own SUITE / SUPPORT_DIR, normally NO_SENSORS=1).
OPEN_ENV := $(if $(LOG_DIR),--env SLAPPER_LOG_DIR="$(abspath $(LOG_DIR))") $(if $(AUTOQUIT),--env SLAPPER_AUTOQUIT_SECONDS=$(AUTOQUIT)) \
            $(if $(SAFE),--env SLAPPER_SAFE_MODE=1) $(if $(SUITE),--env SLAPPER_DEFAULTS_SUITE="$(SUITE)") \
            $(if $(SUPPORT_DIR),--env SLAPPER_SUPPORT_DIR="$(abspath $(SUPPORT_DIR))") \
            $(if $(NO_SENSORS),--env SLAPPER_NO_SENSORS=1) $(if $(SKIP_ONBOARDING),--env SLAPPER_SKIP_ONBOARDING=1) \
            $(if $(EVENTS),--env SLAPPER_DEBUG_EVENTS='$(EVENTS)') $(if $(ACTIONS),--env SLAPPER_DEBUG_ACTIONS='$(ACTIONS)') \
            $(if $(PACKS_DIR),--env SLAPPER_PACKS_DIR="$(abspath $(PACKS_DIR))") $(if $(FLASH_DRY_RUN),--env SLAPPER_FLASH_DRY_RUN=1) \
            $(if $(SYSTEM_DRY_RUN),--env SLAPPER_SYSTEM_DRY_RUN=1) $(if $(MOTIONCUES_DRY_RUN),--env SLAPPER_MOTIONCUES_DRY_RUN=1) \
            $(if $(LIDFX_DRY_RUN),--env SLAPPER_LIDFX_DRY_RUN=1) $(if $(SELFIE_DRY_RUN),--env SLAPPER_SELFIE_DRY_RUN=1) \
            $(if $(INTRUDER_DIR),--env SLAPPER_INTRUDER_DIR="$(abspath $(INTRUDER_DIR))") \
            $(if $(ICLOUD_DIR),--env SLAPPER_ICLOUD_DIR="$(abspath $(ICLOUD_DIR))") \
            $(if $(RESTORE_JOURNAL),--env SLAPPER_RESTORE_JOURNAL="$(abspath $(RESTORE_JOURNAL))")
OPEN_FLAGS := $(if $(NEW_INSTANCE),-n)
NOT_RUNNING = @if [ -z "$(NEW_INSTANCE)" ]; then for exe in "$(abspath $(EXE))" "$(INSTALLED_EXE)"; do \
		if pgrep -f "^$$exe$$" >/dev/null; then echo "Slapper 已在執行中（$${exe}），請先 make stop"; exit 1; fi; \
	done; fi

run:
	$(NOT_RUNNING)
	open $(OPEN_FLAGS) $(OPEN_ENV) $(APP)

run-muted:
	$(NOT_RUNNING)
	open $(OPEN_FLAGS) --env SLAPPER_MUTE=1 $(OPEN_ENV) $(APP)

# Exact executable path only: the sentinel child runs the same binary WITH arguments and is not matched;
# it exits by itself once the app has restored the sensor (or restores it if the app could not).
stop:
	@for exe in "$(abspath $(EXE))" "$(INSTALLED_EXE)"; do \
		if pkill -TERM -f "^$$exe$$"; then \
			echo "SIGTERM -> $$exe"; \
			for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "^$$exe$$" >/dev/null || break; sleep 0.5; done; \
			if pgrep -f "^$$exe$$" >/dev/null; then echo "still running after 5 s: $$exe"; else echo "stopped: $$exe"; fi; \
		fi; \
	done; true

# Development install (everyone else: make setup). Refuses while either copy runs.
install: app
	$(NOT_RUNNING)
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALLED_APP)"
	ditto "$(APP)" "$(INSTALLED_APP)"
	codesign --force --sign - --timestamp=none --requirements '$(DR)' "$(INSTALLED_APP)"
	codesign --verify --strict --verbose=2 "$(INSTALLED_APP)"
	@echo "已安裝：$(INSTALLED_APP)　執行 open \"$(INSTALLED_APP)\" 打開"

# ---------------------------------------------------------------------------------------------- install for everyone
# Quits the dist and installed copies the way `make stop` does (SIGTERM on the exact executable path, so the sentinel
# child, which runs the same binary WITH arguments, is never matched; the app restores volume, wallpapers and sleep
# settings on the way out), waits up to 5 s and fails when one is still running. $(1): the target, for the hint.
STOP_APPS = for exe in "$(DEV_EXE)" "$(INSTALLED_EXE)"; do \
		if pkill -TERM -f "^$$exe$$"; then \
			echo "已要求結束：$$exe"; \
			for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "^$$exe$$" >/dev/null || break; sleep 0.5; done; \
			if pgrep -f "^$$exe$$" >/dev/null; then \
				echo "Slapper 沒有結束，請從 ✋ 選單按「結束 Slapper」後再執行一次 make $(1)。"; exit 1; \
			fi; \
		fi; \
	done

# Install or update: settings live in UserDefaults and ~/Library/Application Support, so they are kept.
setup:
	@echo "==> 1/4 編譯 Slapper（第一次約需幾分鐘；看到 ld: warning … not found 是正常的）"
	$(MAKE) app DIST=$(STAGE_DIST)
	@echo "==> 2/4 結束正在執行的 Slapper（會自動還原音量、桌布和睡眠設定）"
	@$(call STOP_APPS,setup)
	@echo "==> 3/4 安裝到 ~/Applications/Slapper.app"
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALLED_APP)"
	ditto "$(STAGE_APP)" "$(INSTALLED_APP)"
	codesign --force --sign - --timestamp=none --requirements '$(DR)' "$(INSTALLED_APP)"
	codesign --verify --strict --verbose=2 "$(INSTALLED_APP)"
	@if [ -d "$(DEV_APP)" ]; then rm -rf "$(DEV_APP)"; echo "已刪除舊的 dist/Slapper.app"; fi
	rm -rf "$(STAGE_APP)"
	@echo "==> 4/4 打開 Slapper"
	open "$(INSTALLED_APP)"
	@echo "完成！請看螢幕右上角選單列的 ✋，第一次會出現歡迎視窗。想要每次登入都自動打開，到「設定… › 一般」打開「登入時自動打開」。"

uninstall:
	@$(call STOP_APPS,uninstall)
	rm -rf "$(INSTALLED_APP)" "$(DEV_APP)"
	@echo "已移除 App。設定、記錄檔和入侵者照片都還在；要刪除設定、記錄檔和匯入的音效包請執行 make purge（入侵者照片在 ~/Pictures/Slapper，要刪請自己刪）。"
	@echo "如果打開過「登入時自動打開」，請到「系統設定」的「登入項目」把 Slapper 移除（下次可以先在 Slapper 裡關掉再移除）。"
	@# Read-only check (pmset -g only prints the current settings).
	@if pmset -g 2>/dev/null | grep -Eq 'SleepDisabled[[:space:]]+1'; then \
		echo "闔蓋不睡好像沒有還原：請先 make setup 打開 Slapper 讓它自動還原，再移除。"; fi

# Everything uninstall removes, plus settings (UserDefaults), support files and logs. Refuses while the restore
# journal still lists a volume or wallpaper to put back (a device that was not connected), unless FORCE=1.
purge:
	@$(call STOP_APPS,purge)
	@if [ -z "$(FORCE)" ] && [ -f "$(RESTORE_JOURNAL_FILE)" ]; then \
		echo "還有沒還原的系統設定（音量或桌布，可能是當時沒接上的耳機或螢幕）。請先接回裝置、打開 Slapper 一次讓它自動還原，或用 make purge FORCE=1 略過。"; \
		exit 1; fi
	rm -rf "$(INSTALLED_APP)" "$(DEV_APP)"
	defaults delete $(BUNDLE_ID) || true
	rm -rf "$(SUPPORT_HOME)" "$(LOGS_HOME)"
	@echo "已移除 App、設定和記錄檔。"
	@echo "保留：~/Pictures/Slapper（入侵者照片）和 iCloud 雲碟裡的 Slapper 資料夾，要刪請自己刪。相機和螢幕錄製權限可以用 tccutil reset Camera $(BUNDLE_ID)、tccutil reset ScreenCapture $(BUNDLE_ID) 清除。"
	@echo "如果打開過「登入時自動打開」，請到「系統設定」的「登入項目」把 Slapper 移除。"

# A zip of Slapper.app for another Mac (Apple Silicon; ad-hoc signed, not notarized — see README › 安裝).
package:
	$(MAKE) app DIST=$(STAGE_DIST)
	mkdir -p dist
	rm -f "$(PACKAGE_ZIP)"
	ditto -c -k --keepParent "$(STAGE_APP)" "$(PACKAGE_ZIP)"
	rm -rf "$(STAGE_APP)"
	@echo "完成：$(PACKAGE_ZIP)"

# A drag-to-install disk image for other Macs: Slapper.app, an Applications shortcut and a short guide.
# Built with hdiutil (part of macOS). Ad-hoc signed, not notarized: the first open on another Mac needs
# 系統設定 › 隱私權與安全性 › 仍要打開 (see the guide inside the image).
dmg:
	$(MAKE) app DIST=$(STAGE_DIST)
	rm -rf "$(DMG_ROOT)"
	mkdir -p "$(DMG_ROOT)" dist
	ditto "$(STAGE_APP)" "$(DMG_ROOT)/$(APP_NAME).app"
	ln -s /Applications "$(DMG_ROOT)/Applications"
	cp tools/dmg-readme.txt "$(DMG_ROOT)/安裝說明.txt"
	rm -f "$(PACKAGE_DMG)"
	hdiutil create -volname "$(APP_NAME)" -srcfolder "$(DMG_ROOT)" -fs HFS+ -format UDZO -ov "$(PACKAGE_DMG)"
	hdiutil verify "$(PACKAGE_DMG)"
	rm -rf "$(DMG_ROOT)" "$(STAGE_APP)"
	@echo "完成：$(PACKAGE_DMG)"

# Redraws the icon off-screen (no window) and converts it; commit the resulting Resources/AppIcon.icns.
icon:
	mkdir -p .build/tmp .build/module-cache
	TMPDIR=$(CURDIR)/.build/tmp/ swiftc -O -module-cache-path $(CURDIR)/.build/module-cache tools/make-icon.swift -o .build/make-icon
	.build/make-icon .build/AppIcon.iconset
	iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
	@echo "完成：Resources/AppIcon.icns"

# ---------------------------------------------------------------------------------------------- tools
calibrate:
	@test -f tools/calibrate.sh || { echo "tools/calibrate.sh not found"; exit 1; }
	bash tools/calibrate.sh $(ARGS)

replay:
	$(SWIFT_RUN) -c release slapper-replay $(ARGS)

hwcheck:
	$(SWIFT_RUN) -c release slapper-hwcheck $(ARGS)

clean:
	rm -rf .build $(DIST)
