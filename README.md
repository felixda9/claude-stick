<h1 align="center">Claude Stick</h1>

<p align="center">Plug it into any computer and let Claude Code on your laptop take care of it.</p>

<p align="center">
  <img src="https://img.shields.io/badge/Raspberry%20Pi-Zero%20W-C51A4A?style=flat-square" alt="Raspberry Pi Zero W">
  <img src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4?style=flat-square" alt="Windows 10 | 11">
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
> Work in progress. Commands, files, screenshots and the mouse work on a real Pi Zero W with Windows 11.

## How it works

- The stick shows up as a keyboard, mouse, serial port and network adapter.
- A small helper runs on the computer, in a window you can see.
- Claude works through that helper as the logged-in user.

The other computer needs no internet, no account and nothing installed.

## Use it

1. Plug the stick into a computer and wait about a minute.
2. Open PowerShell on that computer and run:

   ```powershell
   iex (irm 10.55.0.1)
   ```

3. Ask Claude Code on your laptop to use the stick.

Close the helper window to disconnect.

## Away from home

- **No Wi-Fi:** your laptop starts a private hotspot that only the stick knows.
- **Tailscale:** reach the stick from anywhere it has internet. Add it once:

  ```powershell
  powershell -ExecutionPolicy Bypass -File laptop\stick.ps1 tailscale
  ```

## Progress

- [x] USB keyboard, mouse, serial and network
- [x] Commands, files, screenshots and mouse on Windows
- [x] Claude Code connection (MCP)
- [x] Home Wi-Fi
- [x] Private laptop hotspot
- [x] Tailscale
- [ ] Safe to unplug at any time
- [ ] Accurate mouse with several screens
- [ ] Helper that opens by itself
- [ ] Live screen and control from a laptop or phone
- [ ] BIOS and login screens, with an HDMI capture card
- [ ] Linux and macOS helpers

## Build it

You need a Pi Zero W, a microSD card and a USB data cable. Run these on Ubuntu or WSL.

1. Download and extract [Raspberry Pi OS Lite (32-bit)](https://www.raspberrypi.com/software/operating-systems/).
2. Make a key and a console password:

   ```bash
   ssh-keygen -t ed25519 -f claude_stick
   openssl rand -hex 10 > password.txt
   ```

3. Build the image:

   ```bash
   sudo bash image/build.sh raspios-lite.img stick.img claude_stick.pub password.txt
   ```

4. Write `stick.img` to the card with [Raspberry Pi Imager](https://www.raspberrypi.com/software/).
5. Copy `claude_stick` to the `.ssh` folder in your Windows user folder.
6. Plug the Pi's **USB** port (not **PWR**) into your laptop, wait a minute and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File laptop\stick.ps1 setup
   ```

## Test the helper

On Windows:

```powershell
python tests\test_helper_windows.py
```

## Safety

Only use it on computers you own or are allowed to manage. Access to the stick is by SSH key only, and closing the helper window disconnects it.

## License

[MIT](LICENSE). Unofficial project, not affiliated with Anthropic.
