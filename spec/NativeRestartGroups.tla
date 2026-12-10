---- MODULE NativeRestartGroups ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault

\* One group stands for an outlined root and a transitive callee. A visit
\* denotes work in the solver. The tokens below abstract the actual checks.
Bodies == {"root", "callee"}
StoreInputs == {"valid", "below-threshold", "admission-changed", "arena-changed",
                "nested-solve", "speculative-decisions-changed"}
Survival == {"proven", "removed", "replaced", "unproven-callee"}
ReplayChecks == {"root-index", "source-world", "analysis-options", "admission-reads", "heap-facts",
                 "discovered-boundaries", "native-signatures", "arena-prefix", "callee-proofs",
                 "array-domain-dependency"}
\* A closed solve can be entered through the queue or through an outline.
\* Their placement alone does not change the solve's formal inputs.
Changes == ReplayChecks \cup {"none", "unrelated-admission-fact", "different-outer-path",
                              "independent-array-domain-change"}

VARIABLES phase, built, closed, storeInput, retained, previous, survival, change,
          work, charged, restored
vars == <<phase, built, closed, storeInput, retained, previous, survival, change,
          work, charged, restored>>

Init ==
    /\ phase = "solve" /\ built = {} /\ closed = FALSE /\ storeInput \in StoreInputs
    /\ retained = FALSE /\ previous = FALSE /\ survival = "proven" /\ change = "none"
    /\ work = 0 /\ charged = 0 /\ restored = FALSE

Build(body) ==
    /\ phase = "solve" /\ body \in Bodies \ built
    /\ built' = built \cup {body} /\ work' = work + 1 /\ charged' = charged + 1
    /\ UNCHANGED <<phase, closed, storeInput, retained, previous, survival, change, restored>>

\* Even after visiting both bodies, a refusal or budget stop can prevent
\* the solver from validating and publishing the group.
Finish(ok) ==
    /\ phase = "solve" /\ (ok => built = Bodies)
    /\ phase' = "pass-end" /\ closed' = ok
    /\ retained' = ((ok \/ Fault = "retain-unfinished")
                    /\ (storeInput = "valid" \/ Fault = "retain-invalid-input"))
    /\ UNCHANGED <<built, storeInput, previous, survival, change, work, charged, restored>>

Advance ==
    /\ phase = "pass-end" /\ phase' = "lookup"
    /\ survival' \in Survival /\ change' \in Changes
    /\ previous' = (retained /\ (survival' = "proven" \/ Fault = "keep-unsealed"))
    /\ retained' = FALSE
    /\ charged' = IF Fault = "reset-total-work" THEN 0 ELSE charged
    /\ UNCHANGED <<built, closed, storeInput, work, restored>>

Use ==
    /\ phase = "lookup" /\ phase' = "done"
    /\ restored' = (previous /\ (change \notin ReplayChecks \/ Fault = "ignore-" \o change))
    /\ work' = work + (IF restored' THEN 0 ELSE Cardinality(Bodies))
    /\ charged' = charged + (IF restored' /\ Fault # "charge-replay" THEN 0 ELSE Cardinality(Bodies))
    /\ UNCHANGED <<built, closed, storeInput, retained, previous, survival, change>>

Next == (\E body \in Bodies : Build(body)) \/ (\E ok \in BOOLEAN : Finish(ok))
        \/ Advance \/ Use \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

Publication ==
    /\ (retained \/ previous => closed /\ built = Bodies /\ storeInput = "valid")
    /\ (previous => survival = "proven")
ReplayEligibility ==
    phase = "done" => (restored = (closed /\ storeInput = "valid" /\ survival = "proven"
                                   /\ change \notin ReplayChecks))
Accounting == charged = work
EventuallyDone == <>(phase = "done")
====
