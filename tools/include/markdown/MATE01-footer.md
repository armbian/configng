=== "Display Manager"

    MATE uses **LightDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/mate.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/mate.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/mate.yaml): packages by tier and release
    - [`postinst/mate.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/mate.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf`
