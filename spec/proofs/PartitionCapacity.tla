---- MODULE PartitionCapacity ----
EXTENDS Integers, FiniteSets, FiniteSetTheorems, NaturalsInduction, TLAPS

\* minimum::capacity_bound applies this bound independently to each
\* cell column. Di is the set of integers in group i. Groups may
\* overlap, since multiple calls can store the same value.
THEOREM OneGroup ==
    ASSUME NEW covered, NEW group,
           IsFiniteSet(covered), IsFiniteSet(group),
           Cardinality(group) <= 6
    PROVE /\ IsFiniteSet(covered \cup group)
          /\ Cardinality(covered \cup group) <= Cardinality(covered)+6
<1>1. /\ IsFiniteSet(covered \cup group)
      /\ Cardinality(covered \cup group) =
          Cardinality(covered)+Cardinality(group)-Cardinality(covered \cap group)
  BY FS_Union
<1>2. IsFiniteSet(covered \cap group) BY FS_Intersection
<1>3. /\ Cardinality(covered) \in Nat /\ Cardinality(group) \in Nat
      /\ Cardinality(covered \cap group) \in Nat
  BY <1>2, FS_CardinalityType
<1> QED BY <1>1,<1>3, SMT

\* Extend any finite partition with empty groups after its last row.
\* No bound on the number of rows or on the set of possible integers.
THEOREM Capacity ==
    ASSUME NEW covered, NEW groups, covered[0]={},
           \A i \in Nat : /\ IsFiniteSet(groups[i])
                          /\ Cardinality(groups[i]) <= 6
                          /\ covered[i+1]=covered[i] \cup groups[i]
    PROVE \A n \in Nat : Cardinality(covered[n]) <= 6*n
<1> DEFINE Fits(i) == IsFiniteSet(covered[i]) /\ Cardinality(covered[i]) <= 6*i
<1>1. Fits(0)
  <2>1. IsFiniteSet({}) /\ Cardinality({})=0 BY FS_EmptySet
  <2> QED BY <2>1, SMT DEF Fits
<1>2. \A n \in Nat : Fits(n) => Fits(n+1)
  <2>1. SUFFICES ASSUME NEW n \in Nat, Fits(n) PROVE Fits(n+1) OBVIOUS
  <2>2. /\ IsFiniteSet(covered[n+1])
        /\ Cardinality(covered[n+1]) <= Cardinality(covered[n])+6
    BY <2>1, OneGroup DEF Fits
  <2>3. /\ Cardinality(covered[n+1]) \in Nat /\ Cardinality(covered[n]) \in Nat
    BY <2>1, <2>2, FS_CardinalityType DEF Fits
  <2> QED BY <2>1,<2>2,<2>3, SMT DEF Fits
<1>3. \A n \in Nat : Fits(n) BY <1>1,<1>2,NatInduction
<1> QED BY <1>3 DEF Fits
====
