---- MODULE NativeHandlerJoin ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES first, second, arm, phase, merged, result
Vars == <<first, second, arm, phase, merged, result>>

Arrivals == [pending : {"return", "raise", "jump"},
             payload : 0..1, context : 0..1, store : 0..1, effects : 0..1]
Init == /\ first \in Arrivals /\ second \in Arrivals /\ arm \in 1..2
        /\ phase = "arrival" /\ merged = FALSE /\ result = <<>>
Original == IF arm = 1 THEN first ELSE second
Compatible == /\ ((first.pending = second.pending /\ first.payload = second.payload)
                   \/ Fault = "drop-pending")
              /\ (first.context = second.context \/ Fault = "drop-context")
              /\ (first.store = second.store \/ Fault = "drop-store")
              /\ (first.effects = second.effects \/ Fault = "drop-effects")
Resume(a) == <<a.pending, a.payload, a.context, a.store, a.effects>>
Run == /\ phase = "arrival" /\ phase' = "done" /\ merged' = Compatible
       /\ result' = Resume(IF Compatible THEN first ELSE Original)
       /\ UNCHANGED <<first, second, arm>>
Next == Run \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => (result = Resume(Original) /\ (merged => first = second))
EventuallyDone == <>(phase = "done")
====
