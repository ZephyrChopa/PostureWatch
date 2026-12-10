# PostureWatch

A small macOS menu bar app that watches your posture through your webcam and nags you when you slouch:
first with a notification, then — if you keep ignoring it — with a chime and a spoken reminder until you sit up straight.

Everything runs **on your Mac**. No frames are stored, uploaded or sent anywhere.

## Features

- **Calibrates to you** — sit up straight once, and PostureWatch measures everything relative to that.
- **Neck and shoulder tracking**
  - Head dropping / slumping down in your chair (leaning back into the backrest is allowed — it tells a relaxed recline apart from sliding down by how much further from the camera you are)
  - Leaning toward the screen
  - Neck bent down (looking at your phone) or tilted to the side
  - Forward head / shrugging (head-to-shoulder distance)
  - Uneven shoulders
- **Escalating reminders** — notification after a configurable time of bad posture, repeated every 30 s, then an audio alarm (chime + voice, or your own audio file) until you fix it. Snooze from the notification.
- **Break reminders** — after 45 minutes at the desk (configurable) a teal banner slides in at the top of the screen and stays until you answer it (or use a normal notification instead), with its own sound and a walking figure in the menu bar. Being away for 2+ minutes counts as a break and resets the timer. Snooze for 10 minutes from the banner.
- **Sound settings** — pick a different sound for posture reminders and break reminders: the Mac's default, any built-in macOS sound, your own audio file, or none.
- **Guided stretch routine** — click the break notification (or menu → Start Stretch Break) for a timed routine of desk-friendly stretches for neck, shoulders, upper back, wrists, hips and eyes. A countdown for each stretch, a chime between them, pause/skip controls, and posture checks pause while you stretch. Choose which stretches to include and how long to hold each, or turn the routine off entirely.
- **Live dashboard** — mirrored camera view with the detected face, body silhouette and shoulder line, every measurement vs. your calibrated posture, and a countdown to the next reminder.
- **Camera picker** — built-in, USB webcams and Continuity Camera.
- **Stays out of the way** — no reminders while you're away from the desk (it checks just once a second until you're back), and the camera turns off entirely while your screen is locked or asleep.
- Pause (camera turns off), sensitivity levels, launch at login.

## What good posture looks like

<p align="center"><img src="docs/posture.svg" alt="Correct vs. slouched sitting posture, side view" width="900"></p>

| # | Correct | What PostureWatch measures |
|---|---|---|
| 1 | Top of the screen at or slightly below eye level, about an arm's length away | Head nod, distance to screen |
| 2 | Ears stacked over shoulders over hips | Neck length, head height |
| 3 | Back against the backrest, lower back supported | Shoulder height |
| 4 | Shoulders relaxed and level, elbows about 90° close to the body | Shoulders level |
| 5 | Feet flat on the floor, knees about 90° | Not visible to the camera |

Slouched: (1) head pushed forward and down, (2) shoulders rounded and shrugged, (3) back off the backrest with the spine curled into a C, (4) looking down and leaning in toward the screen.

Don't force a stiff, perfect posture all day — upright but relaxed is the goal. Reclining into the backrest (head on the headrest) is a good position for reading when you're not typing; just recline from the hips instead of sliding forward on the seat. Moving often matters more than holding any single position, which is why PostureWatch also reminds you to take breaks. (This is general information, not medical advice.)

## How it works

PostureWatch uses Apple's on-device [Vision](https://developer.apple.com/documentation/vision) machine-learning models, running on the Neural Engine at ~3 frames per second:

| What | Vision request | Used for |
|---|---|---|
| Face | `VNDetectFaceRectanglesRequest` | head height, distance to screen, roll and pitch |
| Body outline | `VNGeneratePersonSegmentationRequest` | shoulder line — scanned from the silhouette next to your face |
| Body pose | `VNDetectHumanBodyPoseRequest` | overlay and a smoother head-tilt estimate |

The posture logic itself is plain, readable rules: each measurement is compared to your calibrated baseline,
and anything past its threshold (scaled by the sensitivity setting) counts as bad posture.
See [`Sources/Coach.swift`](Sources/Coach.swift) — `computeMetrics` holds all thresholds.

## Requirements

- macOS 14 Sonoma or later
- A webcam
- To build: Xcode or the Xcode Command Line Tools (`xcode-select --install`)

## Install

### Build from source (recommended)

```bash
git clone https://github.com/ZephyrChopa/PostureWatch.git
cd PostureWatch
./build.sh install
```

This builds `PostureWatch.app`, copies it to `~/Applications` and launches it. Allow camera (and notification) access when asked, then press **Calibrate** while sitting up straight.

### Prebuilt download

Tagged versions have a zipped app on the [Releases](https://github.com/ZephyrChopa/PostureWatch/releases) page. It's not notarized by Apple, so the first time, right-click the app → **Open**, or run:

```bash
xattr -dr com.apple.quarantine /path/to/PostureWatch.app
```

## Usage

- The menu bar icon shows your state: standing figure = good, orange/red = bad posture, teal walking figure = time for a break, moon = nobody in view, pause = paused.
- **Open Dashboard…** to see what the camera sees. **Recalibrate** whenever you change your desk or camera setup.
- Menu bar settings: camera, sensitivity, how long until the notification, how long until the alarm, break interval and banner style, stretch routine (on/off, hold time, which stretches, chime), sounds for each reminder and the alarm, launch at login.
- Log for troubleshooting: `~/Library/Logs/PostureWatch.log` (menu → Open Log).

**Tips**
- Both shoulders should be in view with a bit of background above them. If shoulders aren't detected, tilt the camera down slightly or sit a bit further back.
- macOS may ask for camera permission again after you rebuild the app (ad-hoc signed builds get a new signature).

## Project layout

```
Sources/
  main.swift          App delegate, menu bar, wiring
  Camera.swift        AVFoundation capture + camera selection
  PoseAnalyzer.swift  Vision requests → face / shoulder measurements
  Coach.swift         Calibration, thresholds, escalation logic
  Notifier.swift      Notifications (with AppleScript fallback)
  Alarm.swift         Audio alarm (chime + speech, or custom file)
  Dashboard.swift     SwiftUI dashboard window
  Stretches.swift     Stretch catalogue, settings and the timed routine window
  BreakBanner.swift   On-screen break reminder banner
  Sounds.swift        Per-reminder sound settings
  Log.swift           Tiny file logger
build.sh              Compiles with swiftc, bundles, signs ad-hoc
make_icon.swift       Draws the app icon
```

No Xcode project or dependencies — just `swiftc`.

## Contributing

Issues and pull requests are welcome — especially threshold tuning, better shoulder detection, and localization.
Please keep it dependency-free and fully on-device.

## License

[MIT](LICENSE)
