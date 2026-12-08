=== "Display Manager"

    Hyprland uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/omarchy.desktop`

=== "Configuration"

    - `/usr/share/omarchy/default/hypr/`: Omarchy defaults, replaced on update
    - `~/.config/hypr/`: your settings

=== "Development"

    Start here to change this desktop.

    Desktop files:

    - [`yaml/hyprland.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/hyprland.yaml): packages by tier and release

    Shared files:

    - [`yaml/common.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/common.yaml): packages for every desktop
    - [`module_desktop_branding.sh`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/module_desktop_branding.sh): installs wallpapers, icons and login screen themes
    - [`branding/wallpapers/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/branding/wallpapers): wallpapers
    - [`greeters/sddm/`](https://github.com/armbian/configng/tree/main/tools/modules/desktops/greeters/sddm): SDDM login screen theme

    Desktop packages from [armbian/external](https://github.com/armbian/external):

    - [`armbian-hyprland-shell`](https://github.com/armbian/external/blob/main/build/armbian-hyprland-shell.yaml): the desktop shell
    - [`build/armbian-hyprland-shell/`](https://github.com/armbian/external/tree/main/build/armbian-hyprland-shell): shell packaging, Armbian changes and change rules
    - [`aether`](https://github.com/armbian/external/blob/main/build/aether.yaml): theme generator
    - [`hyprland-preview-share-picker`](https://github.com/armbian/external/blob/main/build/hyprland-preview-share-picker.yaml): screen share picker
    - [`omarchy-hyprland-titlebars`](https://github.com/armbian/external/blob/main/build/omarchy-hyprland-titlebars.yaml): window title bars

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
