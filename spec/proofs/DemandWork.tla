---- MODULE DemandWork ----
EXTENDS Integers, FiniteSets, FiniteSetTheorems, TLAPS

\* A key includes both the callee and the projected object. Successors
\* may revisit a key via aliases and cycles. The domain must stay fixed
\* for this traversal. No claim about the cost of evaluating Follow.
OK(keys,seen,pending,n) ==
    /\ seen \subseteq keys /\ pending \subseteq keys /\ seen \cap pending = {}
    /\ n=Cardinality(seen)
    /\ n<=Cardinality(keys)

THEOREM Start ==
    ASSUME NEW keys, NEW roots, IsFiniteSet(keys), roots \subseteq keys
    PROVE OK(keys,{},roots,0)
<1>1. Cardinality({})=0 BY FS_EmptySet
<1>2. Cardinality(keys) \in Nat BY FS_CardinalityType
<1> QED BY <1>1,<1>2,SMT DEF OK

THEOREM Visit ==
    ASSUME NEW keys, NEW seen, NEW pending, NEW n, IsFiniteSet(keys),
           OK(keys,seen,pending,n), NEW t \in pending,
           NEW follow, follow \subseteq keys
    PROVE OK(keys,seen \cup {t},((pending \ {t}) \cup follow) \ (seen \cup {t}),n+1)
<1>1. t \notin seen /\ seen \cup {t} \subseteq keys BY DEF OK
<1>2. IsFiniteSet(seen) BY FS_Subset DEF OK
<1>3. Cardinality(seen \cup {t}) = n+1 BY <1>1,<1>2,FS_AddElement DEF OK
<1>4. Cardinality(seen \cup {t}) <= Cardinality(keys) BY <1>1, FS_Subset
<1> QED BY <1>1,<1>3,<1>4 DEF OK
====
