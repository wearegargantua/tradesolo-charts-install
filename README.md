# Tradesolo Charts installer

Sets up your own server to run [Tradesolo Charts](https://tradesolo.io): the charting and scanning
terminal for small-cap traders, self-hosted, so your broker and data keys never leave your machine.

```bash
curl -fsSL https://raw.githubusercontent.com/wearegargantua/tradesolo-charts-install/main/install.sh | sudo bash
```

You'll need:

- **A server:** Ubuntu 22.04, 24.04 or 26.04, x86-64, at least 2 CPUs, 4 GB RAM and 40 GB disk (e.g. a Hetzner CX32).
- **A domain** pointed at it (an A record such as `charts.yourname.com`), for HTTPS.
- **Your tradesolo key**, from tradesolo.io → Tradesolo Charts.

The installer checks the server, installs Docker, downloads the app with your key, sets your password
(nothing is reachable before that) and serves it over HTTPS on your domain. Run it again any time to
repair or update; your data is kept.

After that, updates are one click: the update button in the app's header shows when there's a new version.
The app asks, and a small updater on the server (`/opt/tradesolo-charts/update.sh`, run by the systemd unit
`tradesolo-charts-update.path`) pulls it and restarts the app, going back to the previous version if the new one
doesn't start. The app itself has no access to Docker.

Everything it writes lives in `/opt/tradesolo-charts`. Useful commands:

```bash
docker logs -f tradesolo-charts                              # the app's log
docker exec -it tradesolo-charts /app/admin reset-password   # forgot the password
```

This repository is published automatically; please don't open pull requests here.
