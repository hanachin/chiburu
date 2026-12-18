---- MODULE NativeDependencyWorklist ----
EXTENDS Naturals, FiniteSets
CONSTANT Fault

\* All directed graphs of three specializations. The absence of a normal
\* result is itself observed. Once a call returns, an additional call can
\* become reachable. A self edge can expose a new exception on the next round.
Nodes == 1..3
VARIABLES edges, heap, full, cached, dirty, visits, baseline, done
vars == <<edges, heap, full, cached, dirty, visits, baseline, done>>
Empty == [i \in Nodes |-> {}]
Init ==
    /\ edges \in SUBSET (Nodes \X Nodes)
    /\ heap = FALSE
    /\ full = Empty /\ cached = Empty /\ dirty = Nodes
    /\ visits = 0 /\ baseline = 0 /\ done = FALSE

Direct(i) == {j \in Nodes : <<i, j>> \in edges}
Reads(i, s) ==
    Direct(i) \cup (IF i = 1 /\ 2 \in Direct(i) /\ "return" \in s[2] THEN {3} ELSE {})
\* In the second round, a shared slot becomes mutable independently of
\* the method results. Only the first function queries that slot.
Answer(i, s) ==
    (CASE i = 2 -> {"return"} [] i = 3 -> {"raise"} [] OTHER -> {})
    \cup (IF i = 1 /\ heap THEN {"mutable"} ELSE {})
    \cup UNION {s[j] : j \in Reads(i, s)}
    \cup (IF i \in Direct(i) /\ "return" \in s[i] THEN {"raise"} ELSE {})

Observed(i, s) ==
    CASE Fault = "reverse" -> {j \in Nodes : i \in Reads(j, s)}
      [] Fault = "self" -> Reads(i, s) \ {i}
      [] Fault = "empty" -> {j \in Reads(i, s) : s[j] # {}}
      [] OTHER -> Reads(i, s)
Changed(old, new) == {i \in Nodes : old[i] # new[i]}
Step ==
    /\ ~done
    /\ heap' = (baseline >= Cardinality(Nodes))
    /\ full' = [i \in Nodes |-> Answer(i, full)]
    /\ cached' = [i \in Nodes |-> IF i \in dirty THEN Answer(i, cached) ELSE cached[i]]
    /\ dirty' = IF Fault = "all" THEN Nodes ELSE
            {i \in Nodes : Observed(i, cached) \cap Changed(cached, cached') # {}}
            \cup (IF heap' # heap /\ Fault # "heap" THEN {1} ELSE {})
    /\ visits' = visits + Cardinality(dirty)
    /\ baseline' = baseline + Cardinality(Nodes)
    /\ done' = (full' = full /\ heap' = heap)
    /\ UNCHANGED edges
Next == Step \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == full = cached
Work == visits <= baseline /\ (done => dirty = {})
====
