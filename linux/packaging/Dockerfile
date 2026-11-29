# Build environment for Ferry's Linux release.
#
# Ubuntu 22.04 ships glibc 2.35. A binary only runs on systems whose glibc is
# at least as new as the one it was built against, so building here instead of
# on a rolling distro lets the packages run on Ubuntu 22.04+, Debian 12+,
# Fedora 36+, Linux Mint 21+, openSUSE Tumbleweed, Arch and so on.
#
# The Flutter SDK and pub cache are mounted from the host (see build.sh), so
# this image only holds the native toolchain.
FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git unzip xz-utils zip file \
      clang cmake ninja-build pkg-config libstdc++-12-dev \
      libgtk-3-dev libsecret-1-dev liblzma-dev \
 && rm -rf /var/lib/apt/lists/*
