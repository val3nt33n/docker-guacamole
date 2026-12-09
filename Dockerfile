# Dockerfile for Apache Guacamole 1.6.0 with H.264 RDP codec support and PostgreSQL 17
# Based on https://github.com/abesnier/docker-guacamole (forked from oznu/docker-guacamole)
#
# Key additions over upstream abesnier/docker-guacamole:
#   - Compiles FreeRDP 2.11.8 from source with FFmpeg H.264 decoding enabled
#     (WITH_FFMPEG=ON, WITH_DSP_FFMPEG=ON, WITH_SWSCALE=ON -> WITH_GFX_H264=ON),
#     since Ubuntu Jammy's packaged libfreerdp2 is built with WITH_GFX_H264=OFF.
#   - Patches guacamole-server 1.6.0 (src/protocols/rdp/settings.c) to offer
#     H.264 / AVC444 / AVC444v2 within the RDP Graphics Pipeline when FreeRDP
#     can decode H.264.
#   - Defaults to Guacamole 1.6.0 and PostgreSQL 17 (with in-place PG upgrade support).

ARG GUAC_VER=1.6.0
ARG TOMCAT_VER=9.0.124
ARG UBUNTU_VER=jammy
ARG POSTGREJDBC_VER=42.7.15
ARG S6OVERLAY_VER=3.2.3.2
ARG FREERDP_VER=2.11.8
ARG PG_VERSION=17

# ---------------------------------------------------------------------------
# Stage 1: toolchain — shared build tools and -dev libraries
# ---------------------------------------------------------------------------
FROM library/tomcat:${TOMCAT_VER}-jre11-temurin-${UBUNTU_VER} AS toolchain

ARG UBUNTU_VER
ENV DEBIAN_FRONTEND=noninteractive

RUN set -xe \
  && apt-get update \
  && apt-get upgrade -y \
  && apt-get install -y --no-install-recommends \
    autoconf \
    automake \
    ca-certificates \
    cmake \
    curl \
    g++ \
    gcc \
    ghostscript \
    git \
    libavcodec-dev \
    libavformat-dev \
    libavutil-dev \
    libcairo2-dev \
    libicu-dev \
    libjpeg-dev \
    libjpeg-turbo8-dev \
    libkrb5-dev \
    libossp-uuid-dev \
    libpango1.0-dev \
    libpng-dev \
    libpulse-dev \
    libssh2-1-dev \
    libssl-dev \
    libswresample-dev \
    libswscale-dev \
    libtelnet-dev \
    libtool-bin \
    libvncserver-dev \
    libvorbis-dev \
    libwebp-dev \
    libwebsockets-dev \
    make \
    ninja-build \
    patch \
    pkg-config \
    xmlstarlet \
    zlib1g-dev \
  && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Stage 2: freerdp-builder — compile FreeRDP 2.x from source with FFmpeg H.264
# ---------------------------------------------------------------------------
FROM toolchain AS freerdp-builder

ARG FREERDP_VER

RUN set -xe \
  && mkdir -p /src/freerdp \
  && curl -fsSL "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/${FREERDP_VER}.tar.gz" \
    | tar -xz --strip-components=1 -C /src/freerdp \
  && cmake -S /src/freerdp -B /src/freerdp-build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_SHARED_LIBS=ON \
    -DBUILD_TESTING=OFF \
    -DBUILTIN_CHANNELS=ON \
    -DCHANNEL_URBDRC=OFF \
    -DWITH_CLIENT=ON \
    -DWITH_CHANNELS=ON \
    -DWITH_CLIENT_CHANNELS=ON \
    -DWITH_CLIENT_COMMON=ON \
    -DWITH_FFMPEG=ON \
    -DWITH_DSP_FFMPEG=ON \
    -DWITH_SWSCALE=ON \
    -DWITH_JPEG=ON \
    -DWITH_OPENSSL=ON \
    -DWITH_PULSE=ON \
    -DWITH_ICU=ON \
    -DWITH_ZLIB=ON \
    -DWITH_ALSA=OFF \
    -DWITH_CUPS=OFF \
    -DWITH_MANPAGES=OFF \
    -DWITH_PCSC=OFF \
    -DWITH_SAMPLE=OFF \
    -DWITH_SERVER=OFF \
    -DWITH_SHADOW=OFF \
    -DWITH_WAYLAND=OFF \
    -DWITH_X11=OFF \
  && cmake --build /src/freerdp-build --parallel "$(getconf _NPROCESSORS_ONLN)" \
  && cmake --install /src/freerdp-build \
  && ldconfig \
  && rm -rf /src/freerdp /src/freerdp-build

