# Every command run on the whole repository, on lab and on the mini. The gate's logic is Swift, Gate's `gate`.
.PHONY: test format gate

export PATH := $(HOME)/.local/share/swiftly/bin:$(PATH)
package = --package-path Gate

# the gate, needing the network: make test before each commit, make test all=1 as AGENTS.md says. What runs the
# steps is tested before it is trusted with them
test: gate
	swift test $(package)
	Gate/.build/debug/gate $(if $(all),--all)

# rewrites the layout of every Swift file
format: gate
	Gate/.build/debug/gate format

gate:
	swift build $(package) --product gate
