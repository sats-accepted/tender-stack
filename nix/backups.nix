# Spec: specs/architecture.md: one host's backup repositories, kept apart from each other, from every service's state or blocks directory, and from per-unit paths.
{ config, lib, ... }:
let
  inherit (lib)
    concatLists
    concatStringsSep
    filter
    foldl'
    hasPrefix
    init
    mapAttrsToList
    mkOption
    splitString
    types
    ;

  inherit (config.services.tender-stack.internal) backupDirectories stateDirectories;

  normalizePath =
    p:
    let
      parts = filter (s: s != "" && s != ".") (splitString "/" p);
      resolved = foldl' (
        acc: seg: if seg == ".." then (if acc == [ ] then [ ] else init acc) else acc ++ [ seg ]
      ) [ ] parts;
    in
    "/" + concatStringsSep "/" resolved;

  overlaps =
    a: b:
    let
      na = normalizePath a;
      nb = normalizePath b;
    in
    na == "/" || nb == "/" || hasPrefix "${na}/" "${nb}/" || hasPrefix "${nb}/" "${na}/";

  # Each unit sees its own /tmp and /var/tmp, and loses its /run directories at stop.
  perUnit = [
    "/tmp"
    "/var/tmp"
    "/run"
  ];
in
{
  key = "tender-stack#backups";
  imports = [ ./reserved-ports.nix ];

  options.services.tender-stack.internal = {
    backupDirectories = mkOption {
      type = types.attrsOf types.str;
      default = { };
      internal = true;
      description = "Each enabled backup's repository, by the option that sets it.";
    };

    stateDirectories = mkOption {
      type = types.listOf types.str;
      default = [ ];
      internal = true;
      description = "State and blocks directories of enabled services. A repository in a cluster's own state shares the disk it should outlive; in another unit's 0700 or 0750 state, the cluster's user cannot reach it.";
    };
  };

  config.assertions = concatLists (
    mapAttrsToList (
      option: directory:
      map (path: {
        assertion = !overlaps directory path;
        message = "${option} overlaps ${path}: ${directory} must be outside it, ideally on another disk.";
      }) (perUnit ++ stateDirectories)
      ++ mapAttrsToList (other: otherDirectory: {
        assertion = other == option || !overlaps directory otherDirectory;
        message = "${option} overlaps ${other}: ${directory} and ${otherDirectory} need a repository each.";
      }) backupDirectories
    ) backupDirectories
  );
}
