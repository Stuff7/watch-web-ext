# watch-web-ext

Watches a directory for file changes and hot-reloads a temporary Firefox WebExtension via the Firefox Remote Debugging Protocol.

## How it works

1. Launches Firefox with `-start-debugger-server`, using a given profile `--profile`.
2. Connects over TCP to the debugger server and installs the extension as a temporary addon.
3. Watches the given directory (recursively, via `inotify`) for file changes.
4. On change, optionally runs a command (e.g. a bundler), then tells Firefox to reload the addon actor.

## Usage

```
watch-web-ext --watch <dir> --ext <path> --profile <path> [--cmd "<build command>"]
```

| Flag | Description |
|---|---|
| `-w, --watch` | Directory to watch (required) |
| `-e, --ext` | Path to the extension file/manifest (required) |
| `-p, --profile` | Path to the Firefox profile (required) |
| `-c, --cmd` | Command to run on file changes, before reload (optional) |
| `-h, --help` | Show usage |

## Requirements

- Linux (uses `inotify` directly)
- `firefox` on `PATH`
