=== "Display Manager"

    i3 uses **LightDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/i3.desktop`

=== "Packages"

    Armbian definition:

    - [`yaml/i3-wm.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/i3-wm.yaml): packages by tier and release
    - [`postinst/i3-wm.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/i3-wm.sh): setup after install

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf`
