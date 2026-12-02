# pi-sandbox

Docker boundary for running pi with the local Ollama model (`inkling-2-mini:latest`) instead of a hosted provider.

- `Dockerfile` — `pi-sandbox:latest` image: node slim + git/ripgrep + pi.
- `models.json` — container-side model catalog; points at `http://host.docker.internal:11434/v1` (Ollama on the host). Mounted read-only into the container, so host credentials/sessions/extensions are never exposed.

`~/bin/pilama` (the `bin` package) runs it and mounts the current folder as `/workspace`. Gotchas it handles: symlinks resolved to physical paths (Docker Desktop silently mounts non-shared paths as empty), refusal to mount outside shared paths, TTY only for interactive use, and the bare model ID (`inkling-2-mini:latest` — a `provider:` prefix breaks on the colon in the ID).

Rebuild the image after changing the Dockerfile:

```bash
docker build -t pi-sandbox:latest ~/pi-sandbox
```
