![Skyport Panel Logo](https://i.imgur.com/SU7QypZ.png)

![GitHub contributors](https://img.shields.io/github/contributors/skyport-team/panel?style=for-the-badge)
![GitHub forks](https://img.shields.io/github/forks/skyport-team/panel?style=for-the-badge)
![GitHub stars](https://img.shields.io/github/stars/skyport-team/panel?style=for-the-badge)
![GitHub issues](https://img.shields.io/github/issues/skyport-team/panel?style=for-the-badge)
![GitHub license](https://img.shields.io/github/license/skyport-team/panel?style=for-the-badge)
![GitHub last commit](https://img.shields.io/github/last-commit/skyport-team/panel?style=for-the-badge)

> [!IMPORTANT]  
> Skyport 2 is coming from the original team behind Skyport and Argon. This repository is for Skyport v0.x and will be deprecated in the future. Learn more via https://github.com/foundryoss/skyport and https://discord.gg/9MCWSMYTwW

# Skyport Panel

**Skyport Panel** is an open-source control panel built by the [Skyport Team](https://github.com/skyport-team) for managing game servers and apps using Node.js, Express, and Docker.

It aims to be a simple and efficient solution for hosting and managing instances with a clean web interface and container-based deployment.

- Documentation: [skyport.dev](https://skyport.dev)
- Community Support (unofficial): [Join our Discord](https://discord.gg/kVtDQrrwcc)

## Configuration

Rename `example_config.json` to `config.json` and edit file in the root directory to set up the application settings including the database connection and port.

## Usage

Navigate to `http://localhost:<port>` to access the Skyport Panel. Log in with your user credentials to manage and view instances.

## Installation

The interactive `install.sh` installer supports Debian and Ubuntu systems running systemd. Run it as root (or with `sudo`) to install the Panel, the Daemon, or both. The Panel can be published over HTTP, HTTPS with Let's Encrypt, or through a Cloudflare Tunnel. Panel setup seeds the image catalogue and prompts for the initial administrator username, email, and password.

The installer installs the required system packages, clones the selected component(s) under `/opt/skyport`, creates systemd services, and generates secure application keys. It reports installation steps and errors, then checks whether the Panel responds locally. Re-run the installer to check service status, update whichever components are installed, or uninstall. Panel updates use the `leapofaithfailed/panel` repository; Daemon updates use `skyport-team/skyportd`. For HTTPS, the hostname must resolve to the server and ports 80 and 443 must be reachable. For Cloudflare Tunnel, you can reuse a tunnel already connected to this server or provide a token to install one. Configure its public hostname to route to `http://127.0.0.1:8080`; a new tunnel's token is stored by cloudflared's system service.

```bash
sudo bash install.sh
```

HTTP does not encrypt traffic and should only be used on trusted networks. Installing the Daemon grants its service account access to Docker, which is effectively root access. After installation, add and configure the Daemon as a node in the Panel's admin interface. Uninstall asks for confirmation, removes Skyport-managed containers and server files, and preserves Docker itself, Docker images, shared system packages, Cloudflare Tunnel, and TLS certificates.

## Contributing

Contributions are welcome! Fork the repo and open a pull request.
Bug reports and feature suggestions are also appreciated.

## License

(c) 2024 Matt James and contributors. All rights reserved. Licensed under the MIT License.
