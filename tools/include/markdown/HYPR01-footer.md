=== "Display Manager"

    Hyprland uses **SDDM** as its default display manager.

=== "Session files"

    - `/usr/share/wayland-sessions/omarchy.desktop`

=== "Configuration"

    - `/usr/share/omarchy/default/hypr/`: Omarchy defaults, replaced on update
    - `~/.config/hypr/`: your settings

=== "Packages"

    Armbian builds these packages in [armbian/external](https://github.com/armbian/external). Each link opens the package definition.

    | Tier | Packages |
    |---|---|
    | Minimal | [`armbian-hyprland-shell`](https://github.com/armbian/external/blob/main/build/armbian-hyprland-shell.yaml), [`herdr`](https://github.com/armbian/external/blob/main/build/herdr.yaml), [`mise`](https://github.com/armbian/external/blob/main/build/mise.yaml), [`ttfx`](https://github.com/armbian/external/blob/main/build/ttfx.yaml), [`ufw-docker`](https://github.com/armbian/external/blob/main/build/ufw-docker.yaml) |
    | Full | [`aether`](https://github.com/armbian/external/blob/main/build/aether.yaml), [`cliamp`](https://github.com/armbian/external/blob/main/build/cliamp.yaml), [`disktree`](https://github.com/armbian/external/blob/main/build/disktree.yaml), [`fonts-ia-writer`](https://github.com/armbian/external/blob/main/build/fonts-ia-writer.yaml), [`fonts-jetbrains-mono-nerd`](https://github.com/armbian/external/blob/main/build/fonts-jetbrains-mono-nerd.yaml), [`gliff`](https://github.com/armbian/external/blob/main/build/gliff.yaml), [`gpu-screen-recorder`](https://github.com/armbian/external/blob/main/build/gpu-screen-recorder.yaml), [`hype`](https://github.com/armbian/external/blob/main/build/hype.yaml), [`hyprland-preview-share-picker`](https://github.com/armbian/external/blob/main/build/hyprland-preview-share-picker.yaml), `localsend` ([`amd64`](https://github.com/armbian/external/blob/main/mirror/localsend.yaml), [`arm64`](https://github.com/armbian/external/blob/main/mirror/localsend-arm64.yaml)), [`monologue`](https://github.com/armbian/external/blob/main/build/monologue.yaml), [`moonlight-qt`](https://github.com/armbian/external/blob/main/build/moonlight-qt.yaml), [`obsidian`](https://github.com/armbian/external/blob/main/mirror/obsidian.yaml), [`omacalc`](https://github.com/armbian/external/blob/main/build/omacalc.yaml), [`omacut`](https://github.com/armbian/external/blob/main/build/omacut.yaml), [`omarchy-hyprland-titlebars`](https://github.com/armbian/external/blob/main/build/omarchy-hyprland-titlebars.yaml), [`omarchy-nvim`](https://github.com/armbian/external/blob/main/build/omarchy-nvim.yaml), [`omarchy-speedtest`](https://github.com/armbian/external/blob/main/build/omarchy-speedtest.yaml), [`omasnap`](https://github.com/armbian/external/blob/main/build/omasnap.yaml), [`omawrite`](https://github.com/armbian/external/blob/main/build/omawrite.yaml), [`owe`](https://github.com/armbian/external/blob/main/build/owe.yaml), [`pinta`](https://github.com/armbian/external/blob/main/build/pinta.yaml), [`signed`](https://github.com/armbian/external/blob/main/build/signed.yaml), [`tobi-try`](https://github.com/armbian/external/blob/main/build/tobi-try.yaml), [`tzupdate`](https://github.com/armbian/external/blob/main/build/tzupdate.yaml), [`usage`](https://github.com/armbian/external/blob/main/build/usage.yaml) |

=== "Autologin"

    Autologin configuration is stored in:

    - `/etc/sddm.conf.d/autologin.conf`
