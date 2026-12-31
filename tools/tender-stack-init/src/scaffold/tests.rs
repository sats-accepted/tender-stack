use super::*;
use crate::model::*;
use crate::test_dir::TestDir;

fn deployment(profile: ProfileConfig) -> Deployment {
    Deployment {
        network: Network::Mutinynet,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        profile,
        metrics: None,
    }
}

fn private() -> Deployment {
    deployment(ProfileConfig::PrivateNode(PrivateNodeConfig::default()))
}

fn full() -> Deployment {
    deployment(ProfileConfig::FullLsp(FullLspConfig {
        alias: None,
        announcement_addresses: None,
        listener: NodeListener::default(),
        lsps2: Lsps2Config::default_preset(),
        stack: WalletStack::default(),
        peers: Vec::new(),
    }))
}

fn write(
    dir: &Path,
    overwrite: Overwrite,
    git: Git,
    d: &Deployment,
    downgrade: Downgrade,
) -> Result<Report, ScaffoldError> {
    let target = Target::Repository {
        dir: dir.to_path_buf(),
        overwrite,
        git,
    };
    preflight(target, Path::new(TEMPLATE_DIR))?.write(d, downgrade)
}

fn fresh(dir: &Path, git: Git, d: &Deployment) -> Result<Report, ScaffoldError> {
    write(dir, Overwrite::Refuse, git, d, Downgrade::Refuse)
}

fn force(dir: &Path, d: &Deployment, downgrade: Downgrade) -> Result<Report, ScaffoldError> {
    write(dir, Overwrite::Force, Git::Stage, d, downgrade)
}

fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(dir)
        .expect("a directory")
        .map(|e| {
            e.expect("an entry")
                .file_name()
                .into_string()
                .expect("UTF-8")
        })
        .collect();
    names.sort();
    names
}

fn mode(path: &Path) -> u32 {
    fs::metadata(path).expect("metadata").permissions().mode() & 0o7777
}

fn status(dir: &Path) -> String {
    run_git(dir, &["status", "--porcelain"]).expect("git status")
}

const ALL: [&str; 7] = [
    ".gitignore",
    "README.md",
    "flake.nix",
    "host.nix",
    "justfile",
    "tender-stack.toml",
    "vm.nix",
];

#[test]
fn the_list_is_the_whole_template() {
    assert_eq!(names(Path::new(TEMPLATE_DIR)), ALL);
}

#[test]
fn a_scaffold_is_writable_and_staged() {
    let tmp = TestDir::new("scaffold");
    let dir = tmp.path().join("a/b");
    let report = fresh(&dir, Git::Stage, &private()).expect("writes");
    let mut written = report.written;
    written.sort_unstable();
    assert_eq!(written, ALL);
    assert!(report.kept_untracked.is_empty());
    let mut expected = ALL.to_vec();
    expected.insert(0, ".git");
    expected.sort_unstable();
    assert_eq!(names(&dir), expected);
    for name in ALL {
        assert_eq!(mode(&dir.join(name)), 0o644, "{name}");
    }
    assert_eq!(mode(&dir), 0o755);
    assert_eq!(mode(&tmp.path().join("a")), 0o755);
    let staged: String = ALL.iter().map(|n| format!("A  {n}\n")).collect();
    assert_eq!(status(&dir), staged);
    assert_eq!(
        fs::read_to_string(dir.join("tender-stack.toml")).expect("tender-stack.toml"),
        render(&private())
    );
}

#[test]
fn no_git() {
    let tmp = TestDir::new("no-git");
    fresh(tmp.path(), Git::Skip, &private()).expect("writes");
    assert_eq!(names(tmp.path()), ALL);
}

