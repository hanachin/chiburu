---- MODULE NativeGraphPartition ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Fault

\* Four observed calls to one source record. Each column names a leaf
\* in the common receiver/argument index space. The two different
\* rooted graphs in each shape case cannot share a body.
Rows == 1..4
Shapes == {"alias", "cycle", "class", "frozen", "presence", "borrowed"}
Cases == Shapes \cup {"cell-a", "cell-b", "coupled", "test", "uniform"}
Hard(s, i) ==
    CASE s = "alias"    -> <<1, IF i < 3 THEN 1 ELSE 2>>
      [] s = "cycle"    -> <<2, IF i < 3 THEN 1 ELSE 2>>
      [] s = "class"    -> IF i < 3 THEN "A" ELSE "B"
      [] s = "frozen"   -> i < 3
      [] s = "presence" -> IF i < 3 THEN "nil" ELSE "absent"
      [] s = "borrowed" -> IF i < 3 THEN {1,2} ELSE {2,3}
      [] OTHER          -> 0

\* First fit puts 1 and 2 together and needs three groups. The optimum
\* pairs 1 with 3 and 2 with 4. The same constraint can occur in either
\* column, including one reached through an argument.
Choices == <<{0,1,2,3}, {0,1,4,5}, {0,2,6,7}, {1,4,8,9}>>
Cell(s, i, c) ==
    IF s = "coupled" THEN Choices[IF c = "cell-a" THEN i ELSE <<1,3,2,4>>[i]]
    ELSE IF s = c THEN Choices[i]
    ELSE IF s = "test" /\ c = "cell-a" THEN <<{1,2}, {1,5}, {5,6}, {5,7}>>[i]
    ELSE {0, i}
Tests(s, i) == IF s = "test" THEN {v >= 4 : v \in Cell(s,i,"cell-a")} ELSE {}
Columns == {"cell-a", "cell-b"}
DomainOf(s, g, c) == UNION {Cell(s,i,c) : i \in g}

\* Enumerate unlabeled partitions by numbering groups at first use.
Plans == {p \in [Rows -> Rows] : \A i \in Rows :
             p[i] = 1 \/ (\E j \in 1..(i-1) : p[j]+1 = p[i])}
Groups(p) == {{i \in Rows : p[i] = p[j]} : j \in Rows}
Count(p) == Cardinality(Groups(p))
Fits(s, p) ==
    \A g \in Groups(p) :
        /\ (Fault = s \/ Cardinality({Hard(s,i) : i \in g}) = 1)
        /\ (Fault = "ignore-test" \/ Cardinality({Tests(s,i) : i \in g}) = 1)
        /\ \A c \in Columns :
             Fault = c \/ (Fault = "independent" /\ s = "coupled" /\ c = "cell-b")
               \/ Cardinality(DomainOf(s,g,c)) <= 6

VARIABLES scenario, seen, budget, limit, plan, phase
vars == <<scenario, seen, budget, limit, plan, phase>>
Init ==
    \* Budget abstracts the number of group counts the search can try.
    /\ budget \in {1,4}
    /\ scenario \in Cases /\ seen = {} /\ limit = 1 /\ plan = <<>>
    /\ phase = "observe"
Observe ==
    /\ phase = "observe" /\ seen # Rows
    /\ \E i \in Rows \ seen : seen' = seen \cup {i}
    /\ phase' = IF seen' = Rows \/ Fault = "prefix" THEN "search" ELSE "observe"
    /\ UNCHANGED <<scenario, budget, limit, plan>>
Search ==
    /\ phase = "search"
    /\ LET candidates == {p \in Plans : Count(p) = limit /\ Fits(scenario,p)}
       IN IF candidates = {} \/ (Fault = "over-split" /\ limit < 4)
          THEN IF limit < budget
               THEN /\ limit' = limit + 1 /\ UNCHANGED <<phase, plan>>
               ELSE /\ phase' = IF Fault = "partial" THEN "done" ELSE "declined"
                    /\ plan' = [i \in Rows |-> 1] /\ UNCHANGED limit
          ELSE /\ plan' \in candidates /\ phase' = "done" /\ UNCHANGED limit
    /\ UNCHANGED <<scenario, seen, budget>>
Finished == phase \in {"done", "declined"}
Next == Observe \/ Search \/ (Finished /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* Independent oracle for these small graphs. The test has false, mixed
\* and true outcomes. A capacity case has ten distinct values and the
\* two-group witness above. Every shape case has two distinct skeletons.
\* In the coupled case each column alone needs two groups. Only
\* pairs {1,2} and {1,3} fit both columns, so three groups are needed.
Minimum(s) == CASE s = "uniform" -> 1 [] s \in {"test","coupled"} -> 3 [] OTHER -> 2
Complete == phase # "observe" => seen = Rows
Compatible ==
    phase = "done" =>
        /\ \A i,j \in Rows : plan[i] = plan[j] =>
              /\ Hard(scenario,i) = Hard(scenario,j)
              /\ Tests(scenario,i) = Tests(scenario,j)
        /\ \A g \in Groups(plan), c \in Columns : Cardinality(DomainOf(scenario,g,c)) <= 6
Minimal == /\ (phase = "done" => Count(plan) = Minimum(scenario))
           /\ (phase = "declined" => budget < Minimum(scenario))
EventuallyDone == <>Finished
====
