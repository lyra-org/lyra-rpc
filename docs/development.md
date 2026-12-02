# Development

Requires Zig 0.17.1.

```sh
zig build run -- --config config.json
zig build test -Dtest-filter=CoverRetry
zig build -Doptimize=small
```

Windows builds also produce `lyra-rpcw.exe`, which runs without a console window for starting at login. It logs to `%LOCALAPPDATA%\lyra-rpc\lyra-rpc.log`.

## Packaging

`dist/` holds a systemd user unit, the Windows install script, and the PKGBUILD for the `lyra-rpc-git` AUR package. The Homebrew formula is in [lyra-org/homebrew-tap](https://github.com/lyra-org/homebrew-tap). The release package's PKGBUILD lives only in its AUR repository, since it changes with every release.

## Releasing

Set `version` in `build.zig.zon`, merge to `main`, then push a matching tag such as `v0.0.1`. CI builds the archives and creates the GitHub release once all checks pass.
