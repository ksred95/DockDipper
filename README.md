<p align="center">
  <img src="docs/images/hero.png" alt="DockDipper: the Dock, only when you need it" width="100%">
</p>

> [!NOTE]
> **DockDipper was created with [Claude](https://claude.ai), an AI assistant made by Anthropic.**
> Claude wrote the code, the icon, the graphics and this README, working from plain-English requests and bug reports from the repository owner, who tested each version by hand on their own Mac.
> It has not had a professional security review. The whole app is a single file ([`Sources/main.swift`](Sources/main.swift), about 1,570 lines), so you can read exactly what it does before you run it.

**DockDipper** is a tiny menu bar app for macOS. It hides the Dock when a window gets in its way, and brings it back when it doesn't. Unlike full screen mode, your **menu bar stays visible**.

It's inspired by [IntelliDock](https://mightymac.app/intellidock/), with a few extra behaviours: maximised windows take over the space the Dock leaves behind, the green button can maximise instead of going full screen, and maximised windows come back the way you left them after being minimised.

## See it in action

> These are drawn illustrations of the behaviour, not screen recordings.

**The Dock hides when a window reaches it, and returns when the window moves away**

<p align="center"><img src="docs/images/dock-hides.gif" alt="Animation: a window moves down to the Dock, the Dock slides away, then returns when the window moves back up" width="720"></p>

**The green button maximises, the Dock hides, and the window uses the whole height**

<p align="center"><img src="docs/images/maximise.gif" alt="Animation: clicking the green button grows the window to full height while the Dock slides away; clicking again restores it" width="720"></p>

## Features

- **Hides the Dock only when it's in the way.** A window has to touch the Dock's area before it hides, and the Dock returns about a third of a second after the area is clear, so it doesn't flicker while you drag windows.
- **Maximised windows use the Dock's space.** When a window fills the screen, the Dock hides and the window stretches down to the bottom edge. This works however you maximise: double-clicking the title bar, macOS window snapping, another window manager, or the green button.
- **Green button maximises instead of going full screen** (optional). A normal click maximises, and a second click restores the previous size. The menu macOS shows when you hover over the green button is hidden (you can switch this off). **Shift-click** goes full screen (you can switch this off). Hold **Option** while clicking for the standard macOS behaviour.
- **Double-click the title bar to maximise, and again to restore.** macOS's own "Fill" doesn't undo itself on a second double-click. This follows your double-click setting in System Settings > Desktop & Dock. A few apps don't reveal what is in their top bar, so there any double-click near the top edge counts.
- **A real macOS maximise.** Where macOS has its own Fill command (macOS 15 and later, in most apps), DockDipper uses it, so dragging a maximised window gives it back its old size.
- **Remembers snapped windows.** If a window was snapped to a half or quarter of the screen before you maximised it, restoring it snaps it back there.
- **Keeps your size.** If you resize a maximised window and then move it, it stays the size you made it.
- **Remembers maximised windows.** If you minimise a maximised window, or hide its app, and bring it back from the Dock, it returns to full size and the Dock stays hidden.
- **Adjustable sensitivity.** Choose how close a window has to get before the Dock hides, from the exact edge up to 80 points away.
- **Settings window.** Opening DockDipper shows its settings, even if it's already running. So you can hide the menu bar icon and still change things or quit.
- **Lives in the menu bar.** No Dock icon. The on/off options stay open when you click them, so you can change several at once.
- **Launch at login**, if you want it.
- **Quitting puts things back.** Your original Dock auto-hide setting is restored when you quit DockDipper.

## Install

**Requirements:** macOS 13 (Ventura) or later.

### Option 1: Download the app (Apple Silicon Macs)

1. Go to the [**Releases**](../../releases) page and download `DockDipper-1.2-AppleSilicon.dmg` (or the `.zip`, if you prefer).
2. Open the file you downloaded and drag **DockDipper** into your **Applications** folder.
3. Open it. macOS will probably refuse the first time, because the app isn't notarised by Apple (see [Limitations](#limitations)). To allow it:
   - Open **System Settings > Privacy & Security**, scroll down and click **Open Anyway** next to DockDipper, or
   - run this in Terminal, then open the app again:
     ```
     xattr -dr com.apple.quarantine /Applications/DockDipper.app
     ```
4. Look for the small Dock-shaped icon in your menu bar.
5. Grant the [permissions](#permissions) below when asked.

> The download is built for Apple Silicon (M1 and later) only. On an Intel Mac, use Option 2.

### Option 2: Build it yourself (any Mac)

You don't need Xcode, only Apple's free command line tools.

```
xcode-select --install          # once; skip if already installed
git clone https://github.com/ksred95/DockDipper.git
cd DockDipper
./build.sh
open build/DockDipper.app
```

If `./build.sh` says "permission denied", run `chmod +x build.sh` first. To keep the app, drag `build/DockDipper.app` into your Applications folder.

## Permissions

<p align="center"><img src="docs/images/permissions.png" alt="Diagram: Accessibility is needed to resize windows and find the green button; Input Monitoring is only needed for the green button option" width="100%"></p>

| Permission | Needed for | Why |
| --- | --- | --- |
| **Accessibility** | Resizing maximised windows, minimise tracking, the green button | macOS only lets an app resize other apps' windows or find a button under the mouse if you've allowed it. Without it, the Dock still hides when a window overlaps it, but nothing gets resized. |
| **Input Monitoring** | The green button option only | To maximise instead of going full screen, DockDipper has to notice a click on the green button and handle it itself. With this option on, it also handles double-clicks on empty title bar space. The code only looks at left mouse clicks, and never your keyboard. |

Switch both on in **System Settings > Privacy & Security**. The **Grant ... Access** items in DockDipper's menu open the right page for you.

**DockDipper does not** use Screen Recording or Full Disk Access, and it makes no network connections (there is no networking code in the source to check). It stores only its own settings.

## The menu

<p align="center"><img src="docs/images/menu.png" alt="The DockDipper menu with numbered explanations of each option" width="100%"></p>

| Option | What it does |
| --- | --- |
| **Dock Hiding: ON / OFF** | Master switch. OFF restores your normal Dock. |
| **Maximising Hides Dock and Takes Up Full Screen Height** | Maximised windows hide the Dock and use its space. Switched off, maximised windows stop above the Dock and the Dock stays visible. |
| **Green Button Maximises Instead of Fullscreen** | Takes over the green button as described above. Turn off any other app that does this (for example Vorssaint). |
| **Shift-click Green Button for Full Screen** | On by default. Shift-click the green button for macOS's own full screen. Only available while the option above is on. |
| **Hide Green Button Hover Menu** | On by default. Hides the menu macOS shows when you hover over a green button. Apps that are already open need reopening before they notice. It uses a hidden macOS setting (`NSZoomButtonShowMenu`), which is put back when you turn this off or quit DockDipper. Only available while the green button option is on. |
| **Sensitivity** | How close a window must get to the Dock before it hides: Exact edge (default), 8, 20, 40 or 80 points. |
| **Launch at Login** | Start DockDipper automatically. |
| **Settings…** | Opens a window with all of these options and a Quit button. |

## How it works

<p align="center"><img src="docs/images/how-it-works.png" alt="Three steps: look at the windows and the Dock, decide whether one is in the way, then hide or show the Dock" width="100%"></p>

The technical details, if you're curious:

- A timer runs about ten times a second while windows are changing, and four times a second when nothing is. It reads the on-screen window list from macOS (`CGWindowListCopyWindowInfo`).
- It switches the Dock's auto-hide setting with the private `CoreDockSetAutoHideEnabled` function, which is instant and doesn't restart the Dock.
- The Dock's thickness is measured while it's visible and remembered, so the "is a window touching it?" answer is identical whether the Dock is showing or hidden. That avoids the flip-flopping some similar tools suffer from.
- Window sizes are changed through the Accessibility API. Maximised windows are tracked as Accessibility elements, so DockDipper knows when one is minimised or hidden and can restore it to full size when it returns.
- The green button is handled with a CoreGraphics event tap that watches left mouse clicks and swallows only the ones that land on a window's green button, or a double-click on empty title bar space. Clicks elsewhere pass straight through.

## Troubleshooting

**The green button still goes full screen.** Make sure both Accessibility and Input Monitoring are switched on for DockDipper, then quit and reopen it. Also check that no other app (such as Vorssaint) is trying to handle the green button.

**A permission is switched on but nothing works.** This can happen with a stale entry from an older build. Reset both and relaunch:

```
tccutil reset Accessibility com.example.DockDipper
tccutil reset ListenEvent com.example.DockDipper
```

**A window stops short of the bottom of the screen.** A few apps enforce a maximum window size and refuse to be stretched. If you hit one, please open an issue and say which app it is.

**The Dock is stuck hidden.** Choose **Dock Hiding: OFF** from the menu, or quit DockDipper. Either restores your normal Dock setting. If version 1.0 crashed or was force quit while the Dock was hidden, it can mistake hidden for your normal setting. To fix that, quit DockDipper, turn off **Automatically hide and show the Dock** in **System Settings > Desktop & Dock**, then reopen it. Version 1.1 and later recover on their own the next time they open.

**Something else is off.** Turn on the diagnostic log, repeat the problem, then attach the log to an issue:

```
defaults write com.example.DockDipper debug -bool true
```

Relaunch DockDipper, reproduce the problem, and read `~/Library/Logs/DockDipper.log`. Turn it off again with `defaults delete com.example.DockDipper debug`.

## Uninstall

1. Choose **Quit DockDipper** from the menu, which puts your Dock setting back.
2. Switch off **Launch at Login** first if you turned it on.
3. Delete `DockDipper.app`.
4. Optional clean-up:
   ```
   tccutil reset Accessibility com.example.DockDipper
   tccutil reset ListenEvent com.example.DockDipper
   defaults delete com.example.DockDipper
   ```

## Limitations

- **It relies on a private macOS function** (`CoreDockSetAutoHideEnabled`), like IntelliDock does. That's why it can't be on the App Store, and a future macOS update could break it until it's patched.
- **It isn't notarised.** The release is signed ad hoc, not with a paid Apple Developer ID, so macOS shows a warning the first time you open it. The source is here so you can build it yourself instead.
- **Lightly tested.** It was developed and tested by one person on one Apple Silicon Mac. Second monitors were tested with simulated displays only (standard, ultrawide and portrait). A Dock on the left or right, and unusual apps, haven't been tested thoroughly.
- **Apple Silicon only** for the prebuilt download. Intel Macs can build from source.
- **No professional security audit.** It was written by an AI assistant. Read the source if you want to be sure.

## Credits

- Built with [Claude](https://claude.ai) by Anthropic.
- Inspired by [IntelliDock](https://mightymac.app/intellidock/) by MightyMac. DockDipper is an independent project and isn't affiliated with it.

## Licence

[MIT](LICENSE). You're free to use, copy, modify and share it, with no warranty.
