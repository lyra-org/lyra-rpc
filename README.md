# lyra-rpc

<p align="center">
  <a href="https://discord.gg/AvYTcZYzJh"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
</p>

lyra-rpc shows what you are playing in [Lyra](https://lyra.pub) as your Discord status.

## Get started

On Arch Linux, install [`lyra-rpc-git`](https://aur.archlinux.org/packages/lyra-rpc-git) from the AUR and start it at login:

```sh
systemctl --user enable --now lyra-rpc
```

On macOS, install it with Homebrew and start it at login:

```sh
brew install --HEAD lyra-org/tap/lyra-rpc
brew services start lyra-rpc
```

On Windows, run this in PowerShell. It installs lyra-rpc and starts it at sign-in, and you can uninstall it from Settings > Apps.

```powershell
irm https://raw.githubusercontent.com/lyra-org/lyra-rpc/main/dist/windows/install.ps1 | iex
```

On other systems, [build lyra-rpc from source](docs/development.md) and run `lyra-rpc`.

If Lyra is not at `http://localhost:4746` or needs a token, [create a config file](docs/configuration.md).

## Learn more

- [Configuration](docs/configuration.md)
- [Development](docs/development.md)

## License

[Lyra Public License, Version 1.0](LICENSE).
