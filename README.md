<img src="brand/icon.png" width="112" alt="Hold-Up icon">

# Hold-Up

Hold a key and your Mac's trackpad becomes a control pad. Let go and it is a trackpad again. Free and open source.

- **Left edge:** slide for brightness.
- **Right edge:** slide for volume.
- **Six buttons in the middle:** move to one, then lift your finger. Media controls, Mission Control, screenshots, or any app you choose.
- **Changed your mind?** Let go of the key before lifting your finger.

The hold key is Right Command, or Right Option if you prefer. Change it, and the buttons, from the Hold-Up icon in the menu bar.

## Install

You need macOS 12 or later, a built-in trackpad or Magic Trackpad, and Apple's command line tools (`xcode-select --install`).

Download the source with **Code > Download ZIP** and unzip it. Then, in Terminal, go to that folder and run:

    bash build.sh

This builds Hold-Up, puts it in `/Applications` and opens it. Next, allow it in **System Settings > Privacy & Security**:

| macOS | Where |
| --- | --- |
| 27.3 or later | System & App Protection Override > + > Hold-Up > Override System Protections |
| 27.0 to 27.2 | Device Control and Data Access |
| 26 or earlier | Accessibility |

### Why it needs this permission

Hold-Up has to notice the held key in any app, and keep the pointer still while the pad is open. macOS only allows that with this permission, which is a powerful one. Hold-Up has no network code and does not record what you type. The code is short, so please read it before you allow it.

## Change it

| File | What it does |
| --- | --- |
| `HoldUp.m` | The app: key and trackpad input, actions, the on-screen pad and the menu |
| `pad_logic.h` | Turns finger positions into taps and slides |
| `tests.c` | Tests for `pad_logic.h` |
| `build.sh` | Builds and installs the app |
| `brand/` | Logo files |

To add a button action, add a line to `actionList()` and its behaviour to `runAction()`. Run the tests with:

    cc tests.c -o /tmp/tests && /tmp/tests

Then run `bash build.sh` again. With an Apple Development certificate in Xcode, the permission should carry over between builds. Without one, macOS asks for it again each time.

Bug reports and pull requests are welcome. Please include your macOS version and trackpad.

## Limits

- It uses private Apple frameworks (MultitouchSupport and DisplayServices), because no public ones exist for this. A macOS update could break it, and it cannot go on the App Store.
- Brightness works on built-in and Apple displays only.
- Some Bluetooth audio devices only have a few volume steps.

## Remove

Quit Hold-Up from the menu bar, delete `/Applications/Hold-Up.app`, and remove it from the permission list above.

## Licence

[MIT](LICENSE). Use it, change it and share it for free.
