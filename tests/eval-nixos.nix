# Spec: specs/architecture.md: narrow NixOS module evaluator for *-assertions checks, importing only the nixpkgs modules referenced by services.tender-stack and their dependencies.
pkgs:
let
  inherit (pkgs) lib;
  modulesPath = "${pkgs.path}/nixos/modules";
  m = path: "${modulesPath}/${path}";

  baseModules =
    map m [
      "config/iproute2.nix"
      "config/ldap.nix"
      "config/networking.nix"
      "config/nsswitch.nix"
      "config/power-management.nix"
      "config/resolvconf.nix"
      "config/shells-environment.nix"
      "config/sysctl.nix"
      "config/system-environment.nix"
      "config/system-path.nix"
      "config/users-groups.nix"
      "hardware/all-firmware.nix"
      "misc/assertions.nix"
      "misc/extra-arguments.nix"
      "misc/ids.nix"
      "misc/lib.nix"
      "misc/meta.nix"
      "misc/version.nix"
      "programs/shadow.nix"
      "programs/ssh.nix"
      "security/acme/default.nix"
      "security/apparmor.nix"
      "security/default.nix"
      "security/krb5/default.nix"
      "security/oath.nix"
      "security/pam.nix"
      "security/polkit.nix"
      "security/sudo-rs.nix"
      "security/sudo.nix"
      "security/wrappers/default.nix"
      "services/hardware/udev.nix"
      "services/logging/logrotate.nix"
      "services/misc/sssd.nix"
      "services/networking/avahi-daemon.nix"
      "services/networking/bitcoind.nix"
      "services/networking/dhcpcd.nix"
      "services/networking/firewall.nix"
      "services/networking/firewalld/default.nix"
      "services/networking/haproxy.nix"
      "services/networking/iwd.nix"
      "services/networking/modemmanager.nix"
      "services/networking/mstpd.nix"
      "services/networking/networkmanager.nix"
      "services/networking/nftables.nix"
      "services/networking/ssh/sshd.nix"
      "services/networking/wg-quick.nix"
      "services/networking/wireguard-networkd.nix"
      "services/networking/wireguard.nix"
      "services/networking/wpa_supplicant.nix"
      "services/security/kanidm.nix"
      "services/system/dbus.nix"
      "services/system/kerberos/default.nix"
      "services/system/nix-daemon-firewall.nix"
      "services/system/nscd.nix"
      "services/web-servers/nginx/default.nix"
      "system/activation/activatable-system.nix"
      "system/activation/activation-script.nix"
      "system/activation/bootspec.nix"
      "system/activation/nixos-init.nix"
      "system/activation/pre-switch-check.nix"
      "system/activation/switchable-system.nix"
      "system/activation/top-level.nix"
      "system/boot/initrd-network.nix"
      "system/boot/kernel.nix"
      "system/boot/modprobe.nix"
      "system/boot/networkd.nix"
      "system/boot/resolved.nix"
      "system/boot/stage-1.nix"
      "system/boot/stage-2.nix"
      "system/boot/systemd.nix"
      "system/boot/systemd/coredump.nix"
      "system/boot/systemd/initrd.nix"
      "system/boot/systemd/journald.nix"
      "system/boot/systemd/tmpfiles.nix"
      "system/boot/systemd/user.nix"
      "system/etc/etc.nix"
      "tasks/filesystems.nix"
      "tasks/network-interfaces.nix"
      "virtualisation/nixos-containers.nix"
      "virtualisation/openvswitch.nix"
    ]
    ++ [
      {
        _module.args.pkgs = pkgs;
        # Override security/pam.nix and programs/ssh.nix mkDefault references to modules not imported here.
        programs.ssh.setXAuthLocation = false;
        security.pam.services = {
          i3lock.enable = false;
          i3lock-color.enable = false;
          vlock.enable = false;
          xlock.enable = false;
          xscreensaver.enable = false;
        };
      }
    ];
in
modules:
lib.evalModules {
  class = "nixos";
  specialArgs = { inherit modulesPath; };
  modules = baseModules ++ modules;
}
