=== "Display Manager"

    COSMIC uses **cosmic-greeter** on greetd as its display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/cosmic.desktop`

=== "Configuration"

    - `/usr/share/cosmic/`: COSMIC defaults, replaced on update
    - `~/.config/cosmic/`: your settings

=== "App store"

    COSMIC Store installs apps from Flathub and from the apt repositories.

=== "Packages"

    COSMIC comes from the Pop!_OS archive. Armbian mirrors it in [armbian/external](https://github.com/armbian/external):

    - Ubuntu noble: [`cosmic-noble`](https://github.com/armbian/external/blob/main/mirror/cosmic-noble.yaml)
    - Ubuntu resolute: [`cosmic-resolute`](https://github.com/armbian/external/blob/main/mirror/cosmic-resolute.yaml)

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/greetd/armbian-autologin.toml`
    - `/etc/systemd/system/cosmic-greeter.service.d/armbian-autologin.conf`
