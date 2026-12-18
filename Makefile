# Xyntetik Dojo. SwiftPM only; no Xcode needed.
APP := build/XyntetikDojo.app
BIN := .build/release/XyntetikDojo
# The signing identity: the "Xyntetik Dojo" certificate if `make cert` has made one, else ad hoc. With
# an ad hoc signature every build is a new app to macOS privacy, which asks again for the Desktop,
# Documents and the local network; with the certificate it asks once.
SIGN := $(shell security find-identity -v -p codesigning 2>/dev/null | grep -q '"Xyntetik Dojo"' && echo "Xyntetik Dojo" || echo -)

# Extra flags for `swift build`. The Homebrew formula passes --disable-sandbox, because SwiftPM's own
# sandbox cannot start inside Homebrew's.
SWIFT_BUILD_FLAGS ?=

.PHONY: build test test-all version contracts upgrade-checks icon app run smoke stage remote-setup hooks clean cert install linux linux-test linux-smoke linux-plan-check linux-runner-check linux-install linux-deb linux-archive linux-release linux-release-check runner-oldest-rust

hooks:
	git config core.hooksPath .githooks
	@echo "pre-commit hook installed (core.hooksPath = .githooks)"

build:
	swift build -c release $(SWIFT_BUILD_FLAGS)

test:
	python3 tools/test-swift.py
	python3 tools/version.py --check
	python3 tools/notices.py
	python3 -m unittest discover -s tools -p 'test_*.py'
	node --test tools/test_dojo_pi.mjs
	sh tools/test_runner_start.sh
	sh tools/test_remote_setup.sh
	python3 tools/check-hygiene.py --self-test
	python3 tools/check-hygiene.py --files

# dojo-runner, its programs and its tests, built with exactly the Rust that its Cargo.toml declares, and the
# tests run. It needs that version: rustup toolchain install VERSION --profile minimal.
runner-oldest-rust:
	v=$$(sed -n 's/^rust-version = "\(.*\)"$$/\1/p' dojo-runner/Cargo.toml) && cd dojo-runner && \
	rustup run "$$v" rustc --version | grep -F "rustc $$v " && \
	CARGO_TARGET_DIR="$${CARGO_TARGET_DIR:-target}/rust-$$v" rustup run "$$v" cargo test --locked

# The suite's one version, in every file that carries it: make version V=0.4.0
version:
	@test -n "$(V)" || { echo "usage: make version V=<version, as 1.2.3>"; exit 2; }
	python3 tools/version.py --set "$(V)"
	@# The notices keep a record of the worker's lock by its content, and the version is in the lock:
	@# the record is made again (this needs cargo), and the notices are checked against it.
	@if [ -f deshi/Cargo.lock ]; then python3 tools/notices.py --update-crates >/dev/null && python3 tools/notices.py; fi

# All four suites and their command interfaces. Offline parity needs the Pi version in the README.
test-all:
ifeq ($(shell uname -s),Linux)
	$(MAKE) linux-test linux-paste-test linux-plan-check linux-runner-check
else
	$(MAKE) test
endif
	$(MAKE) -C bocka test
	cargo test --locked --manifest-path dojo-runner/Cargo.toml
	cd deshi && python3 scripts/test.py --all-targets && cargo build --locked --bin deshi
	cd deshi && CARGO_NET_OFFLINE=true scripts/verify-pi-parity.sh --offline
	$(MAKE) contracts BOCKA="$(CURDIR)/bocka/.build/release/bocka" DESHI="$(CURDIR)/deshi/target/debug/deshi"

# The suite's own programs against a bus with no window: what one of them sends, another must take.
# Name the built programs; a missing one fails here, where in `make test` the check says it skipped.
#   make contracts BOCKA=/path/to/bocka DESHI=/path/to/deshi
contracts:
	DOJO_CONTRACT_REQUIRED=1 DOJO_CONTRACT_BOCKA="$(BOCKA)" DOJO_CONTRACT_DESHI="$(DESHI)" swift test --filter ContractTests
	DOJO_CONTRACT_BOCKA="$(BOCKA)" DESHI_BIN="$(DESHI)" python3 Tests/issue_worker.py

# What an older build of a program left is met by the newer one: a plan, a saved session.
#   make upgrade-checks BOCKA=/new/bocka OLD_BOCKA=/older/bocka DESHI=/new/deshi OLD_DESHI=/older/deshi
upgrade-checks:
	DOJO_CONTRACT_REQUIRED=1 DOJO_CONTRACT_BOCKA="$(BOCKA)" DOJO_UPGRADE_OLD_BOCKA="$(OLD_BOCKA)" \
	  DOJO_CONTRACT_DESHI="$(DESHI)" DOJO_UPGRADE_OLD_DESHI="$(OLD_DESHI)" swift test --filter UpgradeTests

