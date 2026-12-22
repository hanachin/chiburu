---- MODULE NativeSpecializedContinuation ----
EXTENDS Naturals
CONSTANT Fault

\* The first body proved a read of an absent nested field followed by
\* a store to the root. Rebind that proof in a second specialization.
\* The actual row can be empty because the field was never projected.
VARIABLES field, projected, writable, argument, target, done, result, reused
vars == <<field, projected, writable, argument, target, done, result, reused>>

Init ==
    /\ field \in {"absent", "nil", "one"}
    /\ projected \in BOOLEAN
    /\ writable \in BOOLEAN
    /\ argument \in 0..1
    /\ target \in {"root", "child"}
    /\ done = FALSE /\ result = <<>> /\ reused = FALSE

Observe(f, n, owner) ==
    <<f # "absent", n + (IF f = "one" THEN 1 ELSE 0), owner>>

Apply ==
    /\ ~done
    /\ LET row == IF projected THEN field ELSE "absent"
           allowed == /\ projected \/ Fault = "omit-read"
                      /\ writable \/ Fault = "omit-write"
                      /\ target = "root" \/ Fault = "omit-owner"
           hit == allowed /\ (row = "absent" \/ Fault = "omit-value")
           arg == IF Fault = "stale-input" THEN 0 ELSE argument
       IN /\ reused' = hit
          /\ result' = IF hit THEN Observe("absent", arg, "root")
                         ELSE Observe(field, argument, target)
    /\ done' = TRUE
    /\ UNCHANGED <<field, projected, writable, argument, target>>

Next == Apply \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == done =>
    /\ result = Observe(field, argument, target)
    /\ reused = (projected /\ writable /\ target = "root" /\ field = "absent")
EventuallyDone == <>done
====
