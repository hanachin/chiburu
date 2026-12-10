---- MODULE NativeStringReturnJoin ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES exits, selected, producer, sameState, operation, published, privateSlot,
          phase, pending, seen, writes, escapedArgs, continuations, returned
Vars == <<exits, selected, producer, sameState, operation, published, privateSlot,
          phase, pending, seen, writes, escapedArgs, continuations, returned>>

Slots == 1..2
Unsafe == {"borrowed", "escaped", "frozen"}
Exits == {<<"fresh", "fresh">>} \cup {<<"fresh", s>> : s \in Unsafe}
         \cup {<<s, "fresh">> : s \in Unsafe}
Effects == {"hash", "array", "replace", "retag", "freeze", "private-freeze", "missing"}
Locations == {<<"none", 0>>} \cup ({<<e, n>> : e \in Effects, n \in 0..2} \ {<<"missing", 0>>})
Calls(node) == CASE node = 0 -> {1} [] node = 1 -> {2} [] OTHER -> {1}
effect == operation[1]
site == operation[2]
SharedEffect == effect # "none" /\ (site # 0 \/ effect # "private-freeze")
FreshOnAllExits == producer /\ \A slot \in Slots : exits[slot] = "fresh"
CanJoin == FreshOnAllExits /\ sameState /\ ~SharedEffect

Init ==
    /\ exits \in Exits /\ selected \in Slots /\ producer \in BOOLEAN /\ sameState \in BOOLEAN
    /\ operation \in Locations /\ published \in BOOLEAN /\ privateSlot \in 0..2
    /\ phase = "scan" /\ pending = {0} /\ seen = {} /\ writes = FALSE
    /\ escapedArgs = {} /\ continuations = 0 /\ returned = "pending"

\* Traverse reachable native bodies once even when the call graph contains a cycle.
\* Only a freeze whose private owner was proved in the region itself is exempt.
Visit ==
    /\ phase = "scan" /\ pending # {}
    /\ LET node == CHOOSE n \in pending : TRUE
           local == IF site = node THEN effect ELSE "none"
           mutates == local # "none"
                   /\ (node # 0 \/ local # "private-freeze")
                   /\ (Fault # "skip-callee-freeze" \/ node = 0 \/ local \notin {"freeze", "private-freeze"})
                   /\ (Fault # "assume-missing-pure" \/ local # "missing")
       IN /\ seen' = seen \cup {node}
          /\ pending' = ((pending \ {node}) \cup
                         (IF Fault = "skip-callees" THEN {} ELSE Calls(node))) \ seen'
          /\ writes' = (writes \/ mutates)
    /\ UNCHANGED <<exits, selected, producer, sameState, operation, published, privateSlot,
                   phase, escapedArgs, continuations, returned>>

Record ==
    /\ phase = "scan" /\ pending = {} /\ phase' = "done"
    /\ LET fresh == producer /\ (IF Fault = "some-fresh-exits"
                                  THEN \E slot \in Slots : exits[slot] = "fresh"
                                  ELSE \A slot \in Slots : exits[slot] = "fresh")
           join == fresh /\ ~writes /\ (sameState \/ Fault = "ignore-caller-state")
       IN /\ continuations' = IF join THEN 1 ELSE 2
          /\ returned' = IF join THEN "fresh" ELSE exits[selected]
    /\ escapedArgs' = {slot \in Slots : slot # privateSlot
                                         \/ (~published /\ Fault # "trust-unpublished")}
    /\ UNCHANGED <<exits, selected, producer, sameState, operation, published, privateSlot,
                   pending, seen, writes>>
Next == Visit \/ Record \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" =>
    /\ writes = SharedEffect
    /\ continuations = IF CanJoin THEN 1 ELSE 2
    /\ returned = exits[selected]
    /\ escapedArgs = IF published THEN Slots \ {privateSlot} ELSE Slots
EventuallyDone == <>(phase = "done")
====
