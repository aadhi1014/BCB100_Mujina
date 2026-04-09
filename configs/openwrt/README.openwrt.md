# OpenWRT Build Option (Alternative to Debian rootfs)

If you prefer to run Mujina on top of OpenWRT (lighter weight, ~50MB rootfs)
instead of Debian, use this approach. Mujina must be compiled as a static
binary or with musl libc.

## Build OpenWRT for BCB100

```bash
source ~/.bcb100_env
cd "${OPENWRT_DIR}"

# Configure for BCB100 target
make menuconfig
# Select: Target → STMicroelectronics → STM32MP1
# Select: Target Profile → BCB100
# Select packages needed by Mujina:
#   kmod-usb-serial, kmod-usb-serial-cp210x (hashboard USB)
#   kmod-i2c-core, kmod-i2c-gpio (PSU I2C)
#   kmod-spi-dev (hashboard SPI)
#   python3 (PSU controller script)

# Build
make -j"${NPROC}" V=s

# Output:
# bin/targets/stm32/stm32mp1/openwrt-stm32-stm32mp1-bcb100-*.img.gz
```

## Compile Mujina for musl/OpenWRT

```bash
rustup target add armv7-unknown-linux-musleabihf

cargo build \
  --release \
  --target armv7-unknown-linux-musleabihf \
  --features static

# Copy static binary into OpenWRT image overlay
cp target/armv7-unknown-linux-musleabihf/release/minerd \
   "${OPENWRT_DIR}/files/usr/bin/minerd"
```

## Recommendation

Use **Debian rootfs (05_build_rootfs.sh)** for:
- Easier package management (apt)
- Native Mujina support (Mujina OS is Debian-based)
- Larger ecosystem of tools

Use **OpenWRT** for:
- Smaller image size (~50MB vs ~300MB)
- Faster boot
- Better for read-only / embedded deployments