# The app icon: the Ensō from packaging/make-icon.swift, rendered at every size and packed into an icns.
build/AppIcon.icns: packaging/make-icon.swift
	rm -rf build/AppIcon.iconset
	swift packaging/make-icon.swift build/AppIcon.iconset
	iconutil -c icns build/AppIcon.iconset -o $@

icon: build/AppIcon.icns

app: build build/AppIcon.icns
	cargo build --release --locked --manifest-path dojo-runner/Cargo.toml
	python3 tools/notices.py
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources/tools
	cp $(BIN) $(APP)/Contents/MacOS/
	install -m 755 dojo-runner/target/release/dojo-runner $(APP)/Contents/MacOS/dojo-runner
	codesign --force --sign "$(SIGN)" $(APP)/Contents/MacOS/dojo-runner
	cp THIRD-PARTY-NOTICES $(APP)/Contents/Resources/
	cp tools/dojo-mcp.py tools/dojo-pi.ts tools/runner-start.sh $(APP)/Contents/Resources/tools/
	cp packaging/Info.plist $(APP)/Contents/Info.plist
	cp build/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --sign "$(SIGN)" $(APP)

run: app
	open $(APP)

# A self-signed code-signing certificate named "Xyntetik Dojo" in your login keychain, made once, so
# macOS privacy remembers its answers across rebuilds. macOS asks for your password to trust it.
cert:
	@security find-identity -v -p codesigning | grep -q '"Xyntetik Dojo"' && echo "the Xyntetik Dojo certificate is already in your keychain" && exit 0; \
	tmp=$$(mktemp -d) && \
	openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Xyntetik Dojo" \
	    -addext "keyUsage=digitalSignature" -addext "extendedKeyUsage=codeSigning" \
	    -keyout "$$tmp/key.pem" -out "$$tmp/cert.pem" 2>/dev/null && \
	openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -name "Xyntetik Dojo" -inkey "$$tmp/key.pem" -in "$$tmp/cert.pem" -passout pass:dojo -out "$$tmp/dojo.p12" && \
	security import "$$tmp/dojo.p12" -k ~/Library/Keychains/login.keychain-db -P dojo -T /usr/bin/codesign >/dev/null && \
	security add-trusted-cert -r trustRoot -p codeSign -k ~/Library/Keychains/login.keychain-db "$$tmp/cert.pem" && \
	rm -rf "$$tmp" && echo "made the Xyntetik Dojo certificate; make app signs with it from now on"

# The app in /Applications, replacing the copy there.
install: app
	rm -rf /Applications/XyntetikDojo.app
	cp -R $(APP) /Applications/
	open /Applications/XyntetikDojo.app

# Launch proof without a human: one local pane runs `echo ok`, the bus answers, the app quits.
# With HOST=user@box the pane runs `echo ok` on that host over ssh instead (POSIX or Windows).
# With SHOT=file.png it also writes a picture of the window before quitting, to look at the chrome;
# PICKER=file.png adds one of the picker sheet; EMPTY=file.png one of the empty window after a quit;
# REOPENED=file.png one of a reopened pane beside an unopened saved pane, with Reopen and Dismiss.
# It runs off screen, as a copy with its own bundle identifier: a Dojo that is open stays untouched, and the
# preferences and the ~/.dojo of the installed app are neither read nor written.
SMOKE_APP := build/smoke/XyntetikDojo.app
smoke: app
	rm -rf build/smoke
	mkdir -p build/smoke
	cp -R $(APP) $(SMOKE_APP)
	/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.xyntetik.dojo.smoke' $(SMOKE_APP)/Contents/Info.plist
	codesign --force --sign "$(SIGN)" $(SMOKE_APP)
	DOJO_SMOKE=1 DOJO_SMOKE_HOST=$(HOST) DOJO_SMOKE_SHOT=$(SHOT) DOJO_SMOKE_SHOT_PICKER=$(PICKER) DOJO_SMOKE_POINTER=$(POINTER) DOJO_SMOKE_SHOT_EMPTY=$(EMPTY) DOJO_SMOKE_SHOT_REOPENED=$(REOPENED) DOJO_PORT=7799 $(SMOKE_APP)/Contents/MacOS/XyntetikDojo

