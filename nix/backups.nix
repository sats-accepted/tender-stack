# Specs 01, 04: one host's backup repositories, kept apart from each other, from the VSS and RGS modules' state, and from per-unit paths.
{ config, lib, ... }:
let
  inherit (lib)
    concatLists
    hasPrefix
    mapAttrsToList
    mkOption
    types
    ;

  inherit (config.services.lsp.internal) backupDirectories stateDirectories;

  overlaps = a: b: hasPrefix "${a}/" "${b}/" || hasPrefix "${b}/" "${a}/";

  # Each unit sees its own /tmp and /var/tmp, and loses its /run directories at stop.
  perUnit = [
    "/tmp"
    "/var/tmp"
    "/run"
  ];
in
{
  options.services.lsp.internal = {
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
      description = "State of the VSS and RGS modules' units. A repository in a cluster's own state shares the disk it should outlive; in another unit's 0700 or 0750 state, the cluster's user cannot reach it.";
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
