=== "Display Manager"

    Cutefish uses **cutefish-dm** as its display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/cutefish-wayland.desktop`

=== "Repository"

    - `/etc/apt/sources.list.d/cutefish.list`
    - `/usr/share/keyrings/cutefish.gpg`

=== "Packages"

    Armbian definition:

    - [`yaml/cutefish.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/cutefish.yaml): packages by tier and release
    - [`postinst/cutefish.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/cutefish.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/cutefish-dm.conf`
