use super::*;

fn exited(code: i32, stdout: &str, stderr: &str) -> Output {
    Output {
        ended: Ended::Exited(code),
        stdout: stdout.into(),
        stderr: stderr.into(),
    }
}

fn event(details: &str) -> String {
    format!(
        r#"{{"user_channel_id": "7", "state": 3, "reason": {{"kind": 1, "message": "why"{details}}}}}"#
    )
}

const INITIATED: &str = "Channel open initiated: 7 (waiting up to 60s for the counterparty)\n";

fn reason(text: &str) -> String {
    text.into()
}

#[test]
fn a_broadcast_needs_a_funding_output() {
    assert_eq!(
        open_outcome(&exited(
            0,
            r#"{"user_channel_id": "7", "funding_txo": "ab:0", "state": 1}"#,
            INITIATED
        )),
        OpenOutcome::BroadcastPending {
            user_channel_id: "7".into(),
            funding_txo: "ab:0".into(),
        }
    );
    for stdout in [
        r#"{"user_channel_id": "7", "funding_txo": null}"#,
        r#"{"user_channel_id": "7", "funding_txo": ""}"#,
        "not JSON",
    ] {
        assert!(
            matches!(
                open_outcome(&exited(0, stdout, "")),
                OpenOutcome::Unknown {
                    exit_code: Some(0),
                    ..
                }
            ),
            "{stdout}"
        );
    }
}

#[test]
fn a_failed_wait_says_who_closed_it() {
    let counterparty = |msg: &str| {
        event(&format!(
            r#", "details": {{"counterparty_force_closed": {{"peer_msg": "{msg}"}}}}"#
        ))
    };
    let below = "Funding satoshis (1) is less than the user specified limit (50000)";
    assert_eq!(
        open_outcome(&exited(2, &counterparty(below), INITIATED)),
        OpenOutcome::CounterpartyMinRejected {
            observed_min_sats: 50_000,
            kind: MinKind::Funding,
            peer_msg: below.into(),
        }
    );
    assert_eq!(
        open_outcome(&exited(2, &counterparty("go away"), INITIATED)),
        OpenOutcome::CounterpartyRejected {
            peer_msg: "go away".into()
        }
    );
    // Our own funding check failing with a peer's wording is not the peer's minimum.
    let holder = event(&format!(
        r#", "details": {{"holder_force_closed": {{"message": "{below}"}}}}"#
    ));
    assert_eq!(
        open_outcome(&exited(2, &holder, INITIATED)),
        OpenOutcome::HolderFundingFailed {
            reason: reason("why")
        }
    );
    assert_eq!(
        open_outcome(&exited(2, &event(""), INITIATED)),
        OpenOutcome::OpenFailed {
            reason: reason("why")
        }
    );
    assert!(matches!(
        open_outcome(&exited(2, "", "error: unexpected argument")),
        OpenOutcome::Unknown {
            exit_code: Some(2),
            ..
        }
    ));
}

#[test]
fn a_request_error_is_definite_only_when_the_server_refused() {
    let error = |line: &str| open_outcome(&exited(1, "", &format!("{line}\n")));
    assert_eq!(
        error(&format!("Error (Lightning Error): {INSUFFICIENT_FUNDS}")),
        OpenOutcome::InsufficientFunds {
            reason: INSUFFICIENT_FUNDS.into()
        }
    );
    assert_eq!(
        error("Error (Lightning Error): Network connection closed."),
        OpenOutcome::PeerDisconnected {
            reason: CONNECTION_CLOSED.into()
        }
    );
    assert_eq!(
        error("Error (Lightning Error): Failed to create channel."),
        OpenOutcome::LocalRefusal {
            reason: reason("Failed to create channel.")
        }
    );
    assert_eq!(
        error("Error (Invalid Request): The given socket address is invalid."),
        OpenOutcome::LocalRefusal {
            reason: reason("The given socket address is invalid.")
        }
    );
    for ambiguous in [
        "Error (Internal Error): transport error",
        "Error (Internal Server Error): Failed to persist data.",
        "",
    ] {
        assert!(
            matches!(
                error(ambiguous),
                OpenOutcome::Unknown {
                    exit_code: Some(1),
                    ..
                }
            ),
            "{ambiguous}"
        );
    }
}

#[test]
fn an_initiated_open_that_is_not_resolved_timed_out() {
    let timed_out = OpenOutcome::TimedOut {
        user_channel_id: Some("7".into()),
    };
    assert_eq!(open_outcome(&exited(3, "", INITIATED)), timed_out);
    assert_eq!(
        open_outcome(&exited(
            1,
            "",
            &format!("{INITIATED}Error (Internal Error): stream closed\n")
        )),
        timed_out
    );
    assert_eq!(
        open_outcome(&exited(3, "", "")),
        OpenOutcome::TimedOut {
            user_channel_id: None
        }
    );
}

#[test]
fn a_command_that_did_not_exit_is_unknown() {
    for ended in [
        Ended::Signaled,
        Ended::DeadlineExceeded,
        Ended::NotStarted("no such file".into()),
    ] {
        let output = Output {
            ended,
            stdout: String::new(),
            stderr: INITIATED.into(),
        };
        assert!(matches!(
            open_outcome(&output),
            OpenOutcome::Unknown {
                exit_code: None,
                ..
            }
        ));
    }
}
