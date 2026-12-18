---- MODULE NativeSharingWork ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* One projected integer read by an outlined function. Each distinct
\* singleton can return a constant. A shared body must read a parameter.
\* In the predicate case all observed values pass the comparison.
\* The demand and the partition are independent of the order of calls.
VARIABLES rows, kind, replay, seen, phase
vars == <<rows,kind,replay,seen,phase>>
Values == {1,2,128}
Init ==
    /\ rows \in [1..3 -> Values] /\ kind \in {"read","predicate"}
    /\ replay \in BOOLEAN /\ (replay => Cardinality({rows[i] : i \in DOMAIN rows}) > 1)
    /\ seen = {} /\ phase = "collect"
Collect ==
    /\ phase = "collect"
    /\ \E i \in DOMAIN rows \ seen : seen' = seen \cup {i}
    /\ phase' = IF seen' = DOMAIN rows THEN "plan" ELSE phase
    /\ UNCHANGED <<rows,kind,replay>>
Plan ==
    /\ phase = "plan" /\ phase' = "done"
    /\ UNCHANGED <<rows,kind,replay,seen>>
Next == Collect \/ Plan \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase = "done")

Distinct == {rows[i] : i \in seen}
N == Cardinality(Distinct)
Vary == N > 1 /\ kind = "read"
Result(v) == IF kind = "read" THEN v ELSE Bit(v > 0)
After(i) ==
    IF Vary /\ Fault # "first-value" THEN rows[i]
    ELSE Result(CHOOSE v \in Distinct : TRUE)
Parity == phase = "done" => \A i \in seen : After(i) = Result(rows[i])
\* Byte model: i32.const or local.get followed by end. The direct call
\* index stays in one byte. Type, function and section headers excluded.
Body(v) == Lit(Result(v)) + 1
OldBytes == 2 * Len(rows) + (IF 1 \in Distinct THEN Body(1) ELSE 0)
         + (IF 2 \in Distinct THEN Body(2) ELSE 0)
         + (IF 128 \in Distinct THEN Body(128) ELSE 0)
NewBytes == 2 * Len(rows) + IF Vary THEN
                Local(0) + 1 + Lit(rows[1]) + Lit(rows[2]) + Lit(rows[3])
            ELSE Body(rows[1])
\* One entry visit per call and one visit to each distinct body.
\* A proposal known on entry can use the current pass. A dedicated
\* replay repeats all the entry visits and solves the shared body.
FirstWork == Len(rows) + N
Total == Len(rows) + 1 + IF replay /\ Fault # "forget-first" THEN FirstWork ELSE 0
Accounting == phase = "done" =>
    /\ (replay => Total > FirstWork)
    /\ (~replay => Total <= FirstWork)
Report == phase = "done" =>
    LET f == rows \o <<Bit(replay),Bit(kind="read")>>
    IN /\ Measure("projected-inputs","bodies",N,1,f)
       /\ Measure("projected-inputs","passes",1,1 + Bit(replay),f)
       /\ Measure("projected-inputs","visits",FirstWork,Total,f)
       /\ Pair("projected-inputs",OldBytes,NewBytes,2,2 + Bit(Vary),f)
====
