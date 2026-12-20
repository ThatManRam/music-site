# Hardened LAN Music Server

## 1. Install dependencies

sudo apt update
sudo apt install ffmpeg python3-venv

cd /path/to/music-downloader
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

## 2. Create a password hash

Run:

python3 -c "from werkzeug.security import generate_password_hash; print(generate_password_hash(input('Password: '), method='scrypt'))"

Copy the resulting hash into MUSIC_APP_PASSWORD_HASH.

## 3. Create a random Flask secret

Run:

python3 -c "import secrets; print(secrets.token_urlsafe(48))"

Copy the result into MUSIC_APP_SECRET_KEY.

## 4. Export the configuration

Do NOT commit the real environment file.

export MUSIC_APP_USERNAME="ram"
export MUSIC_APP_PASSWORD_HASH='YOUR_HASH'
export MUSIC_APP_SECRET_KEY='YOUR_RANDOM_SECRET'
export MUSIC_BIND="0.0.0.0"
export MUSIC_PORT="5000"
export MUSIC_COOKIE_SECURE="0"
export MUSIC_STATE_DIR="$PWD/state"

mkdir -p "$MUSIC_STATE_DIR"

## 5. Start for LAN testing

source .venv/bin/activate
python3 app.py

Find your LAN IP:

hostname -I

Then from another device on the same LAN:

http://YOUR_LAN_IP:5000

## 6. Firewall

Example for a 192.168.1.0/24 LAN:

sudo ufw allow from 192.168.1.0/24 to any port 5000 proto tcp

Do not port-forward TCP 5000 from the internet.

## 7. Production-style server

Do not use Flask's development server as the long-term deployment.

With the virtual environment active:

gunicorn \
  --workers 1 \
  --threads 4 \
  --bind 0.0.0.0:5000 \
  --access-logfile - \
  --error-logfile - \
  app:app

Keep workers at 1 because the built-in rate limiter and download lock are process-local.

## 8. HTTPS

For real password protection over Wi-Fi, use HTTPS. Otherwise login credentials and session traffic travel over plain HTTP.

When HTTPS is configured:

export MUSIC_COOKIE_SECURE=1

Do not enable this while accessing the server over HTTP, or the login cookie will not be sent.

### HTTPS with Tailscale

1. In the Tailscale admin console (DNS page), enable **HTTPS Certificates**.
2. Publish the site on the tailnet (certificates are issued and renewed automatically):

   ```bash
   sudo tailscale serve --bg --https=443 http://127.0.0.1:5000
   tailscale serve status
   ```

3. In `.env`, set `MUSIC_COOKIE_SECURE=1` and `MUSIC_TRUSTED_PROXIES=127.0.0.1`, then `sudo systemctl restart music-site`.

The site is then at `https://<machine>.<tailnet>.ts.net`. `MUSIC_TRUSTED_PROXIES` lets the login rate limiter see each device's real tailnet IP instead of `127.0.0.1`; leave it empty if nothing proxies to the app. Plain `http://<lan-ip>:5000` logins stop working while `MUSIC_COOKIE_SECURE=1`.

## Security notes

- Only HTTPS YouTube/SoundCloud hosts are accepted by the downloader.
- User-controlled paths are resolved and checked against the configured music roots.
- Symlinks are rejected for served/moved files and playlist directories.
- Playlist names are allow-listed.
- Only MP3 files are served/moved.
- Request bodies are size-limited.
- Downloads are rate-limited. Single-track downloads remain sequential; playlist entries are processed concurrently with a bounded worker pool (default 3).
- Download size and time are bounded.
- CSRF protection is required for state-changing authenticated requests.
- Session cookies are HttpOnly and SameSite=Strict.
- Security response headers are set globally.
- Never run the server as root.
- Never expose port 5000 directly to the internet.
- Do not commit .env or real password hashes/secrets to Git.

## Download limits

- Tracks must be shorter than 30 minutes. Tracks that are 30:00 or longer are skipped before the audio download begins.

## 9. Live browser authentication and playlist progress

The application reads YouTube authentication cookies directly from the browser at
download time. The recommended setup is Firefox running as the same `kiosk` user
that runs the music service:

    MUSIC_YOUTUBE_BROWSER="firefox"
    MUSIC_YOUTUBE_BROWSER_PROFILE=""
    MUSIC_YOUTUBE_BROWSER_CONTAINER=""

