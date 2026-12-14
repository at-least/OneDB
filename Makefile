# Every command run on the whole repository, on lab and on the mini: `gate` builds Gate's program and runs it.
.PHONY: test format

# the gate, needing the network: make test before each commit, make test all=1 as AGENTS.md says
test:
	gate test $(if $(all),--all)

# rewrites the layout of every Swift file
format:
	gate format
