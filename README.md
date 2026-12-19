<p align="center"><img src="docs/icon.png" width="128" alt=""></p>
<h1 align="center">Flick</h1>
<p align="center">An Apple TV remote for the Mac menu bar, modeled on the one in the iPhone's Control Center.</p>
<p align="center"><img src="docs/remote.png" width="264" alt="The remote: a touchpad above back, home, play/pause, mute and volume buttons"></p>

Flick is a small native app written in Swift, with no dependencies. It talks to the Apple TV directly over your local network.

## Features

- A touchpad that takes drags, two-finger scrolling and clicks
- Back, Home, Play/Pause, Mute, Volume and Power
- Full keyboard control, and a shortcut to open it from any app
- Several Apple TVs, with instant switching between them
- Works on networks that block Bonjour between devices

## Install

You need macOS 14 or later. The download is for Macs with Apple silicon.

1. Download the DMG from the [latest release](https://github.com/GreyNinja92/Flick/releases/latest), open it and drag Flick to Applications.
2. Open Flick. macOS will say it can't verify the app, because it isn't notarized by Apple.
3. Go to System Settings › Privacy & Security, scroll down and click **Open Anyway**. You only need to do this once.
4. Allow local network access, click **Pair** and enter the code shown on your TV.

### Build it yourself

This needs Xcode 26 or later.

```sh
./build.sh
open Flick.app
```

Move `Flick.app` to your Applications folder to keep it. The script signs the app with your Apple Development certificate if you have one, so that macOS remembers its permissions between builds.

## Controls

| Action | Mouse or trackpad | Keyboard |
|---|---|---|
| Move | Drag or scroll on the pad, or click near an edge | Arrow keys |
| Select | Click the middle of the pad | Return |
| Back | Back button | Delete |
| Home | TV button (hold for Control Center) | H |
| Play/Pause | Play/Pause button | Space |
| Volume | + and − (hold to repeat) | + and − |
| Switch Apple TV | Menu under the name | ⌘1 to ⌘9 |
| Open or close Flick | Click the menu bar icon | ⌃⌥⌘R, from any app |
| Close | Click elsewhere | Esc |

Right-click the menu bar icon to open Flick at login, check for updates or quit.

## Updates

Once a day, Flick asks GitHub for the latest version number. If there's a newer one, a blue button in the remote takes you to the download. Nothing is installed by itself. To check right away, right-click the menu bar icon and choose **Check for Updates…**.

## Troubleshooting

**It can't find the Apple TV.** Check that both are on the same network and that Flick is allowed in System Settings › Privacy & Security › Local Network. If you use a network filter such as Little Snitch, allow Flick's local connections: it asks each address on your network whether it's an Apple TV.

**Mute is dimmed.** The Apple TV can only mute when it controls the volume of your TV or receiver.

Siri and typing text aren't supported.

## Development

| Path | Contents |
|---|---|
| `Sources/RemoteCore` | Discovery, pairing and the Companion protocol |
| `Sources/Flick` | The app |
| `Flick.icon` | The icon, editable in Icon Composer |
| `Tests` | Tests, and a simulated Apple TV they run against |

The simulated Apple TV is a Python script that needs the `cryptography` package:

```sh
python3 -m pip install cryptography
swift test
```

The tests use your login keychain for throwaway pairings, and remove them afterwards. To also search your network for real Apple TVs, run `LIVE_SCAN=1 swift test`.

`./release.sh` builds the DMG for a release, using the version in `Info.plist`.

Pairing keys are stored in your keychain. Anyone who has them can control the Apple TV.

## Credits

Apple doesn't document the Companion protocol. Flick's implementation is based on the work of the [pyatv](https://github.com/postlund/pyatv) project.

Flick isn't affiliated with or endorsed by Apple. Apple TV, iPhone, Mac and Siri are trademarks of Apple Inc.

## License

[MIT](LICENSE)
