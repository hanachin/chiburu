---- MODULE NativeRegexpAffixes ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Fault
VARIABLES subject, soft, empty, result
Vars == <<subject, soft, empty, result>>

Alphabet == {"a", "b", "%", "LF", "/"}
Prefixes == {<<"a">>, <<"%", "a">>}
Suffixes == {<<"b">>, <<"%", "a">>}
Capture == {"a", "b", "%"}
Pending == {<<0, 0, 0>>}

Init ==
    /\ subject \in UNION {[1..n -> Alphabet] : n \in 0..5}
    /\ soft \in BOOLEAN /\ empty \in BOOLEAN
    /\ result = Pending

AcceptEnd(n) ==
    \/ n = Len(subject)
    \/ soft /\ n + 1 = Len(subject) /\ subject[Len(subject)] = "LF"

Allowed(start, stop) ==
    /\ stop >= start
    /\ empty \/ start < stop
    /\ \A i \in start+1..stop : subject[i] \in Capture

Expected ==
    LET splits == Prefixes \X Suffixes \X (0..Len(subject))
        matches == {split \in splits :
            LET p == split[1]
                s == split[2]
                end == split[3]
            IN /\ AcceptEnd(end)
               /\ Len(p) + Len(s) <= end
               /\ SubSeq(subject, 1, Len(p)) = p
               /\ SubSeq(subject, end - Len(s) + 1, end) = s
               /\ Allowed(Len(p), end - Len(s))}
    IN {<<Len(split[1]), split[3] - Len(split[2]), split[3]>> : split \in matches}

Emit ==
    LET size == Len(subject)
        end == IF (soft \/ Fault = "allow-final-lf") /\ size > 0 /\ subject[size] = "LF"
               THEN size - 1 ELSE size
        prefixes == {p \in Prefixes : Len(p) <= end /\ SubSeq(subject, 1, Len(p)) = p}
        suffixes == {s \in Suffixes : Len(s) <= end /\ SubSeq(subject, end - Len(s) + 1, end) = s}
        selected == {pair \in prefixes \X suffixes : Allowed(Len(pair[1]), end - Len(pair[2]))}
    IN /\ result = Pending
       /\ result' = IF Fault = "drop-suffix"
                    THEN {<<Len(p), end, end>> : p \in {q \in prefixes : Allowed(Len(q), end)}}
                    ELSE IF Fault = "include-suffix-in-capture"
                         THEN {<<Len(pair[1]), end, end>> : pair \in selected}
                         ELSE {<<Len(pair[1]), end - Len(pair[2]), end>> : pair \in selected}
       /\ UNCHANGED <<subject, soft, empty>>

Done == /\ result # Pending /\ UNCHANGED Vars
Spec == Init /\ [][Emit \/ Done]_Vars /\ WF_Vars(Emit)
Parity == result = Pending \/ (result = Expected /\ Cardinality(result) <= 1)
EventuallyDone == <>(result # Pending)
====
