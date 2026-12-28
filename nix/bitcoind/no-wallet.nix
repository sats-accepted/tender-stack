# Spec: specs/architecture.md: whether a Core build's cmakeFlags leave the wallet out: some flag names ENABLE_WALLET, each is exactly FALSE.
lib: cmakeFlags:
let
  wallet = lib.filter (lib.hasInfix "ENABLE_WALLET") cmakeFlags;
in
wallet != [ ] && lib.all (flag: flag == lib.cmakeBool "ENABLE_WALLET" false) wallet
