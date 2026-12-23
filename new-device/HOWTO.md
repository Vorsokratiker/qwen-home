# Add a new Qwen Code device (Windows or Linux)

The new computer joins your private network and then uses the model on the laptop. You need about 10 minutes.

## Once, before the first device

You need a [Headscale](https://headscale.net) server with the laptop in its network, and port 8080 of the laptop shared with the network
(`tailscale serve --bg --tcp 8080 tcp://127.0.0.1:8080`).

- Fill in your server and your laptop at the top of `install-linux.sh` and `install-windows.ps1`. The placeholders do not work.
- `add-device` on the Headscale server: `install-server.sh` (in `../install`) puts it there; by hand, copy it to `/usr/local/sbin` and
  set `OWNER` (your Headscale user) and `KEEP` in it.
- Limit what devices may do with an access policy in Headscale. Without one, every device reaches every port of every other:

      {
        "hosts": { "laptop": "100.64.0.1/32" },
        "acls": [
          { "action": "accept", "src": ["*"], "dst": ["laptop:8080"] },
          { "action": "accept", "src": ["laptop"], "dst": ["me@:*"] },
        ],
      }

## Before you start

- The laptop is on and in text mode (model mode). Otherwise everything installs, but the model does not answer yet.
- Copy the script for the new computer onto it, for example with a USB stick or by email. The scripts contain no passwords.
  - Windows 10/11: `install-windows.ps1`
  - Linux: `install-linux.sh`

## Step 1: make a one-time key on the Headscale server

On the laptop:

    ssh root@headscale.example.com add-device                # for one of your own devices
    ssh root@headscale.example.com add-device new anna       # for another person's device (here: anna)

It prints a key that works once and for one hour. Nothing else has to be allowed on the server.

Send a key only through a private channel: whoever has it can join your network.

What a new device may do with the policy above: use the model (port 8080 on the laptop) and nothing else. The laptop can also reach
your own devices, but not the devices of other people.

## Step 2a: Windows

1. Open the folder with the script in the Explorer, click into the address bar, type `powershell` and press Enter.
2. Start the script:

       powershell -ExecutionPolicy Bypass -File .\install-windows.ps1

3. Allow the installation of Tailscale and Node.js when Windows asks.
4. Paste the key when the script asks for it (right click pastes; nothing is shown) and press Enter.
5. At the end there is a "Qwen Code" icon on the desktop. It works in the folder `qwen-work` in your user folder.

In a PowerShell window, type `qwen.cmd` instead of `qwen`: Windows blocks the other variant by default.

## Step 2b: Linux

1. Open a terminal in the folder with the script and start it as your normal user:

       bash install-linux.sh

2. Enter your sudo password when asked (Tailscale needs it).
3. Paste the key when the script asks for it (nothing is shown) and press Enter.
4. Open a new terminal, then:

       cd ~/qwen-work && qwen

## What the scripts do

1. Install Tailscale and connect it to your own Headscale server.
2. Install Node.js, if version 22 or newer is missing.
3. Install Qwen Code 0.30.6, the version tested with this model.
4. Write the model's settings to `.qwen/settings.json` in the user folder. An existing file is saved as a backup first
   and other settings in it are kept.

You can run a script again at any time, for example after an error.

## Manage devices

    ssh root@headscale.example.com add-device list           # all devices
    ssh root@headscale.example.com add-device remove NAME    # throw a device out (lost, sold, no longer needed)

## If something does not work

| Problem | What to do |
|---|---|
| "The server did not accept the key" | Keys work once and for one hour. Make a new one (step 1) and run the script again. |
| "already in another Tailscale network" | The computer uses Tailscale for something else, for example at work. Log out there only if it is not needed. |
| "the model does not answer" | Is the laptop on and in text mode? Is Tailscale connected on the new device? Test in its browser: `http://laptop.tailnet.example:8080/health` must show `ok`. |
| `qwen` is not found (Linux) | Open a new terminal. |
| Answers start very late | The model serves one person at a time and re-reads the conversation after someone else used it. |

## Good to know

- Qwen Code can change files and run commands on the new computer. Read what it asks before you allow it.
- The connection works from anywhere with internet.
- Tested: the Linux script on a Raspberry Pi with Debian 13 (with Tailscale already connected), and joining with a key separately.
  The Windows script has not been run on a Windows computer yet.
