=== "Display Manager"

    GNOME uses **GDM3** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/gnome.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/gnome.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/gnome.yaml): packages by tier and release
    - [`postinst/gnome.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/gnome.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/gdm3/custom.conf`
