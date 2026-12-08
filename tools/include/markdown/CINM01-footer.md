=== "Display Manager"

    Cinnamon uses **LightDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/cinnamon.desktop`
    - `/usr/share/xsessions/cinnamon2d.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/cinnamon.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/cinnamon.yaml): packages by tier and release
    - [`postinst/cinnamon.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/cinnamon.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf`
