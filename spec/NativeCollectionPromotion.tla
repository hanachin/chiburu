---- MODULE NativeCollectionPromotion ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES phase, key, seed, child, slots, published, observed
Vars == <<phase, key, seed, child, slots, published, observed>>
NoKey == "absent"

Init ==
    /\ phase = "local"
    /\ key \in {"a", "b"}
    /\ seed \in {<<>>, <<"seed">>, <<"seed", "nil">>}
    /\ child = <<>>
    /\ slots = [k \in {"left", "right", "written"} |-> 0]
    /\ published = NoKey
    /\ observed = <<>>

AllocateChild ==
    /\ phase = "local"
    /\ child' = seed
    /\ phase' = "child"
    /\ UNCHANGED <<key, seed, slots, published, observed>>

InitializeParams ==
    /\ phase = "child"
    /\ slots' = [slots EXCEPT !.left = 1,
                     !.right = IF Fault = "clone-child" THEN 2 ELSE 1]
    /\ phase' = "params"
    /\ UNCHANGED <<key, seed, child, published, observed>>

WriteKey ==
    /\ phase = "params"
    /\ slots' = [slots EXCEPT !.written = 1]
    /\ published' = IF Fault = "wrong-key" THEN NoKey ELSE key
    /\ phase' = "written"
    /\ UNCHANGED <<key, seed, child, observed>>

MutateChild ==
    /\ phase = "written"
    /\ child' = Append(child, "after")
    /\ phase' = "mutated"
    /\ UNCHANGED <<key, seed, slots, published, observed>>

Read ==
    /\ phase = "mutated"
    /\ observed' = IF Fault = "stale-read" THEN seed ELSE child
    /\ phase' = "done"
    /\ UNCHANGED <<key, seed, child, slots, published>>

BadOrder ==
    /\ Fault = "parent-first"
    /\ phase = "local"
    /\ slots' = [slots EXCEPT !.left = 1, !.right = 1]
    /\ phase' = "params"
    /\ UNCHANGED <<key, seed, child, published, observed>>

Next == AllocateChild \/ InitializeParams \/ WriteKey \/ MutateChild \/ Read
        \/ BadOrder \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)

Parity ==
    /\ phase \in {"params", "written", "mutated", "done"} =>
           slots.left = slots.right /\ slots.left = 1
    /\ phase \in {"child", "params", "written"} => child = seed
    /\ phase \in {"written", "mutated", "done"} => published = key /\ slots.written = slots.left
    /\ phase = "done" => observed = Append(seed, "after")
EventuallyDone == <>(phase = "done")
====
