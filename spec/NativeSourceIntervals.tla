---- MODULE NativeSourceIntervals ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault

\* Two activations read left.child.value and compare a non-ASCII key
\* against a UTF-8 literal. A second activation can have a different
\* alias, value, key encoding, dispatch or non-local exit.
VARIABLES child, value, utf8, override, exit, pc, direct, shared, work
vars == <<child, value, utf8, override, exit, pc, direct, shared, work>>
Init ==
    /\ child \in [1..2 -> 1..2] /\ value \in [1..2 -> 1..2]
    /\ utf8 \in [1..2 -> BOOLEAN] /\ override \in BOOLEAN
    /\ exit \in {"normal", "raise", "break"}
    /\ pc = 1 /\ direct = <<>> /\ shared = <<>> /\ work = 0

\* The continuation writes through the actual root, preserves the
\* exception cause or block target and runs the caller's ensure.
Resume(i, slot, answer, mode) ==
    [store |-> [index |-> slot, result |-> answer],
     cause |-> IF mode = "raise" THEN i ELSE 0,
     target |-> IF mode = "break" THEN i ELSE 0, ensure |-> i]

Step ==
    /\ pc <= 2
    /\ LET i == pc
           custom == i = 2 /\ override
           mode == IF i = 1 THEN "normal" ELSE exit
           amount == IF child[i] = 1 THEN value[i] ELSE 3
           normal == (IF utf8[i] THEN amount ELSE 0) + (IF custom THEN 4 ELSE 0)
           replay == ~custom \/ Fault = "ignore-dispatch"
           root == IF Fault = "first-root" THEN child[1] ELSE child[i]
           arg == IF Fault = "first-value" THEN value[1] ELSE value[i]
           tag == IF Fault = "first-tag" THEN utf8[1] ELSE utf8[i]
           read == IF root = 1 THEN arg ELSE 3
           result == IF ~replay THEN normal ELSE IF tag THEN read ELSE 0
           resume == IF Fault = "drop-exit" /\ replay THEN "normal" ELSE mode
           context == IF Fault = "first-frame" /\ replay THEN 1 ELSE i
           same == i = 2 /\ ~custom /\ child[1] = child[i]
       IN /\ direct' = Append(direct, Resume(i, child[i], normal, mode))
          /\ shared' = Append(shared, Resume(context, root, result, resume))
          /\ work' = work + (IF same /\ Fault # "replay" THEN 0 ELSE 1)
    /\ pc' = pc + 1
    /\ UNCHANGED <<child, value, utf8, override, exit>>
Next == Step \/ (pc = 3 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(pc = 3)
Parity == direct = shared
\* One body per alias shape and dispatch, independent of the value
\* and encoding. Calls and the continuations are outside this cost.
Bodies == pc = 3 => work = Cardinality({<<child[i], i = 2 /\ override>> : i \in 1..2})
====
