--------------------------- MODULE NativeRackInput ---------------------------
EXTENDS Integers, Sequences
CONSTANT Bug
VARIABLES bytes, offset, count, buffered, prior, checked, result
vars == <<bytes, offset, count, buffered, prior, checked, result>>
Inputs == UNION {[1..n -> {"a", "b"}] : n \in 0..3}
Val(kind, data) == [kind |-> kind, data |-> data]
Record(value, buffer, position, error) ==
    [value |-> value, buffer |-> buffer, position |-> position, error |-> error]
Init == /\ bytes \in Inputs /\ offset \in 0..Len(bytes)
        /\ count \in -1..4 /\ buffered \in BOOLEAN
        /\ prior \in Inputs /\ checked = FALSE /\ result = Record(Val("pending", <<>>), prior, offset, "")
RefEof == count > 0 /\ offset = Len(bytes)
Reference == IF count < 0 THEN Record(Val("nil", <<>>), prior, offset, "ArgumentError")
             ELSE IF RefEof THEN Record(Val("nil", <<>>), IF buffered THEN <<>> ELSE prior, offset, "")
             ELSE LET limit == IF offset + count > Len(bytes) THEN Len(bytes) ELSE offset + count
                      text == SubSeq(bytes, offset + 1, limit)
                  IN Record(IF buffered THEN Val("buffer", <<>>) ELSE Val("bytes", text),
                            IF buffered THEN text ELSE prior, limit, "")
Native == IF count < 0 THEN
             IF Bug = "advance-on-error" THEN Record(Val("nil", <<>>), prior, offset + 1, "ArgumentError")
             ELSE Record(Val("nil", <<>>), prior, offset, "ArgumentError")
          ELSE LET atEnd == offset >= Len(bytes) /\ (count # 0 \/ Bug = "nil-for-zero")
                   remaining == Len(bytes) - offset
                   taken == IF count < remaining THEN count ELSE remaining
                   chunk == SubSeq(bytes, offset + 1, offset + taken)
               IN Record(IF atEnd THEN Val("nil", <<>>) ELSE IF buffered THEN Val("buffer", <<>>) ELSE Val("bytes", chunk),
                         IF buffered /\ (~atEnd \/ Bug # "stale-buffer") THEN chunk ELSE prior,
                         offset + taken, "")
Run == /\ ~checked /\ checked' = TRUE /\ result' = Native
       /\ UNCHANGED <<bytes, offset, count, buffered, prior>>
Finish == checked /\ UNCHANGED vars
Spec == Init /\ [][Run \/ Finish]_vars /\ WF_vars(Run)
Parity == checked => result = Reference
EventuallyDone == <>checked
=============================================================================
