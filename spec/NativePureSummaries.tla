---- MODULE NativePureSummaries ----
EXTENDS Naturals
CONSTANT Fault

Kinds == {"constant", "saved", "receiver", "argument"}
Signatures == 0..1
NoProof == <<>>

VARIABLES kind, signature, world, pass, budget, phase, shared, local, agreed
vars == <<kind, signature, world, pass, budget, phase, shared, local, agreed>>

Init ==
    /\ kind \in Kinds /\ signature \in Signatures /\ world = "initialized"
    /\ pass = 1 /\ budget = TRUE /\ phase = "unseen"
    /\ shared = [sig \in Signatures |-> NoProof] /\ local = NoProof /\ agreed = TRUE

\* `world` distinguishes the initialized program from request-time changes
\* such as a different constant. A signature stands for all call key fields.
WorldOffset == IF world = "initialized" THEN 0 ELSE 4
Reference(visible) ==
    CASE kind = "constant" -> WorldOffset + 2 + signature
      [] kind = "saved" -> WorldOffset + visible
      [] OTHER -> visible

Admitted == kind \in {"constant", "saved"} \/
            (kind = "receiver" /\ Fault = "caller-state") \/
            (kind = "argument" /\ Fault = "opaque-truth")

Encounter ==
    /\ phase = "unseen" /\ phase' = "seen"
    /\ UNCHANGED <<kind, signature, world, pass, budget, shared, local, agreed>>

Prove ==
    /\ phase = "seen" /\ phase' = "proved"
    /\ LET mayShare == world = "initialized" \/ Fault = "ignore-request-world"
           key == IF Fault = "ignore-signature" THEN 0 ELSE signature
           prior == IF mayShare THEN shared[key] ELSE NoProof
       IN /\ local' = IF ~budget /\ Fault # "ignore-attempt-budget" THEN NoProof
                      ELSE IF prior # NoProof THEN prior
                      ELSE IF Admitted THEN <<Reference(0)>> ELSE NoProof
          /\ shared' = IF world = "initialized" /\ local' # NoProof
                       THEN [shared EXCEPT ![signature] = local'] ELSE shared
    /\ UNCHANGED <<kind, signature, world, pass, budget, agreed>>

Use(visible) ==
    /\ phase = "proved"
    /\ LET reuse == local # NoProof /\
                    (kind # "saved" \/ visible = 0 \/ Fault = "ignore-overlay")
           actual == IF reuse THEN local[1] ELSE Reference(visible)
       IN agreed' = (actual = Reference(visible))
    /\ phase' = IF pass = 1 THEN "restart" ELSE "done"
    /\ UNCHANGED <<kind, signature, world, pass, budget, shared, local>>

Restart ==
    /\ phase = "restart" /\ pass = 1 /\ pass' = 2 /\ phase' = "unseen"
    /\ signature' \in Signatures /\ world' \in {"initialized", "changed"}
    /\ budget' \in BOOLEAN /\ local' = NoProof
    /\ UNCHANGED <<kind, shared, agreed>>

Next == Encounter \/ Prove \/ (\E visible \in 0..1 : Use(visible)) \/ Restart
        \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

Agreement == agreed
AttemptDiscipline == (phase \in {"unseen", "seen"} \/ ~budget) => local = NoProof
EventuallyDone == <>(phase = "done")
====
