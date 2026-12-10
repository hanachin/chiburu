---- MODULE NativeHostAsciiSubstitution ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES input, backing, tag, table, frozen, done, result
Vars == <<input, backing, tag, table, frozen, done, result>>

\* Each input element is one Unicode character or one non-overlapping wide key.
\* Outputs are compared as sequences of UTF-8 chunks with identical boundaries.
Inputs == {<<>>, <<"amp">>, <<"ascii", "lt">>, <<"latin", "amp">>, <<"jp", "lt">>,
           <<"emoji", "amp">>, <<"amp", "emoji", "amp">>, <<"nul", "amp", "lt">>}
Rules == {"ascii", "delete", "non-ascii-replacement", "non-ascii-key", "wide-key"}
Utf8(token) == CASE token = "amp" -> <<38>>
                 [] token = "lt" -> <<60>>
                 [] token = "ascii" -> <<65>>
                 [] token = "nul" -> <<0>>
                 [] token = "latin" -> <<195, 169>>
                 [] token = "jp" -> <<227, 129, 130>>
                 [] token = "emoji" -> <<240, 159, 141, 147>>
                 [] token = "wide" -> <<38, 60>>
JsWidth(token) == IF token \in {"emoji", "wide"} THEN 2 ELSE 1
Keys == CASE table = "ascii" -> {"amp", "lt"}
          [] table = "non-ascii-key" -> {"jp"}
          [] table = "wide-key" -> {"wide"}
          [] OTHER -> {"amp"}
Replacement(token) == CASE token = "lt" -> <<38, 108, 116, 59>>
                       [] table = "delete" -> <<>>
                       [] table = "non-ascii-replacement" -> Utf8("jp")
                       [] OTHER -> <<38, 97, 109, 112, 59>>
MatchesBytes(pos) == \E key \in Keys : Utf8(input[pos]) = Utf8(key)
MatchesHost(pos) == input[pos] \in {"amp", "lt"} \cap Keys
AsciiTable == \A key \in Keys :
    /\ Len(Utf8(key)) = 1 /\ Utf8(key)[1] < 128
    /\ \A i \in 1..Len(Replacement(key)) : Replacement(key)[i] < 128
Eligible == backing = "host" /\ AsciiTable

Positions == 1..Len(input)
Original == [i \in Positions |-> Utf8(input[i])]
Width(token, units) == IF units THEN JsWidth(token) ELSE Len(Utf8(token))
Offset(pos, units) == (IF pos > 1 THEN Width(input[1], units) ELSE 0) +
                      (IF pos > 2 THEN Width(input[2], units) ELSE 0)
Last(positions) == CHOOSE i \in positions : \A j \in positions : i >= j
Span(positions, units) ==
    IF positions = {} THEN <<>>
    ELSE LET last == Last(positions)
             start == Offset(last, units)
         IN <<start, start + Len(Utf8(input[last]))>>

Outcome(chunks, span, bang, storage, materializes) ==
    [aliasChunks |-> chunks, lastSpan |-> span, bang |-> bang, encoding |-> tag,
     representation |-> storage, writes |-> materializes]
FrozenError == Outcome(Original, <<>>, "frozen-error", backing, 0)

Init == /\ table \in Rules
        /\ input \in IF table = "wide-key" THEN {<<>>, <<"wide">>, <<"jp", "wide">>} ELSE Inputs
        /\ backing \in {"host", "bytes"} /\ tag \in {"UTF-8", "ASCII-8BIT"}
        /\ frozen \in BOOLEAN
        /\ done = FALSE /\ result = Outcome(<<>>, <<>>, "pending", backing, 0)
Run ==
    /\ ~done /\ done' = TRUE
    /\ UNCHANGED <<input, backing, tag, table, frozen>>
    /\ result' = IF frozen /\ Fault # "ignore-frozen" THEN FrozenError
       ELSE LET host == backing = "host" /\ (AsciiTable \/ Fault = "ignore-table")
                positions == {i \in Positions : IF host THEN MatchesHost(i) ELSE MatchesBytes(i)}
                span == Span(positions, host /\ Fault = "use-utf16-offset")
                output == [i \in Positions |-> IF i \in positions THEN Replacement(input[i]) ELSE Original[i]]
                storage == IF host /\ Fault # "write-host-result" THEN "host" ELSE "bytes"
                answer == Outcome(IF Fault = "lose-mutation" THEN Original ELSE output, span,
                                  IF positions = {} THEN "nil" ELSE "receiver", storage,
                                  IF backing = "host" /\ storage = "bytes" THEN 1 ELSE 0)
            IN IF host /\ positions # {} /\ Fault = "lose-tag"
               THEN [answer EXCEPT !.encoding = "UTF-8"] ELSE answer
Spec == Init /\ [][Run \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Run)
Parity == done =>
    IF frozen THEN result = FrozenError
    ELSE LET matches == {i \in Positions : MatchesBytes(i)}
             output == [i \in Positions |-> IF MatchesBytes(i) THEN Replacement(input[i]) ELSE Original[i]]
         IN result = Outcome(output, Span(matches, FALSE),
                             IF matches = {} THEN "nil" ELSE "receiver",
                             IF Eligible THEN "host" ELSE "bytes",
                             IF backing = "host" /\ ~Eligible THEN 1 ELSE 0)
EventuallyDone == <>done
====
