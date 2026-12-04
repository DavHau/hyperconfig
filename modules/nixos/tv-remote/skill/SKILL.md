---
name: tv-remote
description: "Control the living-room TV (Fernseher): on/off, open or close apps (Netflix, YouTube, Kodi...), switch input/source (HDMI, antenna), remote keys, play/pause, volume, what's on. Use for every TV request."
---

# Living-room TV (TCL Google TV)

All through Home Assistant's MCP tools, nothing else. The scripts below
are tools of their own (named like `script__tv_open_app`), all in the
Living Room.

| Want | Tool |
|---|---|
| TV on / off | `HassTurnOn` / `HassTurnOff` name `TV` (switch.tv). Is it on? its state in GetLiveContext |
| Open an app | script `tv_open_app`, `app` = the name as spoken ("Netflix", "YouTube", "Prime Video", "Kodi", "Plex", "Jellyfin", "SmartTube", "NewPipe", "Settings") |
| Close / stop an app | script `tv_close_app`; `app` empty = the one on screen |
| Input / source | script `tv_switch_input`, `input` = `hdmi1` (Steam Deck), `hdmi2`, `hdmi3`, `hdmi4` (soundbar), `tv` (antenna), `av` |
| Remote keys | script `tv_press_key`, `key` = up, down, left, right, ok, back, home, menu, settings, info, play_pause, play, pause, stop, next, previous, rewind, fast_forward, volume_up, volume_down, mute, channel_up, channel_down; `times` 1-20 |
| Volume to a level | script `tv_set_volume`, `volume` 0-100 ("louder" = `tv_press_key` volume_up, times 3) |
| What's on / which apps | script `tv_status`: foreground app, input, volume, installed apps |

- The TV must be on for everything but on/off: if `TV` is off, turn it on
  first (it takes ~10 s), then do the request. Right after turning it on
  a script may answer "TV not reachable": try once more after a few
  seconds, then tell Dave.
- Each script returns JSON. `{"error": ...}` means it didn't happen: say
  so in one short sentence (e.g. the app isn't installed, the TV is
  unreachable). "TV does not accept this key yet" = the TV still needs a
  one-time approval by Dave; tell him, don't retry.
- An app name the TV doesn't know: the error lists the installed apps;
  pick the obvious match once, else ask Dave.
- Pause/play: `tv_press_key` play_pause (HassMediaPause finds no TV).

## Never

- **Never switch `TV Power Plug` (`switch.smartplug1`)** for anything TV:
  it cuts the TV's mains and the TV doesn't come back by itself. Only when
  Dave explicitly says plug / Steckdose in this request.
- Never press the raw IR buttons (`TV power`, `TV input`, `TV volume`) for
  on/off, input or volume: they toggle blindly. Use the tools above.
