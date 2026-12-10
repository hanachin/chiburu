---- MODULE NativeSavedRead ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES initial, current, changed, getter, headerHook, result
Vars == <<initial, current, changed, getter, headerHook, result>>

Keys == {"before", "after", "content-type"}
Choices == [Keys -> {0, 1, 2}]
Init ==
    /\ initial \in Choices /\ current = initial
    /\ changed = FALSE /\ getter \in {0, 1} /\ headerHook \in BOOLEAN /\ result = <<>>
Write ==
    /\ ~changed /\ result = <<>>
    /\ \E key \in Keys, value \in 0..2:
           current' = [current EXCEPT ![key] = value]
    /\ changed' = TRUE /\ UNCHANGED <<initial, getter, headerHook, result>>
HeaderKey(hook, entry) == IF hook THEN 3 ELSE IF entry = 0 THEN 4 ELSE entry
Reference ==
    <<HeaderKey(headerHook, current["content-type"]),
      IF getter = 1 \/ current["before"] > 0 \/ current["after"] > 0
      THEN "walk" ELSE "empty",
      current["after"]>>
Read ==
    /\ result = <<>>
    /\ result' = <<HeaderKey(headerHook /\ Fault # "skip-header-hook",
                    IF changed /\ Fault # "use-stale-table" THEN current["content-type"] ELSE initial["content-type"]),
                    IF (getter = 1 /\ Fault # "ignore-getter")
                       \/ current["after"] > 0 \/ (current["before"] > 0 /\ Fault # "skip-parent")
                    THEN "walk" ELSE "empty",
                    current["after"]>>
    /\ UNCHANGED <<initial, current, changed, getter, headerHook>>
Done == /\ result # <<>> /\ UNCHANGED Vars
Spec == Init /\ [][Write \/ Read \/ Done]_Vars /\ WF_Vars(Read)
Parity == result = <<>> \/ result = Reference
EventuallyDone == <>(result # <<>>)
====
