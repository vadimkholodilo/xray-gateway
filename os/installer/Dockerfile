# Toolchain for repacking the Debian ISO on non-Linux hosts (e.g. macOS).
# Built and used automatically by os/build-iso.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        xorriso cpio gzip curl ca-certificates gnupg dirmngr whois \
 && rm -rf /var/lib/apt/lists/*
