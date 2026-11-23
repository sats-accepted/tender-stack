# Spec NN: Service

One spec per service: what its module guarantees, and the facts that
guarantee rests on. A spec describes behaviour, never progress; what is
built next is the plan's.

## Motivation

What calls this service and why it exists. What was rejected, and why.

## Behaviour

Rules a test or a reader can check: "When X, the module must Y."

## Boundaries

What the module owns, what it leaves to the host or the network, and
what it assumes of each.

## Failure modes

What can go wrong and what the module does about it, as the operator
sees it. Where state is lost, say whose and how it comes back.

## Constraints

Hard limits on the solution: security properties, networks it is and
is not fit for, compatibility with its callers.

## Evidence

Each upstream fact this spec relies on, one line apiece: the claim, the
date it was checked, the source (file and line at a pinned commit, or
the document). Inferences are marked as such.

## Open questions

What is undecided, and what would settle it.