#[test]
fn one_taken_name_writes_nothing() {
    let tmp = TestDir::new("taken");
    fs::write(tmp.path().join("vm.nix"), "mine").expect("writes");
    std::os::unix::fs::symlink("nowhere", tmp.path().join("tender-stack.toml")).expect("a link");
    let e = fresh(tmp.path(), Git::Stage, &private()).expect_err("refused");
    assert!(
        matches!(&e, ScaffoldError::Exists { paths }
            if *paths == [tmp.path().join("vm.nix"), tmp.path().join("tender-stack.toml")]),
        "{e}"
    );
    assert_eq!(names(tmp.path()), ["tender-stack.toml", "vm.nix"]);
}

#[test]
fn force_refuses_a_symlinked_deployment_file() {
    let tmp = TestDir::new("symlinked");
    std::os::unix::fs::symlink("elsewhere", tmp.path().join("tender-stack.toml")).expect("a link");
    let e = force(tmp.path(), &private(), Downgrade::Allow).expect_err("refused");
    assert!(
        matches!(e, ScaffoldError::Existing(ExistingError::Symlink { .. })),
        "{e}"
    );
    assert_eq!(names(tmp.path()), ["tender-stack.toml"]);
}

#[test]
fn force_replaces_only_the_deployment_file() {
    let tmp = TestDir::new("force");
    let dir = tmp.path();
    fresh(dir, Git::Stage, &private()).expect("writes");
    fs::write(dir.join("host.nix"), "mine").expect("writes");
    fs::remove_file(dir.join("vm.nix")).expect("removes");
    let report = force(dir, &full(), Downgrade::Refuse).expect("writes");
    assert_eq!(report.written, ["vm.nix", "tender-stack.toml"]);
    assert!(report.kept_untracked.is_empty());
    assert_eq!(
        fs::read_to_string(dir.join("host.nix")).expect("kept"),
        "mine"
    );
    assert!(dir.join("vm.nix").exists());
    assert_eq!(
        fs::read_to_string(dir.join("tender-stack.toml")).expect("tender-stack.toml"),
        render(&full())
    );
    assert_eq!(mode(&dir.join("tender-stack.toml")), 0o644);
    let mut expected = ALL.to_vec();
    expected.insert(0, ".git");
    expected.sort_unstable();
    assert_eq!(names(dir), expected);
}

#[test]
fn force_names_the_kept_files_git_does_not_track() {
    let tmp = TestDir::new("untracked");
    fs::write(tmp.path().join("host.nix"), "mine").expect("writes");
    fs::write(tmp.path().join("flake.nix"), "mine").expect("writes");
    let report = force(tmp.path(), &private(), Downgrade::Refuse);
    // No tender-stack.toml was there, so there is nothing for the guard to protect.
    assert_eq!(
        report.expect("writes").kept_untracked,
        ["flake.nix", "host.nix"]
    );
}

#[test]
fn force_keeps_the_fork_guard() {
    let tmp = TestDir::new("downgrade");
    let dir = tmp.path();
    fresh(dir, Git::Stage, &full()).expect("writes");
    fs::remove_file(dir.join("vm.nix")).expect("removes");
    let e = force(dir, &private(), Downgrade::Refuse).expect_err("refused");
    assert!(matches!(e, ScaffoldError::ForkDowngrade { .. }), "{e}");
    assert!(!dir.join("vm.nix").exists());
    assert_eq!(
        fs::read_to_string(dir.join("tender-stack.toml")).expect("tender-stack.toml"),
        render(&full())
    );
    force(dir, &private(), Downgrade::Allow).expect("writes");
    assert_eq!(
        fs::read_to_string(dir.join("tender-stack.toml")).expect("tender-stack.toml"),
        render(&private())
    );
}

#[test]
fn a_missing_template_writes_nothing() {
    let tmp = TestDir::new("template");
    let dir = tmp.path().join("out");
    let target = Target::Repository {
        dir: dir.clone(),
        overwrite: Overwrite::Refuse,
        git: Git::Skip,
    };
    let e = preflight(target, &tmp.path().join("none"))
        .err()
        .expect("refused");
    assert!(matches!(e, ScaffoldError::Template { .. }), "{e}");
    assert!(!dir.exists());
}
