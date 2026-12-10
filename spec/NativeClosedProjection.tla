---- MODULE NativeClosedProjection ----
EXTENDS Integers, FiniteSets
CONSTANT Fault
VARIABLES phase, left, right, a, b, metadata, roots, same, bodies, artifact
Vars == <<phase,left,right,a,b,metadata,roots,same,bodies,artifact>>
Names == {1,2}
Keys == [tag: {"sequence","record"}, fields: (Names \X Names)]
Init ==
    /\ phase = "analyze"
    /\ left \in SUBSET Names /\ right \in SUBSET Names
    /\ a \in Keys /\ b \in Keys /\ metadata \in SUBSET Names
    /\ roots = {} /\ same = FALSE /\ bodies = TRUE /\ artifact = FALSE
Close ==
    /\ phase = "analyze"
    /\ bodies
    /\ roots' = left \cup metadata
    /\ same' = IF Fault = "forget-tag" THEN a.fields = b.fields ELSE a = b
    /\ phase' = "closed"
    /\ UNCHANGED <<left,right,a,b,metadata,bodies,artifact>>
Project ==
    /\ phase = "closed"
    /\ roots' = (IF Fault = "reuse-heap" THEN left ELSE right)
                 \cup (IF Fault = "drop-metadata" THEN {} ELSE metadata)
    /\ bodies' = (Fault = "retain-source")
    /\ phase' = "emit"
    /\ UNCHANGED <<left,right,a,b,metadata,same,artifact>>
Emit ==
    /\ phase = "emit"
    /\ artifact' = TRUE
    /\ phase' = "done"
    /\ UNCHANGED <<left,right,a,b,metadata,roots,same,bodies>>
Next == Close \/ Project \/ Emit \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity ==
    /\ phase = "analyze" => bodies /\ ~artifact
    /\ phase # "analyze" => same = (a = b)
    /\ phase = "closed" => roots = left \cup metadata
    /\ phase \in {"emit","done"} => ~bodies /\ roots = right \cup metadata
    /\ artifact => phase = "done"
EventuallyDone == <>(phase = "done")
====
