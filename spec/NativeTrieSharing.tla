---- MODULE NativeTrieSharing ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* regexp_finite_trie::table. Two nonempty groups of two-byte words.
\* A prefix conflict makes a terminal with outgoing edges, which the
\* compact row representation cannot encode.
Groups == {{0},{1},{0,1}}
VARIABLES a,b,short,word,done
vars == <<a,b,short,word,done>>
Init == /\ a \in Groups /\ b \in Groups /\ short \in BOOLEAN
        /\ word \in {<<0>>,<<0,0>>,<<0,1>>,<<1,0>>,<<1,1>>,<<2,0>>} /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<a,b,short,word>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Words == {<<0,x>> : x \in a} \cup {<<1,x>> : x \in b} \cup (IF short THEN {<<0>>} ELSE {})
Use == ~short \/ Fault="prefix"
Rows == IF Fault="arity" /\ Cardinality(a)=Cardinality(b) THEN <<a,a>> ELSE <<a,b>>
Accept == Len(word)=2 /\ word[1]<2 /\ word[2] \in Rows[word[1]+1]
Parity == done => (IF Use THEN Accept ELSE word \in Words)=(word \in Words)
\* Six-byte header, seven-byte root, one byte per leaf and one
\* three-byte edge per label. Identical terminal rows share one byte.
Bytes(s) == 1+3*Cardinality(s)
Report == done /\ Use =>
    Measure("trie-suffix","table-bytes",13+Bytes(a)+Bytes(b)+Cardinality(a)+Cardinality(b),
            14+Bytes(a)+(IF a=b THEN 0 ELSE Bytes(b)),<<Cardinality(a),Cardinality(b),Bit(a=b)>>)
====
