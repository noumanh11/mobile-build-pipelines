# Android toolchain: JDK, Android SDK and NDK, Node, npm and pnpm. Tools only.
#
# No sources are copied in, so an application change never invalidates a layer. The app's
# repository is mounted read-only at /src when the build runs, and build.sh does the work in
# `docker run`, not here. Built and tagged by build.ps1 with a hash of this folder and of
# "docker.buildArgs", so an unchanged toolchain is never rebuilt.
#
# Every version is pinned, and every ARG below can be overridden from pipeline.config.json,
# "docker.buildArgs". The defaults are for Expo SDK 58 (React Native 0.88); README.md, "Moving to
# another Expo SDK", says where each number comes from.
#
#   JDK 17          React Native 0.88's Gradle plugin declares kotlin { jvmToolchain(17) } and
#                   ReactAndroid compiles to Java 17; AGP 9 requires 17 or newer. Not newer: JDK 24+
#                   prints a restricted-method warning on stderr that AGP's prefab step treated as
#                   failure on the previous toolchain, and nothing needs it.
#   NDK, CMake      node_modules/react-native/gradle/libs.versions.toml (ndkVersion 27.1.12297006)
#                   and ReactAndroid/build.gradle.kts (cmakeVersion default 3.30.5). Gradle refuses
#                   near neighbours. 3.22.1 as well: AGP's default for libraries that pin none.
#   platform 37.0   compileSdk 37, written "android-37.0" by Gradle (minor-versioned), from the same catalog and Expo's generated android/build.gradle.
#   build-tools     37.0.0 for the app module (the catalog's buildTools); 36.0.0 for library modules
#                   that do not set their own.
#   pnpm            build.ps1 passes the version in the project's packageManager field; the default
#                   is for a project that names none.

ARG NODE_IMAGE=node:22.23.3-bookworm-slim
ARG JDK_IMAGE=eclipse-temurin:17.0.20_8-jdk-noble

FROM ${NODE_IMAGE} AS node

FROM ${JDK_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates ccache curl rsync unzip \
 && rm -rf /var/lib/apt/lists/*

# Android command-line tools, verified against the checksum Google publishes in
# https://dl.google.com/android/repository/repository2-3.xml (cmdline-tools 23.0).
ENV ANDROID_HOME=/opt/android-sdk \
    ANDROID_SDK_ROOT=/opt/android-sdk
ENV PATH=${PATH}:/opt/android-sdk/cmdline-tools/latest/bin
ARG CMDLINE_TOOLS_BUILD=16111833
ARG CMDLINE_TOOLS_SHA1=e025545c62a8e64c7559119566a569fb1dec5f60
RUN curl -fsSL -o /tmp/cmdline-tools.zip \
      "https://dl.google.com/android/repository/commandlinetools-linux-${CMDLINE_TOOLS_BUILD}_latest.zip" \
 && echo "${CMDLINE_TOOLS_SHA1}  /tmp/cmdline-tools.zip" | sha1sum -c - \
 && mkdir -p "${ANDROID_HOME}/cmdline-tools" \
 && unzip -q /tmp/cmdline-tools.zip -d /tmp/clt \
 && mv /tmp/clt/cmdline-tools "${ANDROID_HOME}/cmdline-tools/latest" \
 && rm -rf /tmp/cmdline-tools.zip /tmp/clt \
 && yes | sdkmanager --licenses > /dev/null

# The NDK is ~2 GB and changes only with a React Native upgrade, so it gets its own early layer.
ARG NDK_VERSION=27.1.12297006
ARG CMAKE_VERSION=3.30.5
# AGP's default, used by native libraries that do not pin one (react-native-nitro-modules, which
# react-native-mmkv needs). React Native itself uses CMAKE_VERSION above.
ARG CMAKE_DEFAULT_VERSION=3.22.1
RUN sdkmanager --install "ndk;${NDK_VERSION}" "cmake;${CMAKE_VERSION}" "cmake;${CMAKE_DEFAULT_VERSION}" > /dev/null \
 && test -d "${ANDROID_HOME}/ndk/${NDK_VERSION}" \
 && test -x "${ANDROID_HOME}/cmake/${CMAKE_VERSION}/bin/cmake" \
 && test -x "${ANDROID_HOME}/cmake/${CMAKE_DEFAULT_VERSION}/bin/cmake"

ARG PLATFORM=android-37.0
ARG BUILD_TOOLS="37.0.0 36.0.0"
RUN set -e; pkgs="platforms;${PLATFORM}"; \
    for v in ${BUILD_TOOLS}; do pkgs="$pkgs build-tools;$v"; done; \
    sdkmanager --install $pkgs > /dev/null; \
    sdkmanager --list_installed | sed -n '/^Installed packages:/,$p'

# Node from the official image rather than an apt repository.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=node /usr/local/include/node /usr/local/include/node
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx \
 && ln -s ../lib/node_modules/corepack/dist/corepack.js /usr/local/bin/corepack \
 && node --version && npm --version

# pnpm, baked in and then cut off from the network, so the build cannot quietly fetch a version
# package.json does not pin. build.sh checks the two agree.
ARG PNPM_VERSION=9.12.0
ENV COREPACK_HOME=/opt/corepack \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN corepack enable pnpm \
 && corepack prepare "pnpm@${PNPM_VERSION}" --activate \
 && pnpm --version
ENV COREPACK_ENABLE_NETWORK=0

# Non-interactive, no telemetry, every cache on a named volume under /cache.
#
# NDK_CCACHE serves ndk-build. React Native's native code builds through CMake, which reads the
# compiler launcher from CMAKE_<LANG>_COMPILER_LAUNCHER, so both are set.
ENV CI=1 \
    EXPO_NO_TELEMETRY=1 \
    EXPO_NO_GIT_STATUS=1 \
    NEXT_TELEMETRY_DISABLED=1 \
    DO_NOT_TRACK=1 \
    npm_config_update_notifier=false \
    GRADLE_USER_HOME=/cache/gradle \
    CCACHE_DIR=/cache/ccache \
    CCACHE_MAXSIZE=5G \
    NDK_CCACHE=/usr/bin/ccache \
    CMAKE_C_COMPILER_LAUNCHER=ccache \
    CMAKE_CXX_COMPILER_LAUNCHER=ccache

# The scripts change most often, so they come last. CR is stripped in case a Windows checkout
# converted them: a CRLF shebang fails as "no such file or directory".
COPY lib.sh pretty.js /opt/mobile-build/
COPY build.sh /usr/local/bin/mb-build
RUN sed -i 's/\r$//' /opt/mobile-build/lib.sh /opt/mobile-build/pretty.js /usr/local/bin/mb-build \
 && chmod 0755 /usr/local/bin/mb-build

WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/mb-build"]
