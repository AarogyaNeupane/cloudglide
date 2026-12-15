# Drag-and-drop smoke test

These QA tools exercise Cloudglide's real drag executor (`MacOSInputController`) against a local
HTML5 drop zone. They are not part of the app.

- `fixture.html` is the drop zone. It counts `dragenter`, `dragover` and `drop` events and reports the received files' names, sizes and SHA-256 digests. With `?mode=basic` it accepts drops right away. With `?mode=armed` it behaves like YouTube Studio and Gmail and arms the zone 150 ms after the first `dragenter`. With `?mode=reject` it never accepts a drop.
- `server.py` serves the fixture on 127.0.0.1 and appends its reports to a JSON Lines log.
- `DragDropProbe.swift` finds the drop zone (and, for Finder drags, the file icon) through Accessibility and runs one `drag` action. `--legacy` replays the event sequence Cloudglide used before the drag-and-drop fix so the two can be compared.
- `smoke-test.py` creates random test files, opens the fixture in Safari or Chrome, arranges a Finder window when needed, runs the probe and checks that the page received exactly those files.

## Automated run

The process running the script (Terminal or an agent host) needs Accessibility access, and the first run may ask to allow Python on the local network and to let Terminal control Safari, Chrome and Finder. The pointer moves during the test, so leave the mouse alone.

```sh
swift build -c release
bash scripts/drag-drop/build-probe.sh
for browser in safari chrome; do   # also: aside, helium
  python3 scripts/drag-drop/smoke-test.py --browser $browser --scenario files --mode armed
  python3 scripts/drag-drop/smoke-test.py --browser $browser --scenario files --mode armed --count 3
  python3 scripts/drag-drop/smoke-test.py --browser $browser --scenario files --mode reject
  python3 scripts/drag-drop/smoke-test.py --browser $browser --scenario finder --mode armed
done
```

Each run prints one JSON line. `"passed": true` means the page's `drop` handler received files whose digests match the originals. In `reject` mode it means the page received nothing and Cloudglide reported the drop as failed. Adding `--legacy` to a `finder` run shows the old behavior: on the `armed` zone the browser opens the file in the tab instead of uploading it.

## Manual check in the installed app

1. Put a short test video in `~/Movies`, for example `~/Movies/drop-test.mp4`.
2. Open YouTube Studio in Chrome, choose Create > Upload videos, and leave the "Drag and drop video files to upload" dialog open.
3. Ask Cloudglide: "Drag ~/Movies/drop-test.mp4 into the upload area."
4. Expected: a small file tile appears beside the dialog, travels into it, the dialog highlights, and the upload starts. Cloudglide does not open the file picker. Close the upload before publishing.
5. Repeat in Gmail: open Compose and ask Cloudglide to drag a picture from `~/Pictures` into the message. The "Drop files here" overlay appears and the attachment is added.
6. With Finder and a browser side by side, ask Cloudglide to drag a visible Finder icon into the fixture page or a Gmail draft. The file should attach the same way.
