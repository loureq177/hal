FROM archlinux:latest

RUN pacman -Syu --noconfirm --needed \
    git diffutils bats parallel shellcheck nodejs typescript lua lua-language-server stow python ruff ty jq uv \
    python-gobject python-dbus gst-plugins-good gst-plugins-ugly \
    pacman-contrib qt6-declarative qt6-shadertools quickshell hyprland ghostty && \
    pacman -Scc --noconfirm && \
    useradd -m tester && \
    runuser -u tester -- env HOME=/home/tester uv venv --managed-python --python 3.14 /home/tester/.local/share/hal/mcp-venv && \
    runuser -u tester -- env HOME=/home/tester uv pip install --python /home/tester/.local/share/hal/mcp-venv/bin/python 'fastmcp==3.4.17' && \
    runuser -u tester -- git config --global --add safe.directory /work
