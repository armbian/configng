=== "Display Manager"

    Cutefish uses **cutefish-dm** as its display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/cutefish-wayland.desktop`

=== "Repository"

    - `/etc/apt/sources.list.d/cutefish.list`
    - `/usr/share/keyrings/cutefish.gpg`

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/cutefish.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/cutefish.yaml): packages by tier and release
    - [`postinst/cutefish.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/cutefish.sh): setup after install

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/cutefish-dm.conf`
