# The disk layout and boot loader of a droplet which nixos-anywhere installed, partitioning the disk
# with disko. Don't import this for a droplet installed any other way (such as by nixos-infect over
# Ubuntu): its filesystems would replace the ones the droplet actually has, and it wouldn't boot.
#
# Droplets boot by BIOS from /dev/vda, so GRUB goes in a BIOS boot partition on a GPT disk. disko
# points boot.loader.grub.devices at the disk.
{modulesPath, ...}: {
  imports = [(modulesPath + "/profiles/qemu-guest.nix")];

  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/vda";
    content = {
      type = "gpt";
      partitions = {
        boot = {
          size = "1M";
          type = "EF02";
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
            # disko waits for udev to settle after creating each partition, but the kernel can
            # announce a new partition after that, so the partition's symlink may not exist yet when
            # mkfs runs. Wait for the device itself; disko defines $device before this hook.
            preCreateHook = ''
              udevadm wait --timeout 120 "$device"
            '';
          };
        };
      };
    };
  };
}
