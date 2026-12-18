---- MODULE NativeHeapEncodingWork ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* heap_strings::Facts::domains and application::analyze_passes.
\* slot 1 feeds 2 then 3, optionally back to 1. The second analysis can
\* discover a store not present in the first.
Slots == 1..3
Enc == {1,2,3}
VARIABLES seed, late, cycle, facts, done, piggyback
vars == <<seed,late,cycle,facts,done,piggyback>>
Init ==
   /\ seed \in [Slots -> SUBSET Enc] /\ late \in { {},{2} }
   /\ cycle \in BOOLEAN /\ piggyback \in BOOLEAN
   /\ facts = seed /\ done = FALSE
Propagate ==
   /\ ~done
   /\ facts' = [s \in Slots |-> facts[s] \cup
          CASE s>1 -> facts[s-1]
            [] cycle /\ Fault # "cycle" -> facts[3]
            [] OTHER -> {}]
   /\ done' = (facts'=facts \/ Fault="one-round")
   /\ UNCHANGED <<seed,cycle,late,piggyback>>
Next == Propagate \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
\* Independent oracle by graph reachability.
Expected(s) == UNION {seed[j] : j \in (IF cycle THEN Slots ELSE 1..s)}
Replay == facts[3] # {} /\ facts[3] # Enc
NewDomain == Expected(3) \cup late
UseNarrow == Replay /\ (NewDomain \subseteq facts[3] \/ Fault="stale")
Parity == done =>
    /\ \A s \in Slots : facts[s] = Expected(s)
    /\ (UseNarrow => NewDomain \subseteq facts[3])
\* The graph partition replay and the encoding replay share an entry
\* traversal. A failed proof still performed the extra traversal.
Report == done =>
    LET f == <<Cardinality(facts[3]),Bit(UseNarrow),Bit(piggyback)>>
    IN /\ Measure("heap-encoding","passes",1+Bit(piggyback),1+Bit(piggyback \/ Replay),f)
       /\ Measure("heap-encoding","modes",3,IF UseNarrow THEN Cardinality(facts[3]) ELSE 3,f)
====
