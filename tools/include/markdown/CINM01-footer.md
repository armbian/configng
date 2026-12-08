=== "Display Manager"

    Cinnamon uses **LightDM** as its default display manager.

=== "Session files"

    - `/usr/share/xsessions/cinnamon.desktop`
    - `/usr/share/xsessions/cinnamon2d.desktop`

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/cinnamon.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/cinnamon.yaml): packages by tier and release
    - [`postinst/cinnamon.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/postinst/cinnamon.sh): setup after install

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers
    - [`greeters/lightdm/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/greeters/lightdm): LightDM login screen

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf`
