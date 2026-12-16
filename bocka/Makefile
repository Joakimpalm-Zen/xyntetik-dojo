# Xyntetik Bocka. SwiftPM only; no Xcode needed.
HOST_OS := $(shell uname -s)
ifeq ($(HOST_OS),Darwin)
APP := build/XyntetikBocka.app
BIN := .build/release/BockaApp
endif
CLI := .build/release/bocka
# The source plan is read, never written. The default is the made-up sample plan in this repository.
# Your own: make import PLAN=/path/to/plan.md ARCHIVE=/path/to/its/archive
PLAN ?= sample/plan.md
ARCHIVE ?= sample/archive
IMPORT := build/import
TRIAL := build/trial
# Which store `make shot` pictures: make shot STORE=build/trial SHOT=/abs/file.png
STORE ?= $(IMPORT)
# Where `make install` puts the bocka command. It must be on the PATH of the agents that use it.
BINDIR ?= $(HOME)/.local/bin

ifeq ($(HOST_OS),Darwin)
# A stable signature, so macOS remembers its answer about a synced folder across rebuilds. The Bocka
# certificate from `make cert`, else the Dojo one if it is in the keychain, else ad hoc, which is a
# new app to macOS privacy on every build.
IDENTITIES := $(shell security find-identity -v -p codesigning 2>/dev/null)
SIGN := $(if $(findstring "Xyntetik Bocka",$(IDENTITIES)),Xyntetik Bocka,$(if $(findstring "Xyntetik Dojo",$(IDENTITIES)),Xyntetik Dojo,-))

.PHONY: icon app run shot selftest trial cert
endif

.PHONY: build test older-build-check import check trial-store trial-reset install install-cli clean linux linux-install linux-shot linux-deb linux-window-check

build:
	swift build -c release

# The unit tests, then the command-line checks that need a real process (exit codes, refusals),
# then the evidence script's tests (stand-ins for bocka and gh, never GitHub).
test: build
	swift test
	Tests/cli/checks.sh $(CLI)
	python3 Tests/tools/check_evidence_test.py
	@$(MAKE) --no-print-directory linux-window-check

# The Ubuntu window's own thread is not held for as long as the plan is large: the real window in a
# private X server that the check starts itself (Xvfb on the PATH, or XVFB=<program>), never on the
# screen of whoever runs it. Without one it says SKIPPED and passes; REQUIRED=1 makes that a failure.
#
# Then the window does what a real click and a real key ask of it, as its own window and as a part of
# another app's (a stand-in app, bocka-part-host, built with the rest and never installed): in the same
# kind of X server, read from the window's own state and not from pictures.
linux-window-check: build
ifeq ($(HOST_OS),Linux)
	$(CC) -ffunction-sections -ISources/CBockaGTK/include Tests/gtk/watcher_check.c Sources/CBockaGTK/bocka_gtk.c \
	    -Wl,--gc-sections,--wrap=lstat,--wrap=readdir,--wrap=inotify_init1 $$(pkg-config --cflags --libs gtk4) -lm -o .build/watcher-check
	.build/watcher-check
endif
	python3 Tests/gtk/window_thread_check.py $$(swift build -c release --show-bin-path) $(if $(REQUIRED),--required,)
	python3 Tests/gtk/window_click_check.py $$(swift build -c release --show-bin-path) $(if $(REQUIRED),--required,)

# A plan with pictures opens in a build from before them: make older-build-check OLD=<a bocka built before pictures>
older-build-check: build
	@test -n "$(OLD)" || { echo "usage: make older-build-check OLD=<a bocka built before pictures>"; exit 2; }
	Tests/cli/older-build.sh "$(OLD)" $(CLI)

import: build
	$(CLI) import $(PLAN) --out $(IMPORT) --archive $(ARCHIVE)
	$(CLI) check $(IMPORT) --source $(PLAN)

check: build
	$(CLI) check $(IMPORT) --source $(PLAN)

ifeq ($(HOST_OS),Darwin)
# The icon is drawn by a script, so no image file is checked in.
build/AppIcon.icns: packaging/make-icon.swift
	rm -rf build/AppIcon.iconset
	swift packaging/make-icon.swift build/AppIcon.iconset
	iconutil -c icns build/AppIcon.iconset -o $@

