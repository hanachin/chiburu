---- MODULE NativeWitProjection ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES parts, header, i, mode, total, phase, result
Vars == <<parts,header,i,mode,total,phase,result>>
Tags == {"ascii","binary","utf8","nil"}
Length(p) == CASE p = "nil" -> 0 [] p = "utf8" -> 2 [] OTHER -> 1
Sep(index) == IF header /\ index > 1 THEN 1 ELSE 0
Limit == 3
RECURSIVE Size(_)
Size(index) == IF index = 0 THEN 0 ELSE Size(index-1) + Length(parts[index]) + Sep(index)
Encodings == {parts[j] : j \in 1..Len(parts)} \ {"ascii","nil"}
Reference == /\ (header \/ "nil" \notin {parts[j] : j \in 1..Len(parts)})
             /\ Cardinality(Encodings) <= 1
             /\ Size(Len(parts)) <= Limit
Init == /\ parts \in UNION {[1..n -> Tags] : n \in 0..3} /\ header \in BOOLEAN
        /\ i = 0 /\ mode = "ascii" /\ total = 0 /\ phase = "measure" /\ result = FALSE
Part == parts[i+1]
Width == Length(Part) + (IF Fault = "skip-separator" THEN 0 ELSE Sep(i+1))
Bad == \/ (~header /\ Part = "nil" /\ Fault # "accept-body-nil")
       \/ (Part \in {"binary","utf8"} /\ mode \notin {"ascii",Part} /\ Fault # "ignore-encoding")
       \/ (total + Width > Limit)
Read == /\ phase = "measure" /\ i < Len(parts)
        /\ i' = i+1 /\ total' = total + Width
        /\ phase' = IF Bad THEN "done" ELSE "measure"
        /\ mode' = IF Part \in {"binary","utf8"} THEN Part ELSE mode
        /\ UNCHANGED <<parts,header,result>>
Finish == /\ phase = "measure" /\ i = Len(parts)
          /\ phase' = "done" /\ result' = TRUE
          /\ UNCHANGED <<parts,header,i,mode,total>>
Next == Read \/ Finish \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => (result = Reference /\ (result => total = Size(Len(parts))))
EventuallyDone == <>(phase = "done")
====
