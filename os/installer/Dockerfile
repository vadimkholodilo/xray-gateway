# Toolchain for building the installer ISO (repack-iso.sh) and hashing the
# admin password (mkpasswd). Built and used automatically by os/build-iso.sh,
# identically on macOS and Linux.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        xorriso cpio gzip curl ca-certificates gnupg whois dosfstools mtools \
 && rm -rf /var/lib/apt/lists/*
