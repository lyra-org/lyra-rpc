# Configuration

lyra-rpc reads an optional `config.json` from:

| Platform | Path |
| --- | --- |
| Linux and BSDs | `$XDG_CONFIG_HOME/lyra-rpc/config.json`, or `~/.config/lyra-rpc/config.json` |
| macOS | `~/Library/Application Support/lyra-rpc/config.json` |
| Windows | `%APPDATA%\lyra-rpc\config.json` |

Pass `--config <path>` to read a different file. Every setting is optional. These are the defaults:

```json
{
  "base_url": "http://localhost:4746",
  "auth_token": "",
  "poll_interval_sec": 5,
  "images": {
    "uploader": "none",
    "imgur_client_id": ""
  },
  "presence": {
    "title": "{track.title}",
    "subtitle": "{release.title} ({release.year})",
    "image_text": "{artists}",
    "list_separator": ", "
  }
}
```

`images.uploader` may be `none`, `litterbox`, or `imgur`. Set `images.imgur_client_id` when using `imgur`.

## Presence text

`presence` sets the text shown in Discord. Each value is a template that can mix text with placeholders.

| Key | Discord location | Default |
| --- | --- | --- |
| `title` | First line, bolded | `{track.title}` |
| `subtitle` | Second line | `{release.title} ({release.year})` |
| `image_text` | Third line and large image hover text | `{artists}` |
| `list_separator` | Joins list values | `, ` |

| Placeholder | Value |
| --- | --- |
| `{track.title}` | Track title |
| `{track.id}` | Track ID |
| `{track.year}` | Track year |
| `{track.disc}` | Disc number |
| `{track.number}` | Track number |
| `{track.duration}` | Track duration, formatted like `3:42` |
| `{artists}` | Track artists, joined with `list_separator` |
| `{release.title}` | Release title |
| `{release.date}` | Full release date from Lyra |
| `{release.year}` | Release year |
| `{release.artists}` | Release artists, joined with `list_separator` |
| `{release.genres}` | Release genres, joined with `list_separator` |

Empty parentheses left after rendering are removed, so a release without a year shows as `Album` rather than `Album ()`.
