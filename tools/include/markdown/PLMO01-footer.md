=== "Display Manager"

    Plasma Mobile uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/plasma-mobile.desktop`

=== "Configuration"

    - `/etc/profile.d/armbian-plasma-mobile.sh`: session settings (hidden apps, app names, 24-hour time)
    - `/usr/share/armbian/plasma-mobile/`: welcome screen and helper scripts
    - `~/.config/applications-blacklistrc`: apps hidden from the home screen

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
