# iOS toolchain: Node, npm, pnpm, EAS CLI and the Linux tools that read an iOS app. Tools only.
#
# Xcode runs only on macOS, and Apple's licence allows macOS only on Apple hardware, so no container
# compiles an iOS binary. This image does everything else: it checks the iOS project and
# bundle locally, sends the compile to an EAS macOS worker, downloads the result and proves what it
# is. No sources are copied in; the app's repository is mounted read-only at /src and build.sh does
# the work in `docker run`. Built and tagged by build.ps1 with a hash of this folder and of
# "docker.buildArgs", so an unchanged toolchain is never rebuilt.
#
#   Node 22    the same as "node" in the app's eas.json, so both ends run the same version.
#   pnpm       build.ps1 passes the version in the project's packageManager field; the default is
#              for a project that names none.
#   eas-cli    tools/package-lock.json, installed with npm ci: every one of its packages is checked
#              against the integrity hash in the lockfile. Must equal cli.version in the app's
#              eas.json; build.sh fails if they disagree.
#   rcodesign  apple-codesign 0.29.0 (github.com/indygreg/apple-platform-rs), the one tool that
#              reads an Apple code signature on Linux. Checked against the SHA-256 its release
#              publishes.
#   python3    plistlib reads binary and XML property lists (Info.plist, provisioning profiles).
#   openssl    unwraps the CMS envelope of embedded.mobileprovision.

ARG NODE_IMAGE=node:22.23.3-bookworm-slim
FROM ${NODE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl file openssl python3 rsync unzip \
 && rm -rf /var/lib/apt/lists/*

# rcodesign, per architecture, each archive checked before it is unpacked.
ARG RCODESIGN_VERSION=0.29.0
ARG RCODESIGN_SHA256_X86_64=dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002
ARG RCODESIGN_SHA256_AARCH64=4af92c87ddf52f5f2d1258a3b4e56c7dcb8f1b2468df744976c5f139e031961f
RUN set -e; \
    case "$(uname -m)" in \
      x86_64) arch=x86_64; sha="${RCODESIGN_SHA256_X86_64}" ;; \
      aarch64) arch=aarch64; sha="${RCODESIGN_SHA256_AARCH64}" ;; \
      *) echo "no rcodesign build for $(uname -m)" >&2; exit 1 ;; \
    esac; \
    name="apple-codesign-${RCODESIGN_VERSION}-${arch}-unknown-linux-musl"; \
    curl -fsSL -o /tmp/rcodesign.tar.gz \
      "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F${RCODESIGN_VERSION}/${name}.tar.gz"; \
    echo "${sha}  /tmp/rcodesign.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/rcodesign.tar.gz -C /tmp; \
    install -m 0755 "/tmp/${name}/rcodesign" /usr/local/bin/rcodesign; \
    rm -rf /tmp/rcodesign.tar.gz "/tmp/${name}"; \
    rcodesign --version

# pnpm, baked in and then cut off from the network, so the build cannot quietly fetch a version
# package.json does not pin.
ARG PNPM_VERSION=9.12.0
ENV COREPACK_HOME=/opt/corepack \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN corepack enable pnpm \
 && corepack prepare "pnpm@${PNPM_VERSION}" --activate \
 && pnpm --version
ENV COREPACK_ENABLE_NETWORK=0

# EAS CLI from the integrity-locked manifest. eas-cli has no install scripts; --ignore-scripts makes
# sure none of its dependencies runs one either.
COPY tools/package.json tools/package-lock.json /opt/eas/
RUN npm ci --prefix /opt/eas --omit=dev --ignore-scripts --no-audit --no-fund \
 && ln -s /opt/eas/node_modules/.bin/eas /usr/local/bin/eas \
 && eas --version

# Non-interactive and quiet. EAS_NO_VCS: the workspace is an rsync copy without .git, so EAS packs
# /workspace (EAS_PROJECT_ROOT) filtered by the repository's .easignore instead of asking git.
# TINI_KILL_PROCESS_GROUP: docker run --init's tini passes Ctrl+C and docker stop to every process,
# not only the first, so eas.js hears it and cancels the cloud build.
ENV CI=1 \
    TINI_KILL_PROCESS_GROUP=1 \
    EXPO_NO_TELEMETRY=1 \
    EXPO_NO_GIT_STATUS=1 \
    DISABLE_EAS_ANALYTICS=1 \
    DO_NOT_TRACK=1 \
    EAS_NO_VCS=1 \
    EAS_PROJECT_ROOT=/workspace \
    npm_config_update_notifier=false

# The scripts change most often, so they come last. CR is stripped in case a Windows checkout
# converted them: a CRLF shebang fails as "no such file or directory".
COPY lib.sh pretty.js plist.py eas.js verify.sh /opt/mobile-build/
COPY build.sh /usr/local/bin/mb-build
COPY selftest.sh /usr/local/bin/mb-selftest
COPY fake-eas /opt/mobile-build/fake-eas/eas
RUN sed -i 's/\r$//' /opt/mobile-build/lib.sh /opt/mobile-build/pretty.js /opt/mobile-build/plist.py \
      /opt/mobile-build/eas.js /opt/mobile-build/verify.sh /opt/mobile-build/fake-eas/eas \
      /usr/local/bin/mb-build /usr/local/bin/mb-selftest \
 && chmod 0755 /usr/local/bin/mb-build /usr/local/bin/mb-selftest /opt/mobile-build/fake-eas/eas

WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/mb-build"]
