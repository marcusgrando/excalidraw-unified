# =============================================================================
# Excalidraw Unified - Single image with Frontend + Room + Nginx
# =============================================================================

# -----------------------------------------------------------------------------
# Versions. Everything this image installs directly is pinned here.
# Alpine keeps only the newest build of each package, so the build fails when a
# pinned Alpine version is replaced. Update the number here when that happens.
# -----------------------------------------------------------------------------
ARG NODE_VERSION=26.15.1
ARG ALPINE_VERSION=3.25

# Commits instead of tags, because a tag can be moved to different code.
# v0.18.1
ARG EXCALIDRAW_REF=a2ec2889babf7d2295469c6d90ebe77fae57df84
# excalidraw-room publishes no tags. This is master as of 2023-12-15.
ARG EXCALIDRAW_ROOM_REF=03ff435860b508d7cd9e005cfc90f7977ae2a593

# Room server runtime dependencies (npm)
ARG DEBUG_VERSION=4.4.3
ARG DOTENV_VERSION=18.0.10
ARG EXPRESS_VERSION=5.3.0
ARG SOCKET_IO_VERSION=4.8.4
# Indirect npm dependencies resolve to the newest version published before this
# date. Move it forward when upgrading any of the packages above.
ARG NPM_BEFORE=2026-12-23T00:00:00Z

# Alpine packages in the final image
ARG NGINX_VERSION=1.30.9

# Build-only tools
ARG GIT_VERSION=2.56.1
ARG YARN_VERSION=1.22.22

# -----------------------------------------------------------------------------
# Base for the build stages. Node.js 26 images no longer ship Yarn.
# -----------------------------------------------------------------------------
FROM node:${NODE_VERSION}-alpine${ALPINE_VERSION} AS builder-base

ARG GIT_VERSION
ARG YARN_VERSION

RUN apk add --no-cache "git=~${GIT_VERSION}" \
    && npm install -g "yarn@${YARN_VERSION}"

# -----------------------------------------------------------------------------
# Stage 1: Build Excalidraw Frontend
# -----------------------------------------------------------------------------
FROM builder-base AS frontend-builder

ARG EXCALIDRAW_REF

WORKDIR /opt/excalidraw

RUN git init \
    && git remote add origin https://github.com/excalidraw/excalidraw.git \
    && git fetch --depth 1 origin "$EXCALIDRAW_REF" \
    && git checkout --detach FETCH_HEAD

# Connect collaboration to the origin that served the page, so nothing has to be
# rewritten at startup and the files stay read-only. Remove the third-party
# analytics script, which runs with access to the drawings and room keys. Serve
# the fonts from this image instead of the Excalidraw CDN.
# Each check fails the build when an Excalidraw upgrade moves the patched code.
RUN set -eux; \
    collab=excalidraw-app/collab/Collab.tsx; \
    page=excalidraw-app/index.html; \
    fonts=scripts/woff2/woff2-vite-plugins.js; \
    grep -q 'import.meta.env.VITE_APP_WS_SERVER_URL' "$collab"; \
    sed -i 's/import\.meta\.env\.VITE_APP_WS_SERVER_URL/window.location.origin/' "$collab"; \
    grep -q '<!-- end LEGACY GOOGLE ANALYTICS -->' "$page"; \
    sed -i '/<!-- 100% privacy friendly analytics -->/,/<!-- end LEGACY GOOGLE ANALYTICS -->/d' "$page"; \
    ! grep -q simpleanalytics "$page"; \
    grep -q '</html>' "$page"; \
    grep -q 'https://excalidraw.nyc3.cdn.digitaloceanspaces.com/oss/' "$fonts"; \
    sed -i 's#https://excalidraw.nyc3.cdn.digitaloceanspaces.com/oss/#/#' "$fonts"; \
    mkdir -p public/fonts; \
    cp -r packages/excalidraw/fonts/Assistant public/fonts/

RUN yarn install --frozen-lockfile --network-timeout 600000 --ignore-engines

ENV NODE_ENV=production
ENV NODE_OPTIONS=--max-old-space-size=2048
ENV YARN_IGNORE_ENGINES=1

RUN yarn build:app:docker

# Content-Security-Policy: only scripts built into this image can run, and the
# page can only talk to this server and to the Excalidraw backends that store
# shared links, collaboration scenes, images and libraries. Without unsafe-eval,
# exported SVGs embed whole fonts, because the font subsetter needs eval.
RUN node - <<'CSP_EOF'
const { createHash } = require("node:crypto");
const { readFileSync, writeFileSync } = require("node:fs");

const html = readFileSync("excalidraw-app/build/index.html", "utf8");
const inlineScriptHashes = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(
  ([, code]) => `'sha256-${createHash("sha256").update(code).digest("base64")}'`,
);
if (inlineScriptHashes.length === 0) {
  throw new Error("no inline scripts found in index.html");
}

const policy = {
  "default-src": ["'self'"],
  "script-src": ["'self'", "'wasm-unsafe-eval'", ...inlineScriptHashes],
  "style-src": ["'self'", "'unsafe-inline'"],
  "img-src": ["'self'", "data:", "blob:"],
  "font-src": ["'self'", "data:"],
  "connect-src": [
    "'self'",
    "data:",
    "blob:",
    "https://json.excalidraw.com",
    "https://libraries.excalidraw.com",
    "https://oss-ai.excalidraw.com",
    "https://us-central1-excalidraw-room-persistence.cloudfunctions.net",
    "https://firestore.googleapis.com",
    "https://firebasestorage.googleapis.com",
  ],
  "worker-src": ["'self'", "blob:"],
  "frame-src": ["https:"],
  "frame-ancestors": ["'self'"],
  "form-action": ["'self'"],
  "base-uri": ["'none'"],
  "object-src": ["'none'"],
};
const value = Object.entries(policy)
  .map(([directive, sources]) => [directive, ...sources].join(" "))
  .join("; ");
