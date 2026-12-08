=== "Display Manager"

    KDE Neon uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/plasma.desktop`
    - `/usr/share/xsessions/plasmax11.desktop`

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/kde-neon.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/kde-neon.yaml): packages by tier and release
    - [`postinst/kde-neon.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/kde-neon.sh): setup after install

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers
    - [`greeters/sddm/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/greeters/sddm): SDDM login screen theme

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
