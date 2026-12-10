---- MODULE NativeNestedSharedArrays ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES phase, widened, inner, outer, heap, seen
Vars == <<phase, widened, inner, outer, heap, seen>>

Init ==
    /\ phase = "narrow"
    /\ widened = FALSE
    /\ inner = 0 /\ outer = <<>> /\ heap = [i \in 1..2 |-> <<>>]
    /\ seen = <<>>

Discover ==
    /\ phase = "narrow"
    /\ widened' = (Fault # "skip-widen")
    /\ phase' = "analyzed"
    /\ UNCHANGED <<inner, outer, heap, seen>>

Publish ==
    /\ phase = "analyzed"
    /\ inner' = 1
    /\ outer' = <<IF Fault = "copy-identity" THEN 2 ELSE 1>>
    /\ heap' = [i \in 1..2 |-> IF Fault = "omit-seed" THEN <<>> ELSE <<"seed">>]
    /\ phase' = "published"
    /\ UNCHANGED <<widened, seen>>

Mutate ==
    /\ phase = "published"
    /\ heap' = [heap EXCEPT ![inner] = Append(@, "alias")]
    /\ phase' = "mutated"
    /\ UNCHANGED <<widened, inner, outer, seen>>

Read ==
    /\ phase = "mutated"
    /\ seen' = IF Fault = "stale-read" THEN <<"seed">> ELSE heap[outer[1]]
    /\ phase' = "done"
    /\ UNCHANGED <<widened, inner, outer, heap>>

Next == Discover \/ Publish \/ Mutate \/ Read \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)

Parity ==
    /\ phase # "narrow" => widened
    /\ phase \in {"published", "mutated", "done"} => outer = <<inner>>
    /\ phase = "published" => heap[inner] = <<"seed">>
    /\ phase = "done" => seen = <<"seed", "alias">>

EventuallyDone == <>(phase = "done")
====
