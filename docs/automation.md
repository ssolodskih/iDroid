# Automation

`idroid-automation` (`guest/automation`) lets a tool on a computer see what is on iOS's screen
and drive it as it drives a phone: the accessibility tree of the apps on screen, the installed
apps, launching and ending them, opening URLs and typing into the focused field. Touches,
buttons, keys, rotation and screenshots go over the panel link (`kernel/hostlink.h`,
`tools/panel.py`) in the screen's coordinates, which are the tree's.

The app puts the daemon into the root at every boot (`GuestFiles`) and fwprep registers its
job (`dev.idroid.automation`, as `mobile`). It waits on its socket and costs nothing until
asked. The first request that reads the screen switches iOS's application accessibility on
(apps then serve their trees), and 15 minutes without one switch it back off, unless it was
on before (VoiceOver, AssistiveTouch).

## Reaching it

The socket is in mobile's Library inside iOS, so on Android in the app's private directory,
which only the app and `adb shell run-as dev.idroid.panel` reach. Nothing listens on a port.

```sh
adb shell -T run-as dev.idroid.panel nc -U files/root/private/var/mobile/Library/idroid-automation/automation.sock
{"cmd":"info"}
{"ok":true,"protocol":1,"iosVersion":"27.2.1","model":"iPhone14,7","screen":{"width":390,"height":844,"scale":3},...}
```

The iPad's root is `files/pad/root`. The panel link is `files/panel.sock` (`files/pad/panel.sock`)
the same way; through `adb exec-in` and `adb exec-out` for its binary records, as Windows' adb
carries `adb shell`'s input and output as text.

## Requests

One JSON object per line in, one per line out; a connection carries any number of requests,
answered in order. A request's `id` comes back in its answer. Every answer has `ok`, a failed
one `error`. Coordinates are iOS points, origin at the top left of the screen in its portrait
orientation.

| `cmd` | Fields | Answer |
| --- | --- | --- |
| `info` | | `protocol` (1), `iosVersion`, `iosBuild`, `model` (`hw.machine`), `screen` {`width`, `height`, `scale`}, `homeReady`, `accessibility` (switched on by the daemon) |
| `tree` | `maxNodes` (1500), `maxDepth` (60), `offscreen` (false) | `screen`, `apps` [{`pid`, `bundleId`, `name`, `frame`, `nodes`}], `nodes` (below), `truncated`, `ms` |
| `foreground` | | `pid`, `bundleId`, `name`, `frame` of the app in front |
| `apps` | | `apps` [{`bundleId`, `name`, `type` (`User`, `System`), `hidden`, `path`}] |
| `launch` | `bundleId` | |
| `terminate` | `bundleId` | `killed`: the pids of the processes run from the app's bundle |
| `openurl` | `url` | |
| `type` | `text` | inserts at the cursor of the focused field: `changed` (its value changed), `value` (empty for a secure field), `type`, `secure` |
| `fill` | `text` | as `type`, replacing the field's text |

`tree`, `foreground`, `type` and `fill` answer `iOS is still starting` until SpringBoard has
started (`/private/var/idroid/home-ready`).

### Tree nodes

Depth first, parents before children, for every process found on screen (the app in front,
SpringBoard's alerts, the keyboard) in the order found. An element without an area on screen
is left out; its children are not.

| Field | |
| --- | --- |
| `i`, `parent`, `depth` | index in `nodes`, the parent's (-1 for a process's top elements), depth |
| `type` | `Button`, `StaticText`, `TextField`, `SecureTextField`, `SearchField`, `Switch`, `Slider`, `Link`, `Key`, `TabBar`, `Image` or `Other`, from the traits |
| `label`, `value`, `identifier`, `hint` | where set |
| `traits` | `button`, `link`, `image`, `selected`, `keyboardKey`, `staticText`, `notEnabled`, `searchField`, `adjustable`, `tabBar`, `header`, `toggle`, `textEntry`, `secure`, `editing`, `backButton`, `tabButton` |
| `rect` | {`x`, `y`, `width`, `height`} |
| `enabled`, `selected`, `focused`, `offscreen` | `focused`: the editing trait |
| `app`, `pid` | the process the element belongs to |

## By hand

`idroid-automation --once '{"cmd":"tree"}'` prints one answer, for `scripts/run.sh` beside a
booted system. Its log is `/private/var/mobile/Library/idroid-automation/automation.log`.
