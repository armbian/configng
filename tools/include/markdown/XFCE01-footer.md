=== "Display Manager"

    Xfce uses **LightDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/xfce.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/xfce.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/xfce.yaml): packages by tier and release
    - [`postinst/xfce.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/xfce.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf`