# Compile-time verification that FreeRDP actually supports H.264 decoding
RUN set -xe \
  && printf '%s\n' \
    '#include <stdio.h>' \
    '#include <string.h>' \
    '#include <freerdp/freerdp.h>' \
    '#include <freerdp/codec/h264.h>' \
    'int main(void) {' \
    '    const char* cfg = freerdp_get_build_config();' \
    '    if (!strstr(cfg, "WITH_GFX_H264=ON") || (!strstr(cfg, "WITH_FFMPEG=TRUE") && !strstr(cfg, "WITH_FFMPEG=ON"))) {' \
    '        fprintf(stderr, "Missing H.264/FFmpeg in FreeRDP build config:\n%s\n", cfg);' \
    '        return 1;' \
    '    }' \
    '    H264_CONTEXT* ctx = h264_context_new(FALSE);' \
    '    if (!ctx) {' \
    '        fprintf(stderr, "h264_context_new(FALSE) returned NULL\n");' \
    '        return 2;' \
    '    }' \
    '    h264_context_free(ctx);' \
    '    printf("FreeRDP H.264 decoder verified OK (WITH_GFX_H264=ON, WITH_FFMPEG=TRUE)\n");' \
    '    return 0;' \
    '}' > /tmp/verify_h264.c \
  && PKG_CONFIG_PATH=/usr/local/lib/pkgconfig gcc /tmp/verify_h264.c \
    $(PKG_CONFIG_PATH=/usr/local/lib/pkgconfig pkg-config --cflags --libs freerdp2 winpr2) \
    -o /tmp/verify_h264 \
  && /tmp/verify_h264 \
  && rm -f /tmp/verify_h264.c /tmp/verify_h264

# ---------------------------------------------------------------------------
# Stage 3: builder — compile guacamole-server 1.6.0 (with H.264 patch) & fetch client
# ---------------------------------------------------------------------------
FROM freerdp-builder AS builder

ARG GUAC_VER
ARG POSTGREJDBC_VER
ARG BUILDARCH
ARG TARGETARCH

ENV GUACAMOLE_HOME=/app/guacamole \
  GUAC_DOWN_PATH=https://dlcdn.apache.org/guacamole \
  POSTGREJDBC_VER=${POSTGREJDBC_VER} \
  PKG_CONFIG_PATH=/usr/local/lib/pkgconfig

COPY patches/guacamole-server-1.6.0-h264.patch /tmp/guacamole-server-1.6.0-h264.patch

