# Keyboard: Fn hotkeys, backlight, Fn-lock

Full write-up in `../README.md`, section "Keyboard". Quick use:

```bash
sudo ./install.sh              # build + install the hid-asus-ec DKMS module, load it now
sudo ./install.sh --uninstall  # revert to hid-generic
sudo python3 watch-kbd.py 20   # see what each key sends
```
