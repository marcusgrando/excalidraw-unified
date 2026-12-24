# Excalidraw Unified

Excalidraw with real-time collaboration support in a single Docker container. Includes frontend, collaboration server (room), and Nginx as reverse proxy.

## Architecture

```
Container (port 6001)
├── Nginx (reverse proxy)
├── Excalidraw Frontend (static files)
└── Excalidraw Room Server (WebSocket on an internal Unix socket)
```

## Deployment

### Docker

```bash
docker build -t excalidraw-unified .

docker run -d \
  -p 6001:6001 \
  --read-only --tmpfs /tmp:noexec,nosuid,size=64m \
  --cap-drop ALL --security-opt no-new-privileges \
  --pids-limit 200 --memory 512m \
  excalidraw-unified
```

No configuration is needed. The browser opens the collaboration WebSocket on the same address it loaded the page from.

All versions are pinned in the `ARG` block at the top of the `Dockerfile`: Node.js, Alpine and its packages, Excalidraw, the room server and its npm dependencies. To upgrade, change the number there. To test another version without editing the file, pass build args:

```bash
docker build \
  --build-arg EXCALIDRAW_REF=<commit-or-tag> \
  --build-arg EXCALIDRAW_ROOM_REF=<commit-or-tag> \
  -t excalidraw-unified .
```

### Dokploy

1. Create a new application of type **Dockerfile**
2. Configure the Git repository or upload the Dockerfile
3. Configure the domain pointing to port `6001`
4. Deploy

### Docker Compose

```yaml
services:
  excalidraw:
    build: .
    ports:
      - "6001:6001"
    restart: unless-stopped
    read_only: true
    tmpfs:
      - /tmp:noexec,nosuid,size=64m
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    pids_limit: 200
    mem_limit: 512m
```

## Security

- Nginx and the room server run as an unprivileged user (`10001`). Only `/tmp` needs to be writable.
- The image has no npm, Python, bash or curl. Port 6001 is the only open port: the room server listens on a Unix socket.
- The Content Security Policy only runs scripts built into the image. Embeds that load third-party scripts, such as tweets and GitHub gists, do not render.
- The upstream analytics script is removed and fonts are served from the image.
- Shared links, collaboration scenes and images are stored, encrypted by the browser, on the Excalidraw project's own servers. That is upstream behavior and this image does not change it.

## Health Check

The container exposes a health check endpoint at `/health` on port 6001.

## License

This project only packages the official projects:
- [excalidraw/excalidraw](https://github.com/excalidraw/excalidraw)
- [excalidraw/excalidraw-room](https://github.com/excalidraw/excalidraw-room)
