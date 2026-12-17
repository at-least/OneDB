# What `gate test --all` runs in on Linux (OneGate's README, "The container of a full run"); `gate test` runs on the
# machine. curl is OneGate's, by which it fetches its pinned tools, and scripts/upstream-check.sh's, with git and
# python3; openssl is the vendored check's, which compares the SQLite files with NOTICE's SHA-256 lines.
FROM swift:6.4.3-trixie
RUN apt-get update -q && apt-get install -qy --no-install-recommends ca-certificates curl git openssl python3 \
    && rm -rf /var/lib/apt/lists/*
