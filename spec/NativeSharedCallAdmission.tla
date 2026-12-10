---- MODULE NativeSharedCallAdmission ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault
VARIABLES input, phase, excluded, published, results
Vars == <<input, phase, excluded, published, results>>

Objects == {"a", "b"}
Headers == {"nil", "utf8", "binary", "ascii"}
\* The two callers of one source record may have different exclusions.
\* `compatible` abstracts receiver, argument layout and ambient control.
Inputs == [left: SUBSET Objects, right: SUBSET Objects, reads: SUBSET Objects,
           headers: [1..2 -> Headers], compatible: BOOLEAN, withinBudget: BOOLEAN]
RequiredExclusions == input.left \cup input.right
CanShare == input.compatible /\ input.withinBudget
            /\ (RequiredExclusions \cap input.reads = {})

Init ==
    /\ input \in Inputs /\ phase = "learn"
    /\ excluded = {} /\ published = FALSE /\ results = <<>>

Learn ==
    /\ phase = "learn" /\ phase' = "prove"
    /\ excluded' = IF Fault = "lose-prior-exclusion" THEN input.right
                    ELSE RequiredExclusions
    /\ UNCHANGED <<input, published, results>>

Prove ==
    /\ phase = "prove" /\ phase' = "run"
    /\ published' = /\ (input.compatible \/ Fault = "ignore-call-shape")
                    /\ (input.withinBudget \/ Fault = "publish-on-budget")
                    /\ (excluded \cap input.reads = {} \/ Fault = "allow-saved-read")
    /\ UNCHANGED <<input, excluded, results>>

\* Reference IDs stand for the two actual boundary values. nil is the
\* null reference. Distinct encodings must survive the same native ABI.
ActualRef(i) == IF input.headers[i] = "nil" THEN 0 ELSE i
SourceResults == [i \in 1..2 |-> <<ActualRef(i), input.headers[i]>>]
Run ==
    /\ phase = "run" /\ phase' = "done"
    /\ results' =
        IF ~published THEN SourceResults
        ELSE [i \in 1..2 |-> <<IF Fault = "copy-reference" /\ ActualRef(i) # 0
                              THEN i + 2 ELSE ActualRef(i),
                              IF Fault = "fix-encoding" /\ ActualRef(i) # 0
                              THEN "utf8" ELSE input.headers[i]>>]
    /\ UNCHANGED <<input, excluded, published>>

Next == Learn \/ Prove \/ Run \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity ==
    /\ (phase # "learn" => RequiredExclusions \subseteq excluded)
    /\ (published => CanShare)
    /\ (phase = "done" => results = SourceResults)
EventuallyDone == <>(phase = "done")
====
