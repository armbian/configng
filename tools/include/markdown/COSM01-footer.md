=== "Display Manager"

    COSMIC uses **cosmic-greeter** on greetd as its display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/cosmic.desktop`

=== "Configuration"

    - `/usr/share/cosmic/`: COSMIC defaults, replaced on update
    - `~/.config/cosmic/`: your settings

=== "App store"

    COSMIC Store installs apps from Flathub and from the apt repositories.

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/cosmic.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/cosmic.yaml): packages by tier and release
    - [`postinst/cosmic.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/cosmic.sh): setup after install
    - [`branding/cosmic/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/cosmic): default settings

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers

    COSMIC comes from the Pop!_OS archive. Armbian mirrors it in armbian/external: [`cosmic-noble`](https://github.com/armbian/external/blob/main/mirror/cosmic-noble.yaml) and [`cosmic-resolute`](https://github.com/armbian/external/blob/main/mirror/cosmic-resolute.yaml). The desktop packages:

    - `cosmic-session`: session, pulls in the parts below
    - `cosmic-comp`: compositor
    - `cosmic-panel`: panel and dock
    - `cosmic-applets`: panel applets
    - `cosmic-app-library`: app library
    - `cosmic-launcher`: launcher
    - `cosmic-workspaces`: workspace overview
    - `cosmic-bg`: wallpaper service
    - `cosmic-notifications`: notifications
    - `cosmic-osd`: on-screen display
    - `cosmic-osk`: on-screen keyboard
    - `cosmic-idle`: idle and screen lock
    - `cosmic-settings`: settings app
    - `cosmic-settings-daemon`: settings daemon
    - `cosmic-randr`: display setup
    - `cosmic-files`: file manager
    - `cosmic-screenshot`: screenshots
    - `cosmic-icons`: icon theme
    - `cosmic-greeter`: login screen
    - `xdg-desktop-portal-cosmic`: desktop portal

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/greetd/armbian-autologin.toml`
    - `/etc/systemd/system/cosmic-greeter.service.d/armbian-autologin.conf`
