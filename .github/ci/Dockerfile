FROM archlinux:latest

RUN pacman -Syu --noconfirm --needed \
    git diffutils bats parallel shellcheck nodejs typescript lua lua-language-server stow python ruff ty jq uv \
    python-gobject python-dbus gst-plugins-good gst-plugins-ugly \
    pacman-contrib qt6-declarative qt6-shadertools quickshell hyprland ghostty && \
    pacman -Scc --noconfirm && \
    useradd -m tester && \
    runuser -u tester -- git config --global --add safe.directory /work
