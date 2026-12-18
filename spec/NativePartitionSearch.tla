---- MODULE NativePartitionSearch ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* Search::fit in recursive_methods/input_sets/minimum.rs. After the
\* shape and comparison split, each row has two varying cell columns.
\* The first-fit trap admits 1+2 but then needs a third group. Trailing
\* forced backtracking must undo the whole row, not just the last cell.
A == <<{0,1,2,3},{0,1,4,5},{0,2,6,7},{1,4,8,9}>>
Cases == {"trap","coupled","pairs","none","small"}
Rows == 1..4
Columns == 1..2
Cell(c,i,j) ==
    CASE c="small" -> {i}
      [] c="none" -> {4*i,4*i+1,4*i+2,4*i+3}
      [] c="pairs" -> {3*i,3*i+1,3*i+2}
      [] c="coupled" /\ j=2 -> A[<<1,3,2,4>>[i]]
      [] OTHER -> A[i]
Labels(p) == {p[i] : i \in DOMAIN p}
UnionAt(c,p,g,j) == UNION {Cell(c,i,j) : i \in {r \in DOMAIN p : p[r]=g}}
Valid(c,p) == \A g \in Labels(p), j \in Columns : Cardinality(UnionAt(c,p,g,j)) <= 6
\* Oracle allows *all* labellings. It does not use the solver's lower
\* bound, order, symmetry pruning, or backtracking.
Optima(c) == {Cardinality(Labels(p)) : p \in {p \in [Rows -> Rows] : Valid(c,p)}}
Bound(c) ==
    LET sizes == {Cardinality(UNION {Cell(c,i,j) : i \in Rows}) : j \in Columns}
    IN ((CHOOSE n \in sizes : \A m \in sizes : n>=m)+5) \div 6
Frame(p,g) == [plan |-> p, group |-> g]
Empty == <<Frame(<<>>,1)>>
VARIABLES c, limit, todo, remaining, initial, result, phase
vars == <<c,limit,todo,remaining,initial,result,phase>>
Init ==
    /\ c \in Cases /\ limit = Bound(c)+Bit(Fault="high-bound")
    /\ initial \in {1,200} /\ remaining=initial /\ todo=Empty
    /\ result = <<>> /\ phase="search"

\* At most one new group at any depth. Trying an existing group charges
\* both columns, even on a failed join or a duplicate union.
Try ==
    /\ phase="search" /\ todo # <<>> /\ limit<4
    /\ LET f == Head(todo)
           p == f.plan
           g == f.group
           count == Cardinality(Labels(p))
           fresh == g=count+1
           cost == IF fresh THEN 0 ELSE 2
           sibling == IF fresh \/ (g=limit) THEN Tail(todo)
                      ELSE <<Frame(p,g+1)>> \o Tail(todo)
           q == Append(p,g)
           same == \E k \in 1..(g-1) :
                     \A j \in Columns : UnionAt(c,p,g,j)=UnionAt(c,p,k,j)
           fits == fresh \/ (~same /\ (Fault="skip-capacity" \/ Valid(c,q)))
       IN IF remaining<cost
          THEN /\ phase'=IF Fault="prefix" THEN "found" ELSE "declined"
               /\ result'=p /\ UNCHANGED <<remaining,todo>>
          ELSE /\ remaining'=remaining-cost
               /\ IF fits /\ Len(q)=4
                  THEN /\ phase'="found" /\ result'=q /\ UNCHANGED todo
                  ELSE /\ todo'=IF fits THEN <<Frame(q,1)>> \o
                                   (IF Fault="greedy" THEN <<>> ELSE sibling)
                                 ELSE sibling
                       /\ UNCHANGED <<phase,result>>
    /\ UNCHANGED <<initial,c,limit>>
Increase ==
    /\ phase="search" /\ todo = <<>> /\ limit<4
    /\ todo'=Empty /\ limit'=limit+1
    /\ UNCHANGED <<c,initial,remaining,phase,result>>
Singles ==
    /\ phase="search" /\ limit>=4
    /\ phase'="found" /\ result'= <<1,2,3,4>>
    /\ UNCHANGED <<initial,c,limit,todo,remaining>>
Done == phase#"search"
Next == Try \/ Increase \/ Singles \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Sound == phase="found" => Len(result)=4 /\ Valid(c,result)
Minimal == phase="found" =>
    \A n \in Optima(c) : Cardinality(Labels(result))<=n
Budget == /\ remaining<=initial /\ (initial=200 => phase#"declined")
Report == phase="found" =>
    LET id == CASE c="trap" -> 1 [] c="coupled" -> 2 [] c="pairs" -> 3
                [] c="none" -> 4 [] OTHER -> 5
    IN /\ Measure("partition-search","specializations",4,Cardinality(Labels(result)),<<id,initial>>)
       /\ Measure("partition-search","cell-probes",0,initial-remaining,<<id,initial>>)
====
