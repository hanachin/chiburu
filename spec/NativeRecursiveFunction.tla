---- MODULE NativeRecursiveFunction ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault
VARIABLES phase, known, pass, depth, leaf, frames, slot, writes, result, payload
Vars == <<phase, known, pass, depth, leaf, frames, slot, writes, result, payload>>
Init == /\ phase = "infer" /\ known = {} /\ pass = 0
        /\ depth \in 0..3 /\ leaf \in {"return", "raise"}
        /\ frames = <<>> /\ slot = 99 /\ writes = <<>>
        /\ result = "pending" /\ payload = <<>>
Infer == /\ phase = "infer"
         /\ known' = IF pass = 0 THEN {"return"} ELSE {"return", "raise"}
         /\ pass' = pass + 1
         /\ phase' = IF pass = 2 \/ Fault = "emit-early" THEN "enter" ELSE "infer"
         /\ UNCHANGED <<depth, leaf, frames, slot, writes, result, payload>>
Enter == /\ phase = "enter"
         /\ frames' = Append(frames, slot)
         /\ slot' = Len(frames)
         /\ writes' = Append(writes, Len(frames))
         /\ phase' = IF Len(frames) = depth THEN "leaf" ELSE "enter"
         /\ UNCHANGED <<known, pass, depth, leaf, result, payload>>
Leaf == /\ phase = "leaf" /\ phase' = "leave"
        /\ result' = leaf
        /\ payload' = IF leaf = "raise" THEN <<depth, "message", depth>> ELSE <<>>
        /\ UNCHANGED <<known, pass, depth, leaf, frames, slot, writes>>
Leave == /\ phase = "leave" /\ Len(frames) > 0
         /\ slot' = IF Fault = "lose-caller-slot" THEN slot ELSE frames[Len(frames)]
         /\ frames' = SubSeq(frames, 1, Len(frames)-1)
         /\ writes' = IF Fault = "rollback-heap" THEN <<>> ELSE writes
         /\ result' = IF Fault = "lose-error" THEN "return" ELSE result
         /\ payload' = IF Fault = "replace-identity" /\ leaf = "raise" THEN <<depth+1, "message", depth>> ELSE payload
         /\ phase' = IF Len(frames) = 1 THEN "done" ELSE "leave"
         /\ UNCHANGED <<known, pass, depth, leaf>>
Next == Infer \/ Enter \/ Leaf \/ Leave \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (phase # "infer" => known = {"return", "raise"})
          /\ (phase = "done" => /\ slot = 99 /\ result = leaf
                 /\ writes = [i \in 1..(depth+1) |-> i-1]
                 /\ (leaf = "raise" => payload = <<depth, "message", depth>>))
EventuallyDone == <>(phase = "done")
====