writeFileSync("/opt/csp.conf", `add_header Content-Security-Policy "${value}" always;\n`);
CSP_EOF

# -----------------------------------------------------------------------------
# Stage 2: Build Excalidraw Room Server
# -----------------------------------------------------------------------------
FROM builder-base AS room-builder

ARG EXCALIDRAW_ROOM_REF
ARG DEBUG_VERSION
ARG DOTENV_VERSION
ARG EXPRESS_VERSION
ARG SOCKET_IO_VERSION
ARG NPM_BEFORE

WORKDIR /opt/room

RUN git init \
    && git remote add origin https://github.com/excalidraw/excalidraw-room.git \
    && git fetch --depth 1 origin "$EXCALIDRAW_ROOM_REF" \
    && git checkout --detach FETCH_HEAD

RUN yarn install --frozen-lockfile --network-timeout 600000 && yarn build

# The upstream lockfile dates from 2023 and lists build tools as production
# dependencies. Install only what dist/index.js requires, at pinned versions.
WORKDIR /opt/room-runtime

RUN npm init -y > /dev/null \
    && npm install --before="${NPM_BEFORE}" --ignore-scripts \
        --omit=dev --save-exact --no-fund \
        "debug@${DEBUG_VERSION}" \
        "dotenv@${DOTENV_VERSION}" \
        "express@${EXPRESS_VERSION}" \
        "socket.io@${SOCKET_IO_VERSION}"

# -----------------------------------------------------------------------------
# Stage 3: Final Image
#
# Plain Alpine with only nginx and the node binary: no npm, Yarn, Python, bash or
# curl. Everything runs as an unprivileged user that owns no file in the image,
# and only /tmp is written to, so the root filesystem can be mounted read-only.
# -----------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION}

ARG NGINX_VERSION

LABEL maintainer="excalidraw-unified"
LABEL description="Excalidraw with collaboration support in a single container"

# libstdc++ and libatomic are required by the node binary.
RUN apk upgrade --no-cache \
    && apk add --no-cache "nginx=~${NGINX_VERSION}" libstdc++ libatomic

COPY --from=builder-base /usr/local/bin/node /usr/local/bin/node
COPY --from=frontend-builder /opt/excalidraw/excalidraw-app/build /app/frontend
COPY --from=frontend-builder /opt/csp.conf /etc/nginx/csp.conf
COPY --from=room-builder /opt/room/dist /app/room/dist
COPY --from=room-builder /opt/room-runtime/node_modules /app/room/node_modules
COPY --from=room-builder /opt/room-runtime/package.json /app/room/

# -----------------------------------------------------------------------------
# Nginx Configuration (inline)
# -----------------------------------------------------------------------------
COPY <<'NGINX_EOF' /etc/nginx/nginx.conf
worker_processes auto;
error_log /dev/stderr warn;
pid /tmp/nginx.pid;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                    '$status $body_bytes_sent "$http_referer" '
                    '"$http_user_agent"';

    access_log /dev/stdout main;

    client_body_temp_path /tmp/nginx_client_body;
    proxy_temp_path /tmp/nginx_proxy;
    fastcgi_temp_path /tmp/nginx_fastcgi;
    uwsgi_temp_path /tmp/nginx_uwsgi;
    scgi_temp_path /tmp/nginx_scgi;

    server_tokens off;
    client_header_timeout 15s;
    client_body_timeout 15s;

    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;

    gzip on;
    gzip_vary on;
    gzip_proxied any;
    gzip_comp_level 6;
    gzip_types text/plain text/css text/xml application/json application/javascript
               application/rss+xml application/atom+xml image/svg+xml;

    # The room server has no TCP port, so other containers cannot bypass nginx.
    upstream room_server {
        server unix:/tmp/room.sock;
    }

    server {
        listen 6001;
        server_name _;

        root /app/frontend;
        index index.html;

        # Without merge, a location with its own add_header drops these.
        add_header_inherit merge;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;
        include /etc/nginx/csp.conf;

        location /socket.io/ {
            proxy_pass http://room_server;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_read_timeout 86400;
            proxy_send_timeout 86400;
        }

        location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
            expires 1y;
            add_header Cache-Control "public, immutable";
            try_files $uri =404;
        }

        location / {
            try_files $uri $uri/ /index.html;
        }

        location /health {
            access_log off;
            return 200 "OK\n";
            add_header Content-Type text/plain;
        }
    }
}
NGINX_EOF

# -----------------------------------------------------------------------------
# Entrypoint Script (inline)
# -----------------------------------------------------------------------------
COPY --chmod=755 <<'ENTRYPOINT_EOF' /entrypoint.sh
#!/bin/sh
# nginx is PID 1: when it stops, the container stops. The room server restarts on
# its own, so a crash there interrupts collaboration but not the drawing page.
(
    while :; do
        # A killed server leaves its socket behind and could not bind again.
        rm -f /tmp/room.sock
        node --permission --allow-net --allow-fs-read=/app/room /app/room/dist/index.js
        echo "[entrypoint] room server exited with status $?, restarting in 1s" >&2
        sleep 1
    done
) &

exec nginx -e /dev/stderr -g 'daemon off;'
ENTRYPOINT_EOF

WORKDIR /app/room

# The room server passes PORT to server.listen(), which accepts a socket path.
ENV NODE_ENV=production PORT=/tmp/room.sock

USER 10001:10001

EXPOSE 6001

HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:6001/health || exit 1

ENTRYPOINT ["/entrypoint.sh"]
