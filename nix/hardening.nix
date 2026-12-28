# Spec: specs/architecture.md: the systemd hardening every unit here starts from; each adds what its service tolerates.
{
  CapabilityBoundingSet = "";
  LimitCORE = 0;
  LockPersonality = true;
  MemoryDenyWriteExecute = true;
  NoNewPrivileges = true;
  PrivateDevices = true;
  PrivateIPC = true;
  PrivateTmp = true;
  ProcSubset = "pid";
  ProtectClock = true;
  ProtectControlGroups = true;
  ProtectHome = true;
  ProtectHostname = true;
  ProtectKernelLogs = true;
  ProtectKernelModules = true;
  ProtectKernelTunables = true;
  ProtectProc = "invisible";
  ProtectSystem = "strict";
  # /dev/mqueue stays explicit: PrivateIPC's MOUNT_MQUEUEFS skips /dev's remount (systemd 262.2 src/core/namespace.c:2490-2496,2961-2971).
  ReadOnlyPaths = [
    "/run"
    "/dev"
    "/dev/mqueue"
  ];
  RemoveIPC = true;
  RestrictNamespaces = true;
  RestrictRealtime = true;
  RestrictSUIDSGID = true;
  SystemCallArchitectures = "native";
  SystemCallFilter = [
    "@system-service"
    "~@privileged"
    # bitcoinix's denials (pkgs/lib.nix) that nothing above already covers.
    "~@keyring kcmp mbind move_pages name_to_handle_at process_vm_readv process_vm_writev userfaultfd"
  ];
  UMask = "0077";
}