Leaving the Firefox profile blank matches `--cookies-from-browser firefox`, so
yt-dlp uses the most recently accessed Firefox profile. No `cookies.txt` file is
created or stored by the application. yt-dlp documents `cookiesfrombrowser` as
the Python API equivalent of `--cookies-from-browser`, and its Firefox reader
works by copying the live cookies database before reading it.

Because browser cookies belong to the browser account, run the service as the
`kiosk` user if Firefox also runs as `kiosk`. The application should never run as
root. If Firefox is open, yt-dlp can read a temporary copy of the browser cookie
database rather than requiring the Firefox database to be unlocked.

Deno remains enabled for YouTube JavaScript challenge solving. The executable can
be configured with:

    MUSIC_DENO_PATH="/home/pi/.deno/bin/deno"

The app keeps the authenticated-first YouTube strategy. If an authenticated
request fails with a session/client-sensitive availability error, it retries
without browser cookies using yt-dlp's normal public client selection. Private,
members-only, removed, and authentication-required failures are not incorrectly
converted into anonymous retries.

The web downloader now runs as a background job. The browser polls a protected
status endpoint and displays both overall playlist progress (`completed / total`)
and the current track's yt-dlp byte progress. This keeps the page responsive
while the existing bounded parallel playlist workers continue processing entries.

## 10. Music locations

Configure the music roots only through `MUSIC_PATHS`; do not hard-code drive
paths in `app.py`:

    MUSIC_PATHS="/mnt/CENMATE_250GB/music:/mnt/CENMATE_640GB/music"

The application loads them as:

    MUSIC_LOCATIONS = [
        Path(path).expanduser().resolve()
        for path in os.environ.get("MUSIC_PATHS", "").split(":")
        if path.strip()
    ]

The colon-separated form allows additional mounted music locations to be added
without changing application code.

Some YouTube formats may still be unavailable because they require a GVS PO Token.
That warning does not necessarily prevent a download; yt-dlp can select another
usable format. The application does not hard-code or store PO Tokens.

## SoundCloud / YouTube download fix

This build keeps the original submitted URL for the actual download. This is important for SoundCloud share links such as `https://on.soundcloud.com/...`, because yt-dlp may expose an internal/embed URL in extracted metadata that is not itself a downloadable URL.

The build also:

- allows `on.soundcloud.com` through URL validation;
- resolves `on.soundcloud.com` share links to their canonical `soundcloud.com` URL before handing them to yt-dlp;
- keeps YouTube and SoundCloud explicitly allowlisted;
- keeps the existing authenticated YouTube cookie/Deno path and public YouTube fallback;
- enables verbose yt-dlp diagnostics by default through `MUSIC_YTDLP_VERBOSE=1`;
- allows verbose logging to be disabled with `MUSIC_YTDLP_VERBOSE=0`.

For a systemd deployment, verbose yt-dlp output will appear in:

```bash
sudo journalctl -u music-site -f
```

## Library behavior

The Library page does not load every MP3 when it opens. It first loads only the available playlist names, then fetches the songs for the selected playlist on demand.

Songs in the selected playlist can be renamed or deleted from the Library page. Rename keeps the `.mp3` extension controlled by the server and stays inside the current playlist directory. Delete permanently removes the selected MP3 after confirmation.

The Player page still uses the complete library view because it is intended to expose the combined player library.

New downloads and new playlists are placed on the music drive with the most free space (a drive needs at least 2 GB free). A playlist can exist on more than one drive; the Library and Player pages show the songs from all of them together.

Moving a song keeps it on the same drive whenever the destination playlist exists there (a simple rename); only otherwise is it copied to another drive. A playlist that becomes empty after a move is kept; delete playlists explicitly with **Delete playlist**.

The Player and Library pages can sort a playlist by **Recently added**, **Oldest added**, **Title A–Z** or **Title Z–A**. The browser remembers the choice, and both pages share it. Playing a song queues the playlist in that order, and changing the sort while a playlist plays reorders what plays next without interrupting the current song. "Added" is the MP3's modification time, which downloads set to the download time and which moves and renames keep.


## Downloader Reset button

The Downloader page now has a **Reset** button in the top-right navigation. It:

1. asks for confirmation;
2. sends an authenticated, CSRF-protected request to `/api/reset`;
3. starts the `reset.sh` file from the same directory as `app.py` without waiting for it to finish;
4. writes the script's output to `state/reset.log` (or the configured `MUSIC_STATE_DIR/reset.log`).

