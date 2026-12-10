---- MODULE NativeCharacterBounds ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES source, needle, offset, delta, single, mode, encoding, phase, proven
Vars == <<source,needle,offset,delta,single,mode,encoding,phase,proven>>
Texts == {<<>>, <<1>>, <<2>>, <<3>>, <<1,2>>, <<3,1>>, <<2,1,1>>}
Needles == {<<>>, <<1>>, <<2>>, <<1,2>>}
Modes == {"search-start", "search-count", "prefix", "suffix", "contains", "nonempty", "length", "byte-size"}
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Size == Len(source)
ByteSize == IF encoding = "binary" THEN Size
            ELSE Size + Cardinality({i \in 1..Size : source[i] = 3})
Match(i) == i >= 0 /\ i + Len(needle) <= Size
            /\ SubSeq(source,i+1,i+Len(needle)) = needle
From == IF offset < 0 THEN Size + offset ELSE offset
Candidates == {i \in 0..Size : i >= From /\ From >= 0 /\ Match(i)}
Index == IF Candidates = {} THEN -1
         ELSE CHOOSE i \in Candidates : \A j \in Candidates : i <= j
Minimum == CASE mode = "prefix" /\ Match(0) -> Len(needle)
             [] mode = "suffix" /\ Match(Size-Len(needle)) -> Len(needle)
             [] mode = "contains" /\ (\E i \in 0..Size : Match(i)) -> Len(needle)
             [] mode = "nonempty" /\ Size > 0 -> 1
             [] OTHER -> 0
Start == CASE mode = "search-start" -> Index+delta
           [] mode = "length" -> Size+delta
           [] mode = "byte-size" -> ByteSize+delta
           [] OTHER -> offset
Count == IF mode = "search-count" THEN Index+delta ELSE 1
Adjusted == IF Start < 0 THEN Start+Size ELSE Start
Actual == /\ (mode \in {"search-start","search-count"} => Index >= 0)
          /\ Adjusted >= 0 /\ Adjusted <= Size /\ Count >= 0
          /\ (single => Adjusted < Size)
Margin == IF single /\ Fault # "allow-single-end" THEN 1 ELSE 0
SearchLow == Max(0,offset)
SearchTail == Len(needle)
Enough(n) == IF Start < 0 THEN n >= -Start ELSE n >= Start+Margin
Proof == CASE mode = "search-start" ->
              /\ (Index >= 0 \/ Fault = "ignore-missing-index")
              /\ SearchLow+delta >= 0 /\ SearchTail-delta >= Margin
           [] mode = "search-count" ->
              /\ Index >= 0
              /\ (SearchLow+delta >= 0 \/ Fault = "ignore-negative-count")
              /\ Enough(SearchLow+SearchTail)
           [] mode = "length" -> delta >= 0 /\ -delta >= Margin
           [] mode = "byte-size" ->
              /\ encoding = "binary" \/ Fault = "byte-offset-as-char"
              /\ delta >= 0 /\ -delta >= Margin
           [] OTHER -> Enough(IF Fault = "invent-prefix" THEN Len(needle) ELSE Minimum)
Init == /\ source \in Texts /\ needle \in Needles
        /\ offset \in -2..3 /\ delta \in -2..2 /\ single \in BOOLEAN
        /\ encoding \in {"utf8","binary"}
        /\ mode \in Modes /\ (mode = "search-count" => ~single)
        /\ phase = "check" /\ proven = FALSE
Check == /\ phase = "check" /\ phase' = "done" /\ proven' = Proof
         /\ UNCHANGED <<source,needle,offset,delta,single,mode,encoding>>
Next == Check \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == proven => Actual
EventuallyDone == <>(phase = "done")
====
