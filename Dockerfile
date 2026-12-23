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

ARG EXCALIDRAW_REF=v0.18.1
# excalidraw-room publishes no tags. This is master as of 2023-12-15.
ARG EXCALIDRAW_ROOM_REF=03ff435860b508d7cd9e005cfc90f7977ae2a593

# Room server runtime dependencies (npm)
ARG DEBUG_VERSION=4.4.3
ARG DOTENV_VERSION=18.0.10
ARG EXPRESS_VERSION=5.3.0
ARG SOCKET_IO_VERSION=4.8.4

# Alpine packages in the final image
ARG NGINX_VERSION=1.30.9
ARG SUPERVISOR_VERSION=4.3.0
ARG BASH_VERSION=5.3.9
ARG CURL_VERSION=8.24.0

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

RUN yarn install --network-timeout 600000 --ignore-engines

ENV VITE_APP_WS_SERVER_URL="__EXCALIDRAW_WS_URL__"
ENV VITE_APP_DISABLE_TRACKING=true
ENV NODE_ENV=production
ENV NODE_OPTIONS=--max-old-space-size=2048
ENV YARN_IGNORE_ENGINES=1

RUN yarn build:app:docker

# -----------------------------------------------------------------------------
# Stage 2: Build Excalidraw Room Server
# -----------------------------------------------------------------------------
FROM builder-base AS room-builder

ARG EXCALIDRAW_ROOM_REF
ARG DEBUG_VERSION
ARG DOTENV_VERSION
ARG EXPRESS_VERSION
ARG SOCKET_IO_VERSION

WORKDIR /opt/room

RUN git init \
    && git remote add origin https://github.com/excalidraw/excalidraw-room.git \
    && git fetch --depth 1 origin "$EXCALIDRAW_ROOM_REF" \
    && git checkout --detach FETCH_HEAD

RUN yarn install --network-timeout 600000 && yarn build

# The upstream lockfile dates from 2023 and lists build tools as production
# dependencies. Install only what dist/index.js requires, at pinned versions.
WORKDIR /opt/room-runtime

RUN npm init -y > /dev/null \
    && npm install --omit=dev --save-exact --no-fund \
        "debug@${DEBUG_VERSION}" \
        "dotenv@${DOTENV_VERSION}" \
        "express@${EXPRESS_VERSION}" \
        "socket.io@${SOCKET_IO_VERSION}"

# -----------------------------------------------------------------------------
# Stage 3: Final Image
# -----------------------------------------------------------------------------
FROM node:${NODE_VERSION}-alpine${ALPINE_VERSION}

ARG NGINX_VERSION
ARG SUPERVISOR_VERSION
ARG BASH_VERSION
ARG CURL_VERSION

LABEL maintainer="excalidraw-unified"
LABEL description="Excalidraw with collaboration support in a single container"

RUN apk add --no-cache \
    "nginx=~${NGINX_VERSION}" \
    "supervisor=~${SUPERVISOR_VERSION}" \
    "bash=~${BASH_VERSION}" \
    "curl=~${CURL_VERSION}"

RUN mkdir -p /var/log/supervisor /run/nginx /app/frontend /app/room /etc/supervisor/conf.d

COPY --from=frontend-builder /opt/excalidraw/excalidraw-app/build /app/frontend
COPY --from=room-builder /opt/room/dist /app/room/dist
COPY --from=room-builder /opt/room-runtime/node_modules /app/room/node_modules
COPY --from=room-builder /opt/room-runtime/package.json /app/room/

# -----------------------------------------------------------------------------
# Nginx Configuration (inline)
# -----------------------------------------------------------------------------
RUN cat > /etc/nginx/nginx.conf << 'NGINX_EOF'
worker_processes auto;
error_log /dev/stderr warn;
pid /run/nginx/nginx.pid;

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

    upstream room_server {
        server 127.0.0.1:3002;
    }

    server {
        listen 6001;
        server_name _;

        root /app/frontend;
        index index.html;

        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Content-Type-Options "nosniff" always;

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
# Supervisor Configuration (inline)
# -----------------------------------------------------------------------------
RUN cat > /etc/supervisor/conf.d/supervisord.conf << 'SUPERVISOR_EOF'
[supervisord]
nodaemon=true
user=root
logfile=/var/log/supervisor/supervisord.log
pidfile=/var/run/supervisord.pid
loglevel=info

[program:nginx]
command=/usr/sbin/nginx -g "daemon off;"
autostart=true
autorestart=true
priority=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0

[program:room]
command=node /app/room/dist/index.js
directory=/app/room
autostart=true
autorestart=true
priority=20
environment=PORT="3002",NODE_ENV="production"
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
SUPERVISOR_EOF

# -----------------------------------------------------------------------------
# Entrypoint Script (inline)
# -----------------------------------------------------------------------------
RUN cat > /entrypoint.sh << 'ENTRYPOINT_EOF'
#!/bin/bash
set -e

PLACEHOLDER="__EXCALIDRAW_WS_URL__"
FRONTEND_DIR="/app/frontend"

if [ -z "$EXCALIDRAW_URL" ]; then
    echo "[entrypoint] EXCALIDRAW_URL not set, using http://localhost"
    EXCALIDRAW_URL="http://localhost"
fi

EXCALIDRAW_URL="${EXCALIDRAW_URL%/}"

if [[ "$EXCALIDRAW_URL" == https://* ]]; then
    WS_URL="${EXCALIDRAW_URL/https:/wss:}"
else
    WS_URL="${EXCALIDRAW_URL/http:/ws:}"
fi

echo "[entrypoint] Base URL: $EXCALIDRAW_URL"
echo "[entrypoint] WebSocket URL: $WS_URL"

find "$FRONTEND_DIR" -name "*.js" -type f | while read -r file; do
    if grep -q "$PLACEHOLDER" "$file" 2>/dev/null; then
        sed -i "s|$PLACEHOLDER|$WS_URL|g" "$file"
    fi
done

echo "[entrypoint] Starting services..."
exec "$@"
ENTRYPOINT_EOF

RUN chmod +x /entrypoint.sh

ENV EXCALIDRAW_URL=http://localhost

EXPOSE 6001

HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD curl -sf http://localhost:6001/health || exit 1

ENTRYPOINT ["/entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]
