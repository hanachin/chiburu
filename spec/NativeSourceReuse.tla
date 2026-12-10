---- MODULE NativeSourceReuse ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES first, current, phase, reads, identities, choices, charged
Vars == <<first,current,phase,reads,identities,choices,charged>>
Init == /\ first \in {0,1,2} /\ current = first /\ phase = "first"
        /\ reads = <<>> /\ identities = <<>> /\ choices = <<>> /\ charged = 0
Execute == /\ phase \in {"first","second"}
           /\ reads' = Append(reads, IF Fault = "stale-cell" THEN first ELSE current)
           /\ identities' = Append(identities, IF Fault = "reuse-string" THEN 0 ELSE Len(identities))
           /\ choices' = Append(choices, IF Fault = "stale-branch" THEN first # 0 ELSE current # 0)
           /\ charged' = charged + IF Fault = "drop-charge" THEN 1 ELSE 3
           /\ phase' = IF phase = "first" THEN "change" ELSE "done"
           /\ UNCHANGED <<first,current>>
Change == /\ phase = "change" /\ current' \in {0,1,2} /\ phase' = "second"
          /\ UNCHANGED <<first,reads,identities,choices,charged>>
Next == Execute \/ Change \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ charged = 3 * Len(reads)
          /\ Len(reads) >= 1 => reads[1] = first /\ identities[1] = 0 /\ choices[1] = (first # 0)
          /\ phase = "done" => reads[2] = current /\ identities[2] = 1 /\ choices[2] = (current # 0)
EventuallyDone == <>(phase = "done")
====
