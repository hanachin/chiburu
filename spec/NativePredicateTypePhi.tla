---- MODULE NativePredicateTypePhi ----
EXTENDS FiniteSets
CONSTANT Fault
VARIABLES gate, klass, active, phase, admitted, gate_known
Vars == <<gate,klass,active,phase,admitted,gate_known>>
Classes == {"nil","string","int"}
Answer(g,c) == IF g THEN c = "string" ELSE active
Outcome == Answer(gate,klass)
Paths(g) == {c \in Classes : Answer(g,c) = Outcome}
Reachable == {g \in BOOLEAN : Paths(g) # {}}
Possible == UNION {Paths(g) : g \in Reachable}
Init == /\ gate \in BOOLEAN /\ klass \in Classes /\ active \in BOOLEAN
        /\ phase = "entry" /\ admitted = Classes /\ gate_known = BOOLEAN
Narrow == /\ phase = "entry" /\ phase' = "done"
          /\ admitted' = IF Fault = "one-arm" THEN Paths(TRUE) ELSE Possible
          /\ gate_known' = IF Fault = "drop-alternative" THEN {TRUE} ELSE Reachable
          /\ UNCHANGED <<gate,klass,active>>
Next == Narrow \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => (klass \in admitted /\ gate \in gate_known)
EventuallyDone == <>(phase = "done")
====
