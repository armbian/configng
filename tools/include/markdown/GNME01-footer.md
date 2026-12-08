=== "Display Manager"

    GNOME uses **GDM3** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/gnome.desktop`

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/gnome.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/gnome.yaml): packages by tier and release
    - [`postinst/gnome.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/gnome.sh): setup after install

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers
    - [`branding/gdm/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/gdm): GDM login screen

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/gdm3/custom.conf`
