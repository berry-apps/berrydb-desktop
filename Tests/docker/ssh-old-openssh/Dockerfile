# sshd of OpenSSH 6.6.1p1, older than 7.2: it sends no server-sig-algs and
# verifies an RSA key's sign-in signature only as SHA-1 ssh-rsa, and signs
# with an RSA host key only as ssh-rsa. The base is the official
# ubuntu:14.04 image, pinned by the digest of its multi-platform index, and
# the package comes from the official Ubuntu archive the image's own
# sources.list names, at the version trusty-updates and trusty-security
# list. apt checks it against the archive's signed Release files. Built and
# run on arm64 with Docker 29.8.2, where that archive is ports.ubuntu.com.
FROM ubuntu:14.04@sha256:64483f3496c1373bfd55348e88694d1c4d0c9b660dee6bfef5e12f43b9933b30
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server=1:6.6p1-2ubuntu2.13 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --shell /bin/sh berry \
    && usermod --password '*' berry \
    && mkdir -p /var/run/sshd
