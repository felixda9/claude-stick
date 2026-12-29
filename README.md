<h1 align="center">Claude Stick</h1>

<p align="center">Plug it into any computer and let Claude Code on your laptop take care of it.</p>

<p align="center">
  <img src="https://img.shields.io/badge/Raspberry%20Pi-Zero%20W-C51A4A?style=flat-square" alt="Raspberry Pi Zero W">
  <img src="https://img.shields.io/badge/Windows-11-0078D4?style=flat-square" alt="Windows 11">
  <img src="https://img.shields.io/badge/Linux-any-E9A820?style=flat-square" alt="Linux">
  <img src="https://img.shields.io/badge/macOS-untested-6e7781?style=flat-square" alt="macOS, untested">
  <img src="https://img.shields.io/badge/status-in%20progress-6e7781?style=flat-square" alt="In progress">
  <img src="https://img.shields.io/badge/license-MIT-lightgrey?style=flat-square" alt="MIT license">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/diagram-dark.svg">
    <img src="assets/diagram-light.svg" alt="Your laptop connects to the stick over Wi-Fi, and the stick plugs into any computer by USB" width="760">
  </picture>
</p>

> [!NOTE]
> Work in progress. The list at the bottom says what is tested. The first release is coming soon, so the downloads are not there yet.

## What it does

- **Commands and files:** a real shell on the computer, not only a picture of its screen.
- **Copies of any size:** checked when they arrive, and they continue after a lost connection.
- **Screen, keyboard and mouse:** Claude sees and controls it, and you can watch live in a browser.
- **Computers that don't start:** the stick can be a USB rescue drive.
- **BIOS and login screens:** with a cheap HDMI capture card in your laptop.
- **Internet:** the stick can share its Wi-Fi with the computer. Off until you ask for it.

The computer needs no internet, no account and nothing installed.

## Set it up

You need a Raspberry Pi Zero W, a microSD card, a USB data cable, and a Windows 11 laptop with [Claude Code](https://claude.com/claude-code).

1. Write `claude-stick.img.xz` from the [releases](https://github.com/felixda9/claude-stick/releases) to the card with [Raspberry Pi Imager](https://www.raspberrypi.com/software/).
2. Plug the Pi's **USB** port (not **PWR**) into your laptop and wait two minutes.
3. Download this repo and run this in its folder:

   ```powershell
   .\stick setup
   ```

The stick now only lets this laptop in.

## Use it

1. Plug the stick into a computer.
2. Start the helper there. It runs in a window you can see, and closing it disconnects Claude.

   | | |
   |---|---|
   | Windows, in PowerShell | `iex (irm 10.55.0.1)` |
   | Linux and macOS | `curl 10.55.0.1 \| sh` |

3. Ask Claude Code on your laptop to use the stick.

On your laptop you can also run:

| | |
|---|---|
| `.\stick view` | Watch and control the screen in your browser |
| `.\stick push FROM TO` | Copy a file or folder to the computer |
| `.\stick pull FROM TO` | Copy a file or folder from it |
| `.\stick tailscale` | Reach the stick from anywhere, and from your phone |
| `.\stick doctor` | Check everything and say what to fix |
| `.\stick update` | Put a newer version of this repo on the stick |

Without Wi-Fi, your laptop starts a private hotspot that only the stick knows.

## When the computer does not start

**Rescue drive:** a small Linux that starts from the stick, so Claude can repair the computer.

1. Once: download `rescue.img` from the [releases](https://github.com/felixda9/claude-stick/releases) and run `.\stick rescue rescue.img`.
2. Plug the stick into the computer and ask Claude to switch it to rescue mode.
3. Start the computer from the USB drive, usually with F12. The helper opens by itself there.

**BIOS and login screens:** connect the computer's HDMI output to a capture card in your laptop, run `winget install Gyan.FFmpeg` once, and ask Claude to look at the screen. You type the passwords yourself.

## Progress

- [x] Commands, files, screen and mouse on Windows 11
- [x] Copies of any size
- [x] Live screen in the laptop's browser
- [x] Linux helper
- [x] 21 keyboard layouts
- [x] Card protected, so it is safe to unplug at any time
- [x] Shared internet
- [ ] Ready-made image that pairs by itself
- [ ] Rescue drive on a real computer
- [ ] Live screen on a phone
- [ ] HDMI capture card
- [ ] macOS helper on a real Mac
- [ ] Accurate mouse with several screens
- [ ] Helper that opens by itself

## Safety

Only use it on computers you own or are allowed to manage. The stick only lets in the laptop it is paired with, by SSH key, and the helper window shows everything Claude does.

To give the stick to another laptop, put an empty file named `pair` on the small partition of its card.

## License

[MIT](LICENSE). Unofficial project, not affiliated with Anthropic.