The project-local `reset.sh` should contain the reset commands you want to run, for example:

```bash
#!/bin/bash
set -e
cd "$(dirname "$0")"
git pull
sudo systemctl restart music-site
```

Make it executable with:

```bash
chmod +x reset.sh
```

The button does **not** embed the reset commands in the Flask application; it runs the `reset.sh` file that is present beside `app.py`. This means updating `reset.sh` on the Raspberry Pi changes what the button runs.

Because `reset.sh` restarts the service, the endpoint deliberately returns before the script completes. If the service account needs `sudo` permission for `systemctl restart music-site` or permission to run `git pull`, configure those permissions for the account running the music service.

Note: the hardened systemd unit in this repository makes the application directory
read-only (`ReadOnlyPaths`) and sets `NoNewPrivileges=true`. With that unit a
`reset.sh` that runs `git pull` or `sudo systemctl restart ...` will fail. `reset.sh`
itself is not part of this repository, so create it on the Pi (and add it to
`.gitignore` if it should stay local) or relax those two settings for the reset use case.

## 11. Running as a systemd service

The unit file in the repository is `music-downloader.service`; install it under the
name used elsewhere in this README (`music-site`):

    sudo mkdir -p /etc/music-downloader /var/lib/music-downloader
    sudo cp .env.example /etc/music-downloader/music-server.env   # then edit the values
    sudo chown root:kiosk /etc/music-downloader/music-server.env
    sudo chmod 640 /etc/music-downloader/music-server.env
    sudo chown kiosk:kiosk /var/lib/music-downloader
    sudo cp music-downloader.service /etc/systemd/system/music-site.service
    sudo systemctl daemon-reload
    sudo systemctl enable --now music-site

Adjust `User=`, `WorkingDirectory=`, the `ExecStart` path and the `ReadWritePaths=`
lines to match your Pi. The music drives must be mounted before the service starts;
a music directory that does not exist is skipped (with a warning in the log) instead
of being created on the SD card.

## Known limitations

- Playlist names are limited to ASCII letters, digits, spaces and `_ ( ) ' & . -`.
  A YouTube playlist whose title is in another script gets underscores in the
  automatically created playlist name.
- Track titles are stored as file names, truncated to a filesystem-safe length.
- Rate limiting and the download lock are in-process, so keep Gunicorn at one worker.

## Installing everything on a new machine

`install.sh` sets up the Dockerised music site and the kiosk (LightDM + Firefox kiosk
session, portal, idle logout, optional Proton VPN with kill switch) on a Debian/Ubuntu/
Raspberry Pi OS box:

```
git clone <this repo> ~/music-site && cd ~/music-site
sudo ./install.sh --music-paths /mnt/a/music:/mnt/b/music \
    --vpn-pool ~/proton-profiles --vpn-auth ~/proton.auth
sudo reboot
```

