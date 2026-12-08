=== "Display Manager"

    KDE Neon uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/plasma.desktop`
    - `/usr/share/xsessions/plasmax11.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/kde-neon.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/kde-neon.yaml): packages by tier and release
    - [`postinst/kde-neon.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/kde-neon.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
