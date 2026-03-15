# artix-baremetal-install

Single-script bare-metal Artix installer.

## Download

```bash
wget -O artix-baremetal-install.sh https://raw.githubusercontent.com/OnishellT/artix-baremetal-install/main/artix-baremetal-install.sh
chmod +x artix-baremetal-install.sh
```

## Run (example)

```bash
sudo TARGET_DISK=/dev/nvme0n1 \
  INSTALL_HOSTNAME=artix \
  INSTALL_USERNAME=user \
  INSTALL_TIMEZONE=UTC \
  CONFIRM_DESTRUCTIVE=true \
  ./artix-baremetal-install.sh
```