Omit `--vpn-pool/--vpn-auth` to skip the VPN and kill switch. `--no-kiosk` / `--no-music`
install only one half. Add `--remote` for [remote view](#remote-view-over-tailscale). The VPN
profiles and credentials are never stored in this repo.
The kiosk user must be named `kiosk`. The kill switch blocks Docker's bridge network, so
the music container runs with host networking.

## Background

The login page, music pages and kiosk portal use the looping galaxy animation in `static/galaxy.gif`
(styled by `static/galaxy.css`; `install.sh` also copies the GIF next to the portal). Replace the GIF
to change it; on slow hardware such as a Raspberry Pi, use a smaller/shorter one.

The console login screen (LightDM) plays a looping heat-wave animation from
`kiosk/share/greeter/heatwave.gif`. `lightdm-gtk-greeter` can only show a still image, so
`kiosk/libexec/kiosk-greeter` is a small greeter built on `gir1.2-lightdm-1` that animates the GIF behind a
login card. If it fails to start it hands over to the stock GTK greeter (showing `heatwave.png`). `install.sh`
enables it only when `lightdm-gtk-greeter` is installed; delete `/etc/lightdm/lightdm.conf.d/51-kiosk-greeter.conf`
and restart LightDM to go back to the stock greeter.

## Staying awake

The kiosk machine never sleeps or blanks: `install.sh` masks the suspend/hibernate targets, installs
`/etc/systemd/logind.conf.d/50-kiosk-no-sleep.conf` (sleep button, lid and idle actions ignored) and
`/etc/lightdm/lightdm.conf.d/52-kiosk-no-blank.conf` (no screensaver/DPMS on the login screen; the kiosk
session disables them itself). The only scheduled restart is the maintenance reboot below. Signed-in
kiosk sessions are still logged out after 2 hours without input or audio
(`IDLE_TIMEOUT` in `kiosk-session-watch.service`).

## Automatic updates

`kiosk-maintenance.timer` runs at 04:00 every 3 days (the 1st, 4th, 7th, ... of the month). It waits
until the kiosk is free: no audio playing, and either nobody signed in or the session idle for 30 minutes.
Then it closes the kiosk screen and:

1. upgrades all apt packages (`full-upgrade`, keeping your edited config files), then autoremoves;
2. refreshes snaps (Ubuntu's Firefox can't update while it's running) and flatpaks, if installed;
3. rebuilds the music site's Docker image with `--pull --no-cache`, so the Python base image, ffmpeg
   and yt-dlp are current;
4. reboots, which applies kernel updates and frees Firefox's memory.

If the kiosk is still busy after 3 hours, it skips until the next window. A missed window (machine off)
isn't made up at boot. Ubuntu's daily unattended security updates still run in between.

Settings go in `/etc/default/kiosk-maintenance`: `MAX_WAIT_MIN`, `IDLE_SECS`, and `REBOOT=0` to restart
the music site and login screen instead of rebooting. Run an update now without rebooting with
`sudo systemd-run --wait -u kiosk-maintenance-now kiosk-maintenance --no-reboot`. Check the next run with
`systemctl list-timers kiosk-maintenance.timer`, and the logs with `journalctl -t kiosk-maintenance`.

## Network auto-recovery

The kiosk brings itself back after a router or Wi-Fi outage. Ubuntu's NetworkManager on its own gives up
after 4 attempts and can wedge if the Wi-Fi card's scan gets stuck. To stop that, `install.sh` installs:

- `/etc/NetworkManager/conf.d/kiosk-wifi.conf`: retry autoconnect forever, Wi-Fi power saving off.
- `kiosk-net-watchdog.timer`: every 30 s, pings the router. While the router can't be reached it escalates:

  | Time without the router | Action |
  |---|---|
  | 1 min, then every minute | Reconnect the saved Wi-Fi network |
  | 5 min, then every 10 min | Restart wpa_supplicant/NetworkManager |
  | 10 min, then every 10 min | Reset the Wi-Fi driver |
  | 30 min | Reboot, at most once per outage |

  When the network is back, it restarts the VPN tunnel on the same server and starts any stopped
  `tailscaled`/`docker`/`music-site` services.
- `openvpn-client@proton.service.d/restart.conf`: the VPN client restarts itself if it exits.

While the router is unreachable the VPN status shows `offline`, and those failures don't trigger a
switch to another VPN server. Override the timings in `/etc/default/kiosk-net-watchdog`, for example
`REBOOT_AFTER=0` to never reboot. See the header of `kiosk/sbin/kiosk-net-watchdog` for all settings.
Watch the logs with `journalctl -t kiosk-net -t kiosk-vpn`.

## Remote view over Tailscale

`sudo ./install.sh --remote` lets you watch, and optionally control, the kiosk screen from your
Tailscale devices in a web browser:

- Open `https://<kiosk tailscale name>:8443/` (for example `https://music.tail2872bd.ts.net:8443/`)
  and choose **Watch** (view only) or **Control** (keyboard and mouse). It shows the login screen
  and the kiosk session as they appear on the monitor.
- Two passwords: the **view** password can only watch. The **control** password also sends
  keyboard and mouse input, and the server enforces this whichever button you pick. Show them with
  `sudo kiosk-remote-passwd --show`. Run `sudo kiosk-remote-passwd` to make new ones (this
  disconnects current viewers). VNC uses at most 8 characters of each password.
- `x11vnc` (`kiosk-vnc.service`) and the noVNC web viewer (`kiosk-novnc.service`) listen on
  127.0.0.1 only and are restricted to loopback by systemd. `tailscale serve --https=8443`
  publishes the viewer with HTTPS to your tailnet only, so it can't be reached from the LAN or the
  internet. If Tailscale wasn't connected during install, run
  `sudo tailscale serve --bg --https=8443 http://127.0.0.1:6080` afterwards.
- To turn it off: `sudo tailscale serve --https=8443 off` and
  `sudo systemctl disable --now kiosk-vnc kiosk-novnc`.
