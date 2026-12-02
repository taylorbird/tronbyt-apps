# tbird-calendar companion: pixlet + curl + jq + one shell loop.
# Build from the repo root:  docker build -f apps/tbird_calendar/docker/Dockerfile -t tbirdcalendar .
FROM debian:bookworm-slim

# Tronbyt's pixlet fork (the one tronbyt-server itself renders with).
ARG PIXLET_VERSION=0.55.1
# Set by BuildKit: arm64 on a Raspberry Pi, amd64 on a PC.
ARG TARGETARCH

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq tzdata \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    url="https://github.com/tronbyt/pixlet/releases/download/v${PIXLET_VERSION}/pixlet_v${PIXLET_VERSION}_linux-${TARGETARCH}.tar.gz"; \
    curl -fsSL "$url" | tar -xz -C /usr/local/bin pixlet; \
    pixlet version

WORKDIR /app
COPY apps/tbird_calendar/tbird_calendar.star ./tbird_calendar.star
COPY apps/tbird_calendar/docker/companion.sh ./companion.sh

# Fail the build, not the deploy: the parser self-test, a normal render, and an
# alert-mode render that must produce a frame.
RUN chmod +x companion.sh \
    && sh -n companion.sh \
    && pixlet render tbird_calendar.star self_test=true dev_mock=agenda -o /tmp/agenda.webp \
    && test -s /tmp/agenda.webp \
    && pixlet render tbird_calendar.star dev_mock=urgent mode=alert -o /tmp/alert.webp \
    && test -s /tmp/alert.webp \
    && rm /tmp/*.webp

ENV PIXLET_BIN=/usr/local/bin/pixlet
CMD ["/app/companion.sh"]
