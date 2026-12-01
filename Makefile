# Everything Android Explorer needs, from the command line.
#
# `make` on its own lists every target, which is the only documentation of this file that
# cannot go stale.

APP := build/Android Explorer.app

.DEFAULT_GOAL := help
.PHONY: help build release dmg test probe run install icon version bump clean

help: ## list every target
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  make %-10s %s\n", $$1, $$2}'

build: ## Debug build, a compile check
	swift build

release: ## universal Release build, packaged as build/Android Explorer.app
	@Scripts/build_app.sh

# The release workflow runs exactly this.
dmg: release ## Release build packaged as build/AndroidExplorer-<version>.dmg
	@Scripts/make_dmg.sh "$(APP)" build

test: ## run the unit tests (no device needed)
	swift test

# Writes a scratch folder on the device and deletes it again.
probe: ## round-trip check against the connected device
	swift build --product mtp-probe
	.build/debug/mtp-probe

run: release ## build Release, then launch it (quits a running copy first)
	-@pkill -TERM -x AndroidExplorer; sleep 1
	open "$(APP)"

install: release ## copy the app to ~/Applications
	@mkdir -p ~/Applications
	rm -rf ~/Applications/"Android Explorer.app"
	cp -R "$(APP)" ~/Applications/

# Assets/Logo.svg is the same drawing; change both together.
icon: ## redraw Assets/AppIcon.icns from Scripts/make_icon.swift
	@rm -rf build/AppIcon.iconset && mkdir -p build
	swift Scripts/make_icon.swift build/AppIcon.iconset
	iconutil -c icns build/AppIcon.iconset -o Assets/AppIcon.icns

version: ## print the app's version
	@cat VERSION

bump: ## raise the version (PART=minor|major, default patch)
	@old=$$(cat VERSION); \
	new=$$(echo $$old | awk -F. -v part="$(PART)" '{ if (part == "major") { $$1++; $$2 = 0; $$3 = 0 } \
		else if (part == "minor") { $$2++; $$3 = 0 } else { $$3++ }; print $$1 "." $$2 "." $$3 }'); \
	echo $$new > VERSION; echo "$$old -> $$new"

clean: ## delete build products
	rm -rf build .build
