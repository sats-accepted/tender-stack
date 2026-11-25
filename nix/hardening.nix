# Specs 01-03: the systemd hardening every unit here starts from; each adds what its service tolerates.
{
  CapabilityBoundingSet = "";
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
  # PrivateDevices still bind-mounts the host's world-writable /dev/shm and /dev/mqueue.
  ReadOnlyPaths = [
    "/dev/mqueue"
    "/dev/shm"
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
