---- MODULE NativeChunkFilter ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* packing::filter_chunk. Exercise the transforms on short prefixes,
\* including wrap-around and an incomplete last row. No LZ cost here.
VARIABLES data, stride, delta, decoded
vars == <<data,stride,delta,decoded>>
Init == /\ data \in UNION {[1..n -> {0,255}] : n \in {5,6}}
        /\ stride \in 1..3 /\ delta \in BOOLEAN /\ decoded = <<>>
N == Len(data)
Lane(i) == (i-1)%stride
Transposed == UNION { {<<lane,q, data[lane+1+q*stride]>> :
                        q \in 0..((N-1-lane) \div stride)} : lane \in 0..(stride-1)}
Precedes(t,u) == t[1]<u[1] \/ (t[1]=u[1] /\ t[2]<u[2])
Packed(j) == (CHOOSE u \in Transposed :
    Cardinality({t \in Transposed : Precedes(t,u)}) = j-1)[3]
Position(i) == 1 + Lane(i)*(N \div stride) + ((i-1) \div stride) +
    (IF Fault="remainder" THEN 0 ELSE Cardinality({k \in 0..(N%stride) : k<Lane(i) /\ k<N%stride}))
Difference(i) == (data[i]+256-data[i-stride])%256
Read(i) == IF ~delta THEN Packed(Position(i)) ELSE IF i<=stride THEN data[i]
           ELSE (Difference(i)+decoded[i-stride])%(IF Fault="wrap" THEN 255 ELSE 256)
Done == Len(decoded)=N
Next == \/ /\ ~Done /\ decoded'=Append(decoded,Read(Len(decoded)+1))
           /\ UNCHANGED <<data,stride,delta>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Parity == Done => decoded=data
Report == Done => Measure("chunk-filter","inverse-adds",0,IF delta THEN N-stride ELSE 0,
                         <<N,stride,Bit(delta)>>)
====
