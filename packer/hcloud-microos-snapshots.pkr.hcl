/*
 * Creates the x86 MicroOS snapshot for Kube-Hetzner.
 *
 * Normally you never run this by hand: scripts/ensure-microos-snapshot.sh
 * (a Terragrunt before_hook of the cluster unit) builds the snapshot
 * automatically when it is missing from the Hetzner project.
 *
 * ARM/CAX is intentionally NOT built — openDesk ships x86-only images.
 */
packer {
  required_plugins {
    hcloud = {
      version = ">= 1.9.0, < 2.0.0"
      source  = "github.com/hetznercloud/hcloud"
    }
  }
}

variable "hcloud_token" {
  type      = string
  default   = env("HCLOUD_TOKEN")
  sensitive = true
}

# We download the OpenSUSE MicroOS x86 image from an automatically selected mirror.
variable "opensuse_microos_x86_mirror_link" {
  type    = string
  default = "https://download.opensuse.org/tumbleweed/appliances/openSUSE-MicroOS.x86_64-ContainerHost-OpenStack-Cloud.qcow2"
}

# If you need to add other packages to the OS, do it here in the default value, like ["vim", "curl", "wget"]
# When looking for packages, you need to search for OpenSUSE Tumbleweed packages, as MicroOS is based on Tumbleweed.
variable "packages_to_install" {
  type    = list(string)
  default = []
}

# Timezone to set on the snapshot (e.g., "Europe/Madrid", "UTC", "America/New_York")
variable "timezone" {
  type    = string
  default = "UTC"
}

# Path to a local file containing sysctl settings (one per line, e.g., "vm.swappiness = 10")
# These will be installed to /etc/sysctl.d/99-custom.conf
variable "sysctl_config_file" {
  type    = string
  default = ""
}

# Choose which kernel to use: "default" for the rolling release kernel or "longterm" for LTS kernel
variable "kernel_type" {
  type    = string
  default = "default"
  validation {
    condition     = contains(["longterm", "default"], var.kernel_type)
    error_message = "The kernel_type must be either longterm or default."
  }
}

