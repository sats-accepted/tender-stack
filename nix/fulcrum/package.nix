# Spec 03: Fulcrum, at the release that speaks Electrum protocol 1.6.
{
  fulcrum,
  lib,
  rocksdb_9_10,
  src,
}:
assert lib.assertMsg (fulcrum.version == "1.12.0.1")
  "nixpkgs moved fulcrum to ${fulcrum.version}: if it speaks protocol 1.6, drop this override and the fulcrum flake input for nixpkgs' package.";
# nixpkgs master builds 2.x against rocksdb 9.10, so a later move to its package reads this database.
(fulcrum.override { rocksdb_7_10 = rocksdb_9_10; }).overrideAttrs (old: {
  version = "2.1.4";
  inherit src;
  meta = removeAttrs old.meta [ "maintainers" ] // {
    mainProgram = "Fulcrum";
  };
})
