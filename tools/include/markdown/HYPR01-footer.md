=== "Display Manager"

    Hyprland uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/omarchy.desktop`

=== "Configuration"

    - `/usr/share/omarchy/default/hypr/`: Omarchy defaults, replaced on update
    - `~/.config/hypr/`: your settings

=== "Packages"

    Armbian definition:

    - [`yaml/hyprland.yaml`](https://github.com/armbian/configng/blob/main/tools/modules/desktops/yaml/hyprland.yaml): packages by tier and release

    Armbian builds the desktop packages in [armbian/external](https://github.com/armbian/external):

    - [`armbian-hyprland-shell`](https://github.com/armbian/external/blob/main/build/armbian-hyprland-shell.yaml): the desktop shell
    - [`aether`](https://github.com/armbian/external/blob/main/build/aether.yaml): theme generator
    - [`hyprland-preview-share-picker`](https://github.com/armbian/external/blob/main/build/hyprland-preview-share-picker.yaml): screen share picker
    - [`omarchy-hyprland-titlebars`](https://github.com/armbian/external/blob/main/build/omarchy-hyprland-titlebars.yaml): window title bars

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
