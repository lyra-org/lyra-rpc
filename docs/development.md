# Development

Requires Zig 0.17.1.

```sh
zig build run -- --config config.json
zig build test -Dtest-filter=CoverRetry
zig build -Doptimize=small
```

Windows builds also produce `lyra-rpcw.exe`, which runs without a console window for starting at login. It logs to `%LOCALAPPDATA%\lyra-rpc\lyra-rpc.log`.

## Packaging

`dist/` holds a systemd user unit and the PKGBUILD for the `lyra-rpc-git` AUR package. The release package's PKGBUILD lives only in its AUR repository, since it changes with every release.