# A visible copy for the README's window pictures, beside an open Dojo (D40): its own bundle identifier, its
# whole state in ~/.dojo-stage and its bus on port 7798. Its panes run with your own home and logins and the
# shim already in ~/.dojo, which it reads and never writes: no tool copy, no "dojo install", no Runner tray.
STAGE_APP := build/stage/XyntetikDojo.app
stage: app
	rm -rf build/stage
	mkdir -p build/stage
	cp -R $(APP) $(STAGE_APP)
	/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.xyntetik.dojo.stage' $(STAGE_APP)/Contents/Info.plist
	codesign --force --sign "$(SIGN)" $(STAGE_APP)
	DOJO_STAGE=1 DOJO_PORT=7798 $(STAGE_APP)/Contents/MacOS/XyntetikDojo

# Install the shim and the pi extension on a remote host (POSIX or Windows): make remote-setup HOST=user@box
remote-setup:
	@test -n "$(HOST)" || (echo "usage: make remote-setup HOST=user@box" && exit 2)
	tools/remote-setup.sh $(HOST)

# Linux (GTK 4 and VTE; see packaging/linux). The targets above are the Mac's.
# The app, as a release build. It needs Swift, and libgtk-4-dev and libvte-2.91-gtk4-dev.
linux:
	swift build -c release --product xyntetik-dojo $(SWIFT_BUILD_FLAGS)

# The core's tests and the tools' tests, as make test runs them on the Mac. The pi extension's test is left
# to the Mac: it needs node --test, which Ubuntu 26.04's own node cannot run (a symbol its library lacks).
linux-test:
	python3 tools/test-swift.py
	python3 tools/version.py --check
	python3 tools/notices.py --checkouts .build/checkouts
	python3 -m unittest discover -s tools -p 'test_*.py'
	sh tools/test_runner_start.sh
	sh tools/test_remote_setup.sh
	python3 tools/check-hygiene.py --self-test
	python3 tools/check-hygiene.py --files

# Launch proof without a human: one shell pane is sent a line and answers it, the bus serves, the app quits.
# It needs a display. With SHOT=file.png it writes a picture of the window first, and with PICKER=file.png
# one of the picker. Its state is a folder of its own and its bus is on port 7791, so a Dojo that is open
# stays untouched.
linux-smoke: linux
	DOJO_SMOKE=1 DOJO_PORT=7791 SHOT=$(SHOT) PICKER=$(PICKER) $$(swift build -c release --show-bin-path)/xyntetik-dojo

# Keys, pending edits at close and a slow plan host, under a private X server.
linux-plan-check: linux
	swift build -c release --package-path bocka --product bocka $(SWIFT_BUILD_FLAGS)
	python3 Tests/linux/window_plan_check.py $$(swift build -c release --show-bin-path)/xyntetik-dojo \
		$$(swift build -c release --package-path bocka --show-bin-path)/bocka $(if $(REQUIRED),--required,)

# The Runner tab only looks, and only when it is asked to, under a private X server. The control program it
# asks is a stand-in the check writes: no supervisor, Runner or model is started.
linux-runner-check: linux
	python3 Tests/linux/window_runner_check.py $$(swift build -c release --show-bin-path)/xyntetik-dojo $(if $(REQUIRED),--required,)

# The app in ~/.local, with a launcher for the applications menu. No root.
linux-install: linux
	sh packaging/linux/install.sh

# The Ubuntu package, build/xyntetik-dojo_<version>_<arch>.deb, with the Swift runtime inside the program:
# `sudo apt install ./build/xyntetik-dojo_*.deb` installs it with the libraries it needs. The release
# workflow builds the one on the releases page with this.
linux-deb:
	sh packaging/linux/make-deb.sh

# The suite's commands without the window, for a machine with no desktop:
# build/xyntetik-dojo-cli_linux_<machine>.tar.gz. See the script for what is in it.
linux-archive:
	sh packaging/linux/make-archive.sh

# What a release publishes for Ubuntu, in build/release, under the names it is published by (no
# version in them, so the address of the latest release's files stays the same): the package, the
# archive, and SHA256SUMS over exactly those two files, in the form `sha256sum -c` reads.
linux-release: linux-deb linux-archive
	sh packaging/linux/gather-release.sh

# The files in build/release, checked as built: unpacked into a scratch folder, never installed on
# this machine. See the script for what it checks and what only a clean container can show.
linux-release-check:
	python3 packaging/linux/release-check.py build/release $(if $(REQUIRED),--required,)

clean:
	rm -rf build .build

.PHONY: linux-paste-test
linux-paste-test:
	mkdir -p .build
	$(CC) -ffunction-sections -Wl,--gc-sections -I Sources/CDojoUI/include tools/test_linux_paste.c -o .build/test-linux-paste $$(pkg-config --cflags --libs gtk4 vte-2.91-gtk4) -lm
	xvfb-run -a env GDK_BACKEND=x11 GSK_RENDERER=cairo DOJO_TEST_DISPLAY=private .build/test-linux-paste
