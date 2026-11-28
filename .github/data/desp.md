How the images are built:

Each image is built automatically in the
[anyvm-org/libernt-builder](https://github.com/anyvm-org/libernt-builder)
repo's GitHub Actions: it downloads upstream's pre-installed LiberNT disk
image, grows the disk, adds a telnet service for remote access, boots it in
QEMU to verify the remote channel, and exports the disk as a compressed
qcow2 image.

Upstream images: the LiberNT-img zips published on
https://github.com/LiberNT/LiberNT/releases (project page:
https://libernt.com).