icon: build/AppIcon.icns

app: build build/AppIcon.icns
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BIN) $(APP)/Contents/MacOS/
	cp packaging/Info.plist $(APP)/Contents/Info.plist
	cp build/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --sign "$(SIGN)" $(APP)

run: app
	open $(APP) --args --store "$(CURDIR)/$(IMPORT)"

# The app's self-test: every flow driven through the code the buttons call, with no person and
# nothing on the screen (no Dock icon, no focus, windows off every screen). It works on scratch
# stores of its own. WALK=<dir> also draws every item and note of that folder, read only: give it a
# scratch copy of a plan. Its lock files go to a temporary folder, not the user's cache.
selftest: app
	BOCKA_LOCK_DIR="$$(mktemp -d)" $(APP)/Contents/MacOS/BockaApp --selftest-edit $(if $(WALK),--selftest-walk "$(WALK)")

endif

# The editable copy. An import is READONLY; the trial drops that marker and adds TRIAL for the banner.
trial-store:
	@test -d $(IMPORT) || $(MAKE) import
	@test -d $(TRIAL) || { cp -R $(IMPORT) $(TRIAL) && rm $(TRIAL)/READONLY && touch $(TRIAL)/TRIAL && echo "made $(TRIAL)"; }

trial-reset:
	rm -rf $(TRIAL)

ifeq ($(HOST_OS),Darwin)
trial: app trial-store
	open $(APP) --args --store "$(CURDIR)/$(TRIAL)"

# A picture of the window without a person or a screen permission: make shot SHOT=/abs/file.png [SELECT=R5.5]
shot: app
	$(APP)/Contents/MacOS/BockaApp --store "$(CURDIR)/$(STORE)" $(if $(SELECT),--select $(SELECT)) --shot "$(SHOT)"

# A self-signed code-signing certificate named "Xyntetik Bocka" in your login keychain, made once.
# macOS asks for your password to trust it.
cert:
	@security find-identity -v -p codesigning | grep -q '"Xyntetik Bocka"' && echo "the Xyntetik Bocka certificate is already in your keychain" && exit 0; \
	tmp=$$(mktemp -d) && \
	openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Xyntetik Bocka" \
	    -addext "keyUsage=digitalSignature" -addext "extendedKeyUsage=codeSigning" \
	    -keyout "$$tmp/key.pem" -out "$$tmp/cert.pem" 2>/dev/null && \
	openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -name "Xyntetik Bocka" -inkey "$$tmp/key.pem" -in "$$tmp/cert.pem" -passout pass:bocka -out "$$tmp/bocka.p12" && \
	security import "$$tmp/bocka.p12" -k ~/Library/Keychains/login.keychain-db -P bocka -T /usr/bin/codesign >/dev/null && \
	security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db "$$tmp/cert.pem" && \
	rm -rf "$$tmp" && echo "made the Xyntetik Bocka certificate; make app signs with it from now on"

endif

# The bocka command on the PATH, for agents and scripts. It finds the plan folder through `bocka use`.
install-cli: build
	mkdir -p $(BINDIR)
	install -m 755 $(CLI) $(BINDIR)/bocka
	ln -sf bocka $(BINDIR)/bocka-relay

ifeq ($(HOST_OS),Darwin)
# The app in /Applications, replacing the copy there (and the earlier Bocka.app), to start like any app, and the command beside it.
install: app install-cli
	rm -rf /Applications/XyntetikBocka.app /Applications/Bocka.app
	cp -R $(APP) /Applications/
	open /Applications/XyntetikBocka.app

else
# Linux (GTK 4; see packaging/linux).
linux:
	swift build -c release --product xyntetik-bocka

linux-install: linux
	sh packaging/linux/install.sh

linux-shot: linux
	$$(swift build -c release --show-bin-path)/xyntetik-bocka --store "$(CURDIR)/$(STORE)" $(if $(SELECT),--select $(SELECT)) --shot "$(SHOT)"

linux-deb:
	sh packaging/linux/make-deb.sh

install: install-cli linux-install
endif

clean:
	rm -rf build .build
