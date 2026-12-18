---- MODULE NativeStagedEffects ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* The child points back to its parent. The same argument can be passed
\* through two references, and the Hash read can use a different key.
\* The second call may fail after assigning the child but before the store.
VARIABLES pc, alias, key, frozen, direct, planned
vars == <<pc, alias, key, frozen, direct, planned>>
Empty == [children |-> <<>>, field |-> [o \in 1..2 |-> 0],
          table |-> [o \in 1..2 |-> [k \in 1..2 |-> 0]], exits |-> <<>>]
Init ==
    /\ pc = 1 /\ alias \in 1..2 /\ key \in 1..2 /\ frozen \in BOOLEAN
    /\ direct = Empty /\ planned = Empty

Prefix(s, owner) ==
    [s EXCEPT !.children = Append(@, owner), !.field[owner] = Len(s.children) + 1]

Source(s, owner, reader, k, stop) ==
    LET a == Prefix(s, owner)
        b == [a EXCEPT !.table[owner][1] = a.field[reader]]
    IN IF stop THEN [a EXCEPT !.exits = Append(@, "raise")]
       ELSE [b EXCEPT !.exits = Append(@, b.table[reader][k])]

Replay(s, owner, reader, k, stop) ==
    LET child == IF Fault = "reuse" THEN 1 ELSE Len(s.children) + 1
        parent == IF Fault = "parent" THEN 1 ELSE owner
        field == IF reader = owner /\ Fault # "stale-field" THEN child ELSE s.field[reader]
        hit == reader = owner /\ (k = 1 \/ Fault = "collapse-keys")
        value == IF hit /\ Fault # "stale-element" THEN field ELSE s.table[reader][k]
        original == IF Fault = "leak-prefix" THEN Prefix(s, owner) ELSE s
    IN IF stop /\ Fault # "ignore-frozen"
       THEN Source(original, owner, reader, k, stop)
       ELSE [s EXCEPT !.children = Append(@, parent), !.field[owner] = child,
                      !.table[owner][1] = field, !.exits = Append(@, value)]

Step ==
    /\ pc <= 2
    /\ LET reader == IF pc = 1 THEN 1 ELSE alias
           stop == pc = 2 /\ frozen
       IN /\ direct' = Source(direct, pc, reader, key, stop)
          /\ planned' = Replay(planned, pc, reader, key, stop)
    /\ pc' = pc + 1
    /\ UNCHANGED <<alias, key, frozen>>
Next == Step \/ (pc = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 3)
Parity == direct = planned
====
