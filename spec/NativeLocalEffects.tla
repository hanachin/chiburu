---- MODULE NativeLocalEffects ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* Two calls may alias. Each takes the old field, lazily allocates one
\* collection and copies the same reference to a second field. The
\* receiver of the second call may be frozen or have custom dispatch.
VARIABLES pc, other, frozen, custom, direct, shared
vars == <<pc, other, frozen, custom, direct, shared>>
Empty == [memo |-> 0, mirror |-> 0, prior |-> 0]
Initial == [heap |-> [o \in 1..2 |-> Empty], elements |-> <<>>, exits |-> <<>>]
Init ==
    /\ other \in 1..2 /\ frozen \in BOOLEAN /\ custom \in BOOLEAN
    /\ pc = 1 /\ direct = Initial /\ shared = Initial

Store(s, o, arg, stop, id, mirror, prior) ==
    IF stop THEN [s EXCEPT !.exits = Append(@, "raise")]
    ELSE [heap |-> [s.heap EXCEPT ![o] = [memo |-> id, mirror |-> mirror, prior |-> prior]],
          elements |-> IF id > Len(s.elements) THEN Append(s.elements, arg) ELSE s.elements,
          exits |-> Append(s.exits, id)]
Source(s, o, arg, stop) ==
    LET old == s.heap[o].memo
        slot == IF old = 0 THEN Len(s.elements) + 1 ELSE old
    IN Store(s, o, arg, stop, slot, slot, old)

Apply(s, o, arg, stop, override) ==
    LET owner == IF Fault = "owner" THEN 1 ELSE o
        from == s.heap[owner].memo
        alloc == IF Fault = "share" THEN 1 ELSE Len(s.elements) + 1
        slot == IF from = 0 \/ Fault = "stale-guard" THEN alloc ELSE from
        ref == IF Fault = "split" THEN slot + 1 ELSE slot
        old == IF Fault = "order" THEN slot ELSE from
        input == IF Fault = "argument" THEN 1 ELSE arg
    IN IF (stop /\ Fault # "frozen") \/ (override /\ Fault # "dispatch")
       THEN Source(s, o, IF override THEN 3 ELSE arg, stop)
       ELSE Store(s, owner, input, FALSE, slot, ref, old)

Step ==
    /\ pc <= 2
    /\ LET owner == IF pc = 1 THEN 1 ELSE other
           changed == pc = 2 /\ custom
           stop == pc = 2 /\ frozen
           arg == IF changed THEN 3 ELSE pc
       IN /\ direct' = Source(direct, owner, arg, stop)
          /\ shared' = Apply(shared, owner, pc, stop, changed)
    /\ pc' = pc + 1
    /\ UNCHANGED <<other, frozen, custom>>
Next == Step \/ (pc = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 3)
Parity == direct = shared
====
