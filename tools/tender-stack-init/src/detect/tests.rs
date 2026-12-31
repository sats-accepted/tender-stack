use std::os::unix::fs::PermissionsExt;

use super::*;
use crate::test_dir::TestDir;

const FULL: ExistingProfile = ExistingProfile::Known(ProfileKind::FullLsp);
const MUTINY: ExistingNetwork = ExistingNetwork::Known(Network::Mutinynet);

fn read(text: &str) -> (ExistingProfile, ExistingNetwork) {
    let d = detect(text);
    (d.profile, d.network)
}

#[test]
fn plain_quoted_and_string_forms() {
    for text in [
        "profile = \"full-lsp\"\nnetwork = \"mutinynet\"\n",
        "# c\r\nschema_version = 1\r\nprofile = \"full-lsp\" # c\r\nnetwork='mutinynet'",
        "\"profile\" = \"full-lsp\"\n'network' = \"mutinynet\"\n",
        "profile = \"\"\"\nfull-lsp\"\"\"\nnetwork = '''mutinynet'''\n",
        "profile = \"\"\"full-\\\n   lsp\"\"\"\nnetwork = \"mutiny\\u006Eet\"\n",
        "\u{feff}profile = \"full-lsp\"\nnetwork = \"mutinynet\"\n[t]\nprofile = \"private-node\"\n",
        "x = [\n  \"]\", # ]\n  1,\n]\ny = { a = \"}\" }\nprofile = \"full-lsp\"\nnetwork = \"mutinynet\"\n",
    ] {
        assert_eq!(read(text), (FULL, MUTINY), "{text:?}");
    }
}

#[test]
fn a_key_inside_a_string_or_a_table_is_not_top_level() {
    assert_eq!(
        read("note = \"\"\"\nprofile = \"private-node\"\n\"\"\"\nprofile = \"full-lsp\"\n"),
        (FULL, ExistingNetwork::Absent)
    );
    assert_eq!(
        read("[t]\nprofile = \"private-node\"\n"),
        (ExistingProfile::Unrecognized, ExistingNetwork::Absent)
    );
}

#[test]
fn an_unknown_value_is_unrecognized() {
    assert_eq!(
        read("profile = \"mega-lsp\"\nnetwork = \"mutinynet\"\n"),
        (ExistingProfile::Unrecognized, MUTINY)
    );
    assert_eq!(
        read("profile = 1\nnetwork = \"testnet9\"\n"),
        (ExistingProfile::Unrecognized, ExistingNetwork::Unrecognized)
    );
    assert_eq!(
        read("profile.name = \"private-node\"\n"),
        (ExistingProfile::Unrecognized, ExistingNetwork::Absent)
    );
}

#[test]
fn malformed_text_is_unrecognized_in_both() {
    for text in [
        "profile = \"private-node\n",
        "profile \"private-node\"\n",
        "profile = \"private-node\" network = \"regtest\"\n",
        "profile = \"private-node\"\nprofile = \"private-node\"\n",
        "profile = \"private-node\"\nx = [1,\n",
        "profile = \"private-node\"\nx =\n",
        "profile = \"\\e\"\n",
        "<<<<<<< ours\nprofile = \"private-node\"\n",
    ] {
        assert_eq!(
            read(text),
            (ExistingProfile::Unrecognized, ExistingNetwork::Unrecognized),
            "{text:?}"
        );
    }
}

#[test]
fn what_the_guard_refuses() {
    let existing = |profile, network| ExistingDeployment { profile, network };
    let private = ExistingProfile::Known(ProfileKind::PrivateNode);
    for profile in [FULL, ExistingProfile::Unrecognized] {
        for network in [
            MUTINY,
            ExistingNetwork::Absent,
            ExistingNetwork::Unrecognized,
        ] {
            for target in [ProfileKind::PrivateNode, ProfileKind::RoutingNode] {
                let e = existing(profile, network);
                assert_eq!(
                    check_fork_downgrade(&e, target, Network::Mutinynet),
                    Err(ForkDowngrade {
                        existing: e,
                        target
                    })
                );
            }
        }
    }
    for (e, target, network) in [
        (
            existing(FULL, MUTINY),
            ProfileKind::RoutingNode,
            Network::Signet,
        ),
        (
            existing(FULL, MUTINY),
            ProfileKind::FullLsp,
            Network::Mutinynet,
        ),
        (
            existing(FULL, MUTINY),
            ProfileKind::WalletBackend,
            Network::Mutinynet,
        ),
        (
            existing(private, MUTINY),
            ProfileKind::RoutingNode,
            Network::Mutinynet,
        ),
    ] {
        assert_eq!(check_fork_downgrade(&e, target, network), Ok(()), "{e:?}");
    }
}

#[test]
fn only_a_missing_file_is_absent() {
    let dir = TestDir::new("existing");
    let path = dir.path().join("tender-stack.toml");
    assert!(matches!(read_existing(&path), Ok(None)));

    fs::write(&path, b"profile = \"\xff\"\n").expect("writes");
    assert!(matches!(
        read_existing(&path),
        Err(ExistingError::Read { source, .. }) if source.kind() == io::ErrorKind::InvalidData
    ));

    fs::set_permissions(&path, fs::Permissions::from_mode(0o000)).expect("chmod");
    assert!(matches!(
        read_existing(&path),
        Err(ExistingError::Read { source, .. }) if source.kind() == io::ErrorKind::PermissionDenied
    ));

    fs::remove_file(&path).expect("removes");
    std::os::unix::fs::symlink("nowhere", &path).expect("a link");
    assert!(matches!(
        read_existing(&path),
        Err(ExistingError::Symlink { .. })
    ));

    fs::remove_file(&path).expect("removes");
    fs::create_dir(&path).expect("a directory");
    assert!(matches!(
        read_existing(&path),
        Err(ExistingError::NotAFile { .. })
    ));
}