RUN set -xe \
  && mkdir -p /src/client ${GUACAMOLE_HOME}/lib ${GUACAMOLE_HOME}/extensions ${GUACAMOLE_HOME}/extensions-available \
  # Download guacamole-server source & client/extensions binaries
  && cd /src \
  && curl -fsSLO "${GUAC_DOWN_PATH}/${GUAC_VER}/source/guacamole-server-${GUAC_VER}.tar.gz" \
  && tar -xzf "guacamole-server-${GUAC_VER}.tar.gz" \
  && mv "guacamole-server-${GUAC_VER}" /src/guacamole-server \
  && rm -f "guacamole-server-${GUAC_VER}.tar.gz" \
  # Apply H.264 Graphics Pipeline patch
  && cd /src/guacamole-server \
  && patch -p1 < /tmp/guacamole-server-1.6.0-h264.patch \
  && rm -f /tmp/guacamole-server-1.6.0-h264.patch \
  # Build and install guacamole-server
  && autoreconf -fi \
  && ./configure \
    --prefix=/usr/local \
    --with-freerdp-plugin-dir=/usr/local/lib/freerdp2 \
    --enable-allow-freerdp-snapshots \
    || { tail -n 80 config.log; exit 1; } \
  && JOBS=$(getconf _NPROCESSORS_ONLN) \
  && if [ "$BUILDARCH" != "$TARGETARCH" ]; then JOBS=2; fi \
  && make -j"${JOBS}" \
  && make install \
  && ldconfig \
  # Verify RDP plugin was built and links against our /usr/local H.264-enabled FreeRDP
  && test -f /usr/local/lib/libguac-client-rdp.so \
  && ldd /usr/local/lib/libguac-client-rdp.so | grep -q '/usr/local/lib/libfreerdp2.so' \
  && cd / && rm -rf /src/guacamole-server \
  # Download guacamole-client webapp, PostgreSQL JDBC driver, and extensions
  && cd /src/client \
  && curl -fsSLo ROOT.war "${GUAC_DOWN_PATH}/${GUAC_VER}/binary/guacamole-${GUAC_VER}.war" \
  && rm -rf "${CATALINA_HOME}/webapps/ROOT" \
  && cp ROOT.war "${CATALINA_HOME}/webapps/ROOT.war" \
  && curl -fsSLo "${GUACAMOLE_HOME}/lib/postgresql-${POSTGREJDBC_VER}.jar" \
    "https://jdbc.postgresql.org/download/postgresql-${POSTGREJDBC_VER}.jar" \
  && curl -fsSLO "${GUAC_DOWN_PATH}/${GUAC_VER}/binary/guacamole-auth-jdbc-${GUAC_VER}.tar.gz" \
  && tar -xzf "guacamole-auth-jdbc-${GUAC_VER}.tar.gz" \
  && cp -R "guacamole-auth-jdbc-${GUAC_VER}/postgresql/guacamole-auth-jdbc-postgresql-${GUAC_VER}.jar" "${GUACAMOLE_HOME}/extensions/" \
  && cp -R "guacamole-auth-jdbc-${GUAC_VER}/postgresql/schema" "${GUACAMOLE_HOME}/" \
  && rm -rf "guacamole-auth-jdbc-${GUAC_VER}" "guacamole-auth-jdbc-${GUAC_VER}.tar.gz" \
  && for i in auth-ban auth-duo auth-header auth-json auth-ldap auth-quickconnect auth-restrict auth-totp display-statistics history-recording-storage; do \
    curl -fsSLO "${GUAC_DOWN_PATH}/${GUAC_VER}/binary/guacamole-${i}-${GUAC_VER}.tar.gz" \
    && tar -xzf "guacamole-${i}-${GUAC_VER}.tar.gz" \
    && cp "guacamole-${i}-${GUAC_VER}/guacamole-${i}-${GUAC_VER}.jar" "${GUACAMOLE_HOME}/extensions-available/" \
    && rm -rf "guacamole-${i}-${GUAC_VER}" "guacamole-${i}-${GUAC_VER}.tar.gz"; \
  done \
  && curl -fsSLO "${GUAC_DOWN_PATH}/${GUAC_VER}/binary/guacamole-auth-sso-${GUAC_VER}.tar.gz" \
  && tar -xzf "guacamole-auth-sso-${GUAC_VER}.tar.gz" \
  && for i in cas openid saml ssl; do \
    cp "guacamole-auth-sso-${GUAC_VER}/${i}/guacamole-auth-sso-${i}-${GUAC_VER}.jar" "${GUACAMOLE_HOME}/extensions-available/"; \
  done \
  && rm -rf "guacamole-auth-sso-${GUAC_VER}" "guacamole-auth-sso-${GUAC_VER}.tar.gz" \
  && curl -fsSLO "${GUAC_DOWN_PATH}/${GUAC_VER}/binary/guacamole-vault-${GUAC_VER}.tar.gz" \
  && tar -xzf "guacamole-vault-${GUAC_VER}.tar.gz" \
  && cp "guacamole-vault-${GUAC_VER}/ksm/guacamole-vault-ksm-${GUAC_VER}.jar" "${GUACAMOLE_HOME}/extensions-available/" \
  && rm -rf "guacamole-vault-${GUAC_VER}" "guacamole-vault-${GUAC_VER}.tar.gz" \
  && cd / && rm -rf /src/client \
  # Stage compiled guacd, tools, FreeRDP 2.11.8 libs, and plugins into /out
  && FRDP_PLUGINS=$(find /usr -xdev -type f \( -name 'libguac-common-svc-client.so' -o -name 'libguacai-client.so' \)) \
  && test -n "$FRDP_PLUGINS" \
  && mkdir -p /out \
  && cp -a --parents /usr/local/sbin/guacd /usr/local/lib $FRDP_PLUGINS /out/ \
  && for bin in /usr/local/bin/guacenc /usr/local/bin/guaclog; do \
    if [ -x "$bin" ]; then cp -a --parents "$bin" /out/; fi; \
  done \
  # Harvest apt-owned runtime shared library dependencies for guacd + FreeRDP
  && ( find /usr/local/sbin/guacd /usr/local/bin /usr/local/lib $FRDP_PLUGINS -type f \( -name '*.so*' -o -perm -u+x \) -print0 2>/dev/null \
    | xargs -0 -r ldd 2>/dev/null \
    | awk '/=>/{print $3} /^[[:space:]]*\//{print $1}' \
    | grep -v '^/usr/local/' \
    | while read -r lib; do readlink -f "$lib"; done \
    | sort -u \
    | xargs -r dpkg -S 2>/dev/null \
    | cut -d: -f1 \
    | sort -u > /runtime-packages.txt ) \
  && cat /runtime-packages.txt

