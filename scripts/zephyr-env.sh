#!/usr/bin/env bash
# Build environment for Zephyr inside the mysbx-embedded sandbox.
#
# Sources this file: . ./scripts/zephyr-env.sh
#
# The sandbox profile ships `west` as a standalone app (deliberately
# not merged into the baseline python3, see the profile file in
# myconfig). Zephyr's cmake however runs *the python that west runs
# under* (WEST_PYTHON=sys.executable) and requires it to import west
# and its dependencies. We satisfy that by pointing PYTHONPATH at the
# nix store site-packages of west and its (python3.14) dependency
# closure — all present in the store, none installed.
#
# The Zephyr SDK is fetched into ~/.local/share/zephyr-sdk (fetch and
# assembly: see scripts/fetch-zephyr-sdk.sh). Its prebuilt binaries
# are glibc-linked against /lib64/ld-linux-x86-64.so.2, which does not
# exist in the sandbox; fetch-zephyr-sdk.sh patchelfs the interpreter
# and rpath onto every ELF binary to the nix glibc.
#
# ninja and esptool are not in the profile either; add their store
# paths to PATH here.

# python site-packages for Zephyr's cmake python (west + deps + elftools)
export PYTHONPATH="/nix/store/35blp1qqc2p0amcdfsphqi17l31q22vs-python3.14-west-1.5.0/lib/python3.14/site-packages:/nix/store/mflhqwd159gdwrdmljicp2f2mzni8q67-python3.14-pykwalify-1.8.0/lib/python3.14/site-packages:/nix/store/7f6sxwm04vr3fars9lnplfgrcchss9qp-python3.14-colorama-0.4.6/lib/python3.14/site-packages:/nix/store/252p55a9h58cia498q19whs8r9n780w2-python3.14-pyyaml-6.0.3/lib/python3.14/site-packages:/nix/store/mgkkmzxfc2gzlwlc0q5p6qgq8kggj6ml-python3.14-packaging-25.0/lib/python3.14/site-packages:/nix/store/4b69i9vz79w2n33q349smzgsy08i3yfy-python3.14-ruamel-yaml-0.19.1/lib/python3.14/site-packages:/nix/store/1r47k0fphkfikl4xp7xk6qnblqhc0dai-python3.14-ruamel-base-1.0.0/lib/python3.14/site-packages:/nix/store/ah2pl5nzaaba6dj85gd9qkf16kpr404p-python3.14-python-dateutil-2.9.0.post0/lib/python3.14/site-packages:/nix/store/fbx0cz0vk2nwb8jcccj77kmidrddn1hg-python3.14-docopt-0.6.2/lib/python3.14/site-packages:/nix/store/3lc9v39gw3zfzi2ibk76f017vhx8hfw6-python3.14-six-1.17.0/lib/python3.14/site-packages:/nix/store/6rmlm1np4l8j0dhdcwfjzd39vyf9dv8q-python3.14-jsonschema-4.26.0/lib/python3.14/site-packages:/nix/store/7607bbcb6i1cvdp1bskw23haf671cbpp-python3.14-jsonschema-specifications-2025.9.1/lib/python3.14/site-packages:/nix/store/89b8yk2k1qlyixmpy4bclnxr5jzy7cw9-python3.14-attrs-26.1.0/lib/python3.14/site-packages:/nix/store/2i0immy9r0rz4yv9dqrla1pfqln18fjz-python3.14-rpds-py-2026.6.3/lib/python3.14/site-packages:/nix/store/5wnfvqg8rhb2rhxii2jg0d7c9gi3grr5-python3.14-referencing-0.37.0/lib/python3.14/site-packages:/nix/store/9jrs9ld7r5lq1f94rljxx22caxg3n1nj-python3.14-pyelftools-0.32/lib/python3.14/site-packages"

# the Zephyr SDK (assembled by fetch-zephyr-sdk.sh)
export ZEPHYR_SDK_INSTALL_DIR="$HOME/.local/share/zephyr-sdk/0.17.4"
export ZEPHYR_TOOLCHAIN_VARIANT=zephyr

# host tools missing from the profile
export PATH="$ZEPHYR_SDK_INSTALL_DIR/sysroots/x86_64-pokysdk-linux/usr/bin:/nix/store/qkf85h13rwxf7yyjgqnlz4fipphwv0jy-ninja-1.13.2/bin:/nix/store/c725sglggq2g525i7s2j60mizjgzizkl-esptool-5.6.0/bin:$PATH"

echo "zephyr-env: SDK=$ZEPHYR_SDK_INSTALL_DIR  (west build -b esp32c6_devkitc -s app)"