locals {
  # Only install kernel-longterm if selected; kernel-default is already in the base image
  kernel_package_list = var.kernel_type == "longterm" ? ["kernel-longterm"] : []

  needed_packages = join(" ", concat(local.kernel_package_list, ["restorecond", "policycoreutils", "policycoreutils-python-utils", "setools-console", "audit", "bind-utils", "wireguard-tools", "fuse", "open-iscsi", "nfs-client", "xfsprogs", "cryptsetup", "lvm2", "git", "cifs-utils", "bash-completion", "mtr", "tcpdump", "udica", "qemu-guest-agent"], var.packages_to_install))

  # Read sysctl config if file path is provided, otherwise empty (base64 encoded for safe transfer)
  sysctl_config_content = var.sysctl_config_file != "" ? base64encode(file(var.sysctl_config_file)) : ""

  # Commands to write sysctl config if provided (decode base64)
  sysctl_commands = local.sysctl_config_content != "" ? "echo '${local.sysctl_config_content}' | base64 -d > /etc/sysctl.d/99-custom.conf" : ""

  # Add local variables for inline shell commands
  download_image = "wget --timeout=5 --waitretry=5 --tries=5 --retry-connrefused --inet4-only "

  # Ported from kube-hetzner v3.4.0's packer-template.
  # The rolling appliance currently ships cloud-init 25.1.3 with dhcpcd 10.5.2.
  # On Hetzner, dhcpcd obtains a lease but does not return from cloud-init's
  # ephemeral metadata-network command. Select cloud-init's bundled BusyBox
  # udhcpc client before the first boot so metadata discovery can complete.
  prepare_microos_first_boot = <<-EOT
    sync
    blockdev --rereadpt /dev/sda || true
    partprobe /dev/sda || true
    partx -u /dev/sda || true
    udevadm trigger --subsystem-match=block
    udevadm settle

    root_device=""
    for attempt in $(seq 1 30); do
      root_device="$(blkid -L ROOT 2>/dev/null || true)"
      case "$root_device" in
        /dev/sda*) break ;;
        *) root_device="" ;;
      esac
      partprobe /dev/sda || true
      partx -u /dev/sda || true
      udevadm settle
      sleep 1
    done
    [ -b "$root_device" ] \
      || { echo "ERROR: written MicroOS image is missing the ROOT block device" >&2; exit 1; }
    [ "$(blkid -s TYPE -o value "$root_device")" = "btrfs" ] \
      || { echo "ERROR: written MicroOS ROOT filesystem is not Btrfs" >&2; exit 1; }

    mount_dir="$(mktemp -d)"
    root_mounted=0
    local_mounted=0
    cleanup_first_boot_mounts() {
      set +e
      [ "$local_mounted" -eq 0 ] || umount "$mount_dir/usr/local"
      [ "$root_mounted" -eq 0 ] || umount "$mount_dir"
      rmdir "$mount_dir"
    }
    trap cleanup_first_boot_mounts EXIT HUP INT TERM

    mount "$root_device" "$mount_dir"
    root_mounted=1
    [ -d "$mount_dir/etc/cloud/cloud.cfg.d" ] \
      || { echo "ERROR: written MicroOS image is missing cloud-init configuration" >&2; exit 1; }
    [ -x "$mount_dir/usr/bin/busybox" ] \
      || { echo "ERROR: written MicroOS image is missing BusyBox" >&2; exit 1; }
    chroot "$mount_dir" /usr/bin/busybox --list | grep -Fxq udhcpc \
      || { echo "ERROR: written MicroOS BusyBox is missing the udhcpc applet" >&2; exit 1; }

    mount -o subvol=@/usr/local "$root_device" "$mount_dir/usr/local"
    local_mounted=1
    install -d -m 0755 "$mount_dir/usr/local/sbin"
    ln -snf /usr/bin/busybox "$mount_dir/usr/local/sbin/udhcpc"
    printf '%s\n' \
      'system_info:' \
      '  network:' \
      '    dhcp_client_priority: [udhcpc]' \
      > "$mount_dir/etc/cloud/cloud.cfg.d/10-kube-hetzner-dhcp-client.cfg"
    chmod 0644 "$mount_dir/etc/cloud/cloud.cfg.d/10-kube-hetzner-dhcp-client.cfg"
    [ "$(readlink "$mount_dir/usr/local/sbin/udhcpc")" = "/usr/bin/busybox" ] \
      || { echo "ERROR: failed to expose the verified udhcpc applet" >&2; exit 1; }
    grep -Fxq '    dhcp_client_priority: [udhcpc]' \
      "$mount_dir/etc/cloud/cloud.cfg.d/10-kube-hetzner-dhcp-client.cfg" \
      || { echo "ERROR: failed to configure cloud-init's udhcpc priority" >&2; exit 1; }

    sync
    umount "$mount_dir/usr/local"
    local_mounted=0
    umount "$mount_dir"
    root_mounted=0
    rmdir "$mount_dir"
    trap - EXIT HUP INT TERM
  EOT

  write_image = <<-EOT
    set -ex
    echo 'MicroOS image loaded, writing to disk... '
    qemu-img convert -p -f qcow2 -O host_device $(ls -a | grep -ie '^opensuse.*microos.*qcow2$') /dev/sda
    ${local.prepare_microos_first_boot}
    echo 'done. Rebooting...'
    sleep 1 && udevadm settle && reboot
  EOT

  # Kernel switching commands: remove kernel-default and lock it when using longterm
  # This ensures GRUB always boots the longterm kernel without complex configuration
  kernel_switch_commands = var.kernel_type == "longterm" ? join("\n", [
    "zypper rm -y kernel-default",
    "zypper addlock kernel-default",
    "grub2-mkconfig -o /boot/grub2/grub.cfg"
  ]) : "true"

  install_packages = <<-EOT
    set -ex
    echo "First reboot successful, installing needed packages..."
    transactional-update --continue pkg install -y ${local.needed_packages}
    transactional-update --continue shell <<- EOF
    setenforce 0
    rpm --import https://rpm.rancher.io/public.key
    zypper install -y https://github.com/k3s-io/k3s-selinux/releases/download/v1.6.stable.1/k3s-selinux-1.6-1.sle.noarch.rpm
    zypper addlock k3s-selinux
    restorecon -Rv /etc/selinux/targeted/policy
    restorecon -Rv /var/lib
    setenforce 1
    ${local.sysctl_commands}
    ${local.kernel_switch_commands}
    EOF
    sleep 1 && udevadm settle && reboot
  EOT

  clean_up = <<-EOT
    set -ex
    echo "Second reboot successful, cleaning-up..."
    rm -rf /etc/ssh/ssh_host_*
    echo "Make sure to use NetworkManager"
    touch /etc/NetworkManager/NetworkManager.conf
    echo "Setting timezone to '${var.timezone}'..."
    timedatectl set-timezone '${var.timezone}'
    # /root is a persistent subvolume: drop the Packer bootstrap keys so servers
    # created from this snapshot do not inherit them (as upstream does).
    rm -f /root/.ssh/authorized_keys
    sleep 1 && udevadm settle
  EOT
}

# Source for the MicroOS x86 snapshot
source "hcloud" "microos-x86-snapshot" {
  image       = "ubuntu-24.04"
  rescue      = "linux64"
  location    = "nbg1"
  server_type = "cx23" # disk size of >= 40GiB is needed to install the MicroOS image
  snapshot_labels = {
    microos-snapshot = "yes"
    creator          = "kube-hetzner"
  }
  snapshot_name = "OpenSUSE MicroOS x86 by Kube-Hetzner"
  ssh_username  = "root"
  token         = var.hcloud_token
}

# Build the MicroOS x86 snapshot
build {
  sources = ["source.hcloud.microos-x86-snapshot"]

  # Download the MicroOS x86 image
  provisioner "shell" {
    inline = ["${local.download_image}${var.opensuse_microos_x86_mirror_link}"]
  }

  # Write the MicroOS x86 image to disk
  provisioner "shell" {
    inline            = [local.write_image]
    expect_disconnect = true
  }

  # Ensure connection to MicroOS x86 and do house-keeping
  provisioner "shell" {
    pause_before      = "5s"
    inline            = [local.install_packages]
    expect_disconnect = true
  }

  # Ensure connection to MicroOS x86 and do house-keeping
  provisioner "shell" {
    pause_before = "5s"
    inline       = [local.clean_up]
  }
}
