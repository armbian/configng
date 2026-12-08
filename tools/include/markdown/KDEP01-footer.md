=== "Display Manager"

    KDE Plasma uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/plasma.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/kde-plasma.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/kde-plasma.yaml): packages by tier and release
    - [`postinst/kde-plasma.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/kde-plasma.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
