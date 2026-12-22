---- MODULE NativeControlContinuation ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* Two activations share code but own different captured locals. A loop
\* yields up to twice. A failed read unwinds before the block assignment.
VARIABLES initial, count, replies, owner, pc, step, slots, error, trace, results
vars == <<initial, count, replies, owner, pc, step, slots, error, trace, results>>

Init ==
    /\ initial \in [1..2 -> 0..1] /\ count \in 0..2
    /\ replies \in [1..2 -> [1..2 -> 0..2]]
    /\ owner = 1 /\ pc = "loop" /\ step = 1 /\ slots = initial
    /\ error = 0 /\ trace = <<>> /\ results = <<>>

\* Direct execution of the bounded Ruby body, including the value seen
\* by rescue and the captured value observed in ensure on either exit.
Direct(i) ==
    LET pair == replies[i]
        failed == IF count > 0 /\ pair[1] = 0 THEN 1
                  ELSE IF count = 2 /\ pair[2] = 0 THEN 2 ELSE 0
        reads == IF failed = 0 THEN count ELSE failed
        delta(j) == IF j <= count /\ (failed = 0 \/ j < failed) /\ pair[j] = 2 THEN j ELSE 0
        value == initial[i] + delta(1) + delta(2)
    IN <<IF failed = 0 THEN value ELSE failed + value, value, SubSeq(pair, 1, reads)>>

Loop ==
    /\ pc = "loop"
    /\ IF step > count
       THEN /\ pc' = "ensure" /\ UNCHANGED <<trace, error, slots, step>>
       ELSE LET reply == replies[owner][step]
                target == IF Fault = "stale-frame" THEN 1 ELSE owner
                prior == IF Fault = "stale-backedge" THEN initial[owner] ELSE slots[owner]
                next == IF reply = 2 THEN prior + step
                        ELSE IF Fault = "drop-untaken" THEN 0 ELSE prior
            IN /\ trace' = Append(trace, reply)
               /\ IF reply = 0
                  THEN /\ pc' = "rescue" /\ error' = step /\ step' = step
                       /\ slots' = IF Fault = "publish-on-raise"
                                   THEN [slots EXCEPT ![target] = @ + 1] ELSE slots
                  ELSE /\ pc' = "loop" /\ step' = step + 1 /\ error' = error
                       /\ slots' = [slots EXCEPT ![target] = next]
    /\ UNCHANGED <<initial, count, replies, owner, results>>

Rescue ==
    /\ pc = "rescue" /\ pc' = "ensure"
    /\ error' = IF Fault = "lose-exception" THEN 0 ELSE error
    /\ UNCHANGED <<initial, count, replies, owner, results, slots, trace, step>>

Ensure ==
    /\ pc = "ensure"
    /\ results' = Append(results, <<slots[owner] + error, slots[owner], trace>>)
    /\ owner' = owner + 1 /\ pc' = IF owner = 2 THEN "done" ELSE "loop"
    /\ trace' = <<>> /\ error' = 0 /\ step' = 1
    /\ UNCHANGED <<initial, count, replies, slots>>

Next == Loop \/ Rescue \/ Ensure \/ (pc = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == \A i \in 1..Len(results) : results[i] = Direct(i)
EventuallyDone == <>(pc = "done")
====
