--------------------------- MODULE NativeBranchJoin ---------------------------
EXTENDS Integers
CONSTANT Bug
VARIABLES test, before, yesRegs, noRegs, live, event, visited, result
vars == <<test, before, yesRegs, noRegs, live, event, visited, result>>
Slots == 1..2
Registers == [Slots -> 0..1]
Events == {"none", "host", "raise"}
Observed(regs, effect) == [regs |-> [i \in live |-> regs[i]], effect |-> effect]
Reference == Observed(IF test THEN yesRegs ELSE noRegs, event)

CanJoin == event = "none" \/ Bug = "drop-effect"
Keep(i) == i \in live /\ ~(Bug = "drop-live" /\ i = 1)
Merged == [i \in Slots |-> IF Keep(i)
          THEN IF IF Bug = "swap-branch" THEN ~test ELSE test
               THEN yesRegs[i] ELSE noRegs[i]
          ELSE before[i]]
Init == /\ test \in BOOLEAN /\ before \in Registers
        /\ yesRegs \in Registers /\ noRegs \in Registers
        /\ live \in SUBSET Slots /\ event \in Events
        /\ visited = FALSE /\ result = "pending"
Run == /\ ~visited
       /\ visited' = TRUE
       /\ result' = IF CanJoin THEN Observed(Merged, "none") ELSE Reference
       /\ UNCHANGED <<test, before, yesRegs, noRegs, live, event>>
Finish == visited /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == visited => result = Reference
EventuallyDone == <>visited
=============================================================================