# ---------------------------------------------------------------------------
# Stage 4: runtime — Tomcat 9 + PostgreSQL 17 + H.264-enabled guacd/FreeRDP
# ---------------------------------------------------------------------------
FROM library/tomcat:${TOMCAT_VER}-jre11-temurin-${UBUNTU_VER}

ARG GUAC_VER=1.6.0
ARG S6OVERLAY_VER=3.2.3.2
ARG PG_VERSION=17

ENV DEBIAN_FRONTEND=noninteractive \
  GUACAMOLE_HOME=/app/guacamole \
  PGDATA=/config/postgres \
  POSTGRES_USER=guacamole \
  POSTGRES_DB=guacamole_db \
  S6OVERLAY_VER=${S6OVERLAY_VER} \
  GUAC_VER=${GUAC_VER} \
  PG_MAJOR=${PG_VERSION} \
  PATH=/usr/lib/postgresql/${PG_VERSION}/bin:$PATH

COPY --from=builder /runtime-packages.txt /tmp/runtime-packages.txt

RUN set -xe \
  && apt-get update \
  && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    fonts-dejavu-core \
    ghostscript \
    gnupg2 \
    lsb-release \
    xmlstarlet \
    xz-utils \
  # Add PGDG apt repo and install PostgreSQL 17 + harvested runtime libs
  && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/postgresql.gpg \
  && echo "deb http://apt.postgresql.org/pub/repos/apt/ $(lsb_release -cs)-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
  && apt-get update \
  && apt-get install -y --no-install-recommends \
    "postgresql-${PG_MAJOR}" \
    $(cat /tmp/runtime-packages.txt) \
  && rm -f /tmp/runtime-packages.txt \
  # Install s6-overlay
  && cd /tmp \
  && ARCH="$(uname -m)" \
  && case "$ARCH" in \
    x86_64) S6_ARCH="x86_64" ;; \
    aarch64|arm64) S6_ARCH="aarch64" ;; \
    armv7l|armhf) S6_ARCH="armhf" ;; \
    *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;; \
  esac \
  && curl -OfsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6OVERLAY_VER}/s6-overlay-noarch.tar.xz" \
  && curl -OfsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6OVERLAY_VER}/s6-overlay-${S6_ARCH}.tar.xz" \
  && curl -OfsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6OVERLAY_VER}/s6-overlay-symlinks-noarch.tar.xz" \
  && curl -OfsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6OVERLAY_VER}/syslogd-overlay-noarch.tar.xz" \
  && tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz \
  && tar -C / -Jxpf "/tmp/s6-overlay-${S6_ARCH}.tar.xz" \
  && tar -C / -Jxpf /tmp/s6-overlay-symlinks-noarch.tar.xz \
  && tar -C / -Jxpf /tmp/syslogd-overlay-noarch.tar.xz \
  && rm -rf /tmp/*.tar.xz \
  && apt-get purge -y gnupg2 lsb-release xz-utils \
  && apt-get autoremove --purge -y \
  && apt-get clean -y \
  && rm -rf /var/lib/apt/lists/*

# Copy compiled guacd, tools, FreeRDP 2.11.8 (with H.264), and plugins
COPY --from=builder /out/ /
RUN ldconfig \
  # Verify zero missing shared libraries in runtime stage
  && ! ldd /usr/local/sbin/guacd /usr/local/lib/libguac-client-*.so /usr/local/lib/libfreerdp2.so.2 /usr/local/lib/freerdp2/*.so | grep -q 'not found'

# Install guacamole-client webapp
RUN rm -rf "${CATALINA_HOME}/webapps/ROOT"
COPY --from=builder "${CATALINA_HOME}/webapps/ROOT.war" "${CATALINA_HOME}/webapps/ROOT.war"

# Install guacamole-client extensions, JDBC driver, and PostgreSQL schema
COPY --from=builder /app/guacamole "${GUACAMOLE_HOME}"

ENV GUACAMOLE_HOME=/config/guacamole \
  GUACD_LOG_LEVEL=info \
  S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
  S6_BEHAVIOUR_IF_STAGE2_FAILS=2

COPY root_upgrade /
RUN chmod +x /etc/cont-init.d/* /etc/services.d/*/run

LABEL org.opencontainers.image.source="https://github.com/val3nt33n/docker-guacamole" \
  org.opencontainers.image.description="Apache Guacamole 1.6.0 with H.264 RDP codec support (FreeRDP 2.11.8/FFmpeg) and PostgreSQL 17"

WORKDIR /config

EXPOSE 8080

ENTRYPOINT [ "/init" ]

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD curl -fsS http://localhost:8080/ >/dev/null || exit 1
